-- Claude OS application: state, scheduler, input handling, commands, settings, drops.
local gfx = require("gfx")
local json = require("json")
local store = require("store")
local api = require("api")
local edit = require("edit")
local ui = require("ui")
local agent = require("agent")
local setup = require("setup")
local net = require("net")
local fs = kernel.fs
local app = {}
local S = { mods = {}, history = {}, scroll = 0, sideScroll = 0, sessionCost = 0, dirty = true }
app.S = S

-------------------------------------------------------------------- scheduler
local tasks = {}
function S.spawn(fn)
  tasks[#tasks + 1] = { co = coroutine.create(fn), wake = 0 }
  S.dirty = true
end
-- Only inside a task: hand control back to the main loop for `sec` seconds.
function S.wait(sec) coroutine.yield("wait", sec or 0) end

local function runTasks()
  local now = computer.uptime()
  local i = 1
  while i <= #tasks do
    local t = tasks[i]
    if t.wake <= now then
      local ok, a, b = coroutine.resume(t.co)
      if not ok then
        kernel.log("E", "task crashed: " .. tostring(a) .. " " .. debug.traceback(t.co))
        S.busy, S.live, S.ask, S.status = false, nil, nil, nil
        if S.conv then agent.note(S, S.conv, "Internal error: " .. tostring(a), "error") end
        table.remove(tasks, i)
      elseif coroutine.status(t.co) == "dead" then
        table.remove(tasks, i)
      else
        t.wake = (a == "wait") and (computer.uptime() + (b or 0)) or computer.uptime()
        i = i + 1
      end
    else
      i = i + 1
    end
  end
end

local function nextWake()
  local w = math.huge
  for _, t in ipairs(tasks) do w = math.min(w, t.wake) end
  return w
end

-------------------------------------------------------------------- helpers
-- Restart/stop, sending any queued log lines first.
function S.shutdown(reboot)
  pcall(kernel.logTick, true)
  computer.shutdown(reboot)
end

function S.flashMsg(text, col) S.flash = { text = text, col = col, t = computer.uptime() + 4 }; S.dirty = true end

function S.confirm(text, fn, opts)
  opts = opts or {}
  S.overlay, S.overlayData = "confirm", { text = text, fn = fn, title = opts.title, yes = opts.yes, no = opts.no, nofn = opts.nofn, col = opts.col }
  S.dirty = true
end

function S.open(what)
  if what == "settings" then S.setui = { sel = 1 } end
  S.overlay = what
  S.dirty = true
end

function S.newChat()
  if S.busy then return S.flashMsg("Claude is still working (Ctrl+C to interrupt)") end
  S.conv = store.newConv(S.settings, agent.systemPrompt(S))
  S.scroll, S.ctx, S.live = 0, nil, nil
  S.dirty = true
end

function S.openChat(id)
  if S.busy then return S.flashMsg("Claude is still working (Ctrl+C to interrupt)") end
  if S.conv and S.conv.id == id then return end
  S.conv = nil -- (no collectgarbage: not in the sandbox)
  local conv, err = store.load(id)
  if not conv then
    kernel.log("E", "load chat: " .. tostring(err))
    S.flashMsg("Could not open that chat: " .. tostring(err), gfx.c.red)
    return S.newChat()
  end
  S.conv, S.scroll, S.ctx = conv, 0, nil
  S.dirty = true
end

function S.deleteChat(id)
  if S.busy then return S.flashMsg("Claude is still working") end
  S.list = store.delete(id)
  if S.conv and S.conv.id == id then S.newChat() end
  S.dirty = true
end

local MODE_ORDER = { "default", "acceptEdits", "plan", "bypass" }
local MODE_TEXT = {
  default = "Permission mode is now Default: reading runs; writing files, Lua and component calls need the user's approval.",
  acceptEdits = "Permission mode is now Accept edits: file writes run without asking; Lua and component calls still need approval.",
  plan = "Permission mode is now Plan: read-only. Investigate and propose a plan; do not try to change anything.",
  bypass = "Permission mode is now Bypass: all tool calls run without asking.",
}
function S.setMode(m)
  if not MODE_TEXT[m] then return end
  S.settings.mode = m
  store.saveSettings(S.settings)
  if S.conv and #S.conv.msgs > 0 then S.pendingSystem = MODE_TEXT[m] end
  S.flashMsg("Mode: " .. ui.MODES[m][1], ui.MODES[m][2])
end
function S.cycleMode()
  local cur = 1
  for i, m in ipairs(MODE_ORDER) do if m == S.settings.mode then cur = i end end
  S.setMode(MODE_ORDER[cur % #MODE_ORDER + 1])
end

local function cycle(list, cur)
  for i, v in ipairs(list) do if v == cur then return list[i % #list + 1] end end
  return list[1]
end

-------------------------------------------------------------------- settings rows
function S.settingsRows()
  local st = S.settings
  local function onoff(k) return function() return st[k] and "on" or "off" end end
  local modelIds = {}
  for _, m in ipairs(api.MODELS) do modelIds[#modelIds + 1] = m.id end
  local function save() store.saveSettings(st) end
  return {
    { label = "Model", show = function() return api.model(st.model).name .. "  (" .. st.model .. ")" end,
      act = function() st.model = cycle(modelIds, st.model); save() end, hint = "Prices per MTok in/out: Opus 5.5 $4/$20, Sonnet 5.5 $2/$10, Haiku 5.5 $0.10/$0.50, Fable 5.2 $8/$40" },
    { label = "Effort", show = function() return st.effort end, act = function() st.effort = cycle(api.EFFORTS, st.effort); save() end,
      hint = "Thinking depth and token spend. low is cheap and fast; high suits tool work; xhigh/max cost more." },
    { label = "Credit balance (estimate)", show = function()
        local cr = tonumber(st.credit_usd) or 0
        if cr <= 0 then return "off (Enter: type your Console balance)" end
        return string.format("~$%.2f left of $%.2f entered", cr - (tonumber(st.credit_spent) or 0), cr)
      end, num = { "credit_usd", 0, 100000, decimal = true },
      hint = "Type your balance from the Claude Console; Claude OS subtracts what this computer spends. Other API use is not seen: re-enter it now and then." },
    { label = "Max tokens per reply", show = function() return tostring(st.max_tokens) end, num = { "max_tokens", 1024, 128000 },
      hint = "Upper bound for one reply. Large replies use a lot of RAM on the computer." },
    { label = "Show thinking summaries", show = onoff("show_thinking"), act = function() st.show_thinking = not st.show_thinking; save() end,
      hint = "Asks for readable summaries of Claude's thinking (display: summarized). Uses a little more RAM." },
    { label = "Refusal fallbacks", show = onoff("fallbacks"), act = function() st.fallbacks = not st.fallbacks; save() end,
      hint = "If the model declines on policy grounds, the API retries on a fallback model (beta server-side-fallback)." },
    { label = "Permission mode", show = function() return ui.MODES[st.mode][1] end, act = function() S.cycleMode() end,
      hint = "Shift+Tab cycles this anywhere." },
    { label = "Auto-allow get*/is*/list* calls", show = onoff("auto_read_calls"), act = function() st.auto_read_calls = not st.auto_read_calls; save() end,
      hint = "Component methods whose names start with get, is, has, list, count or can run without asking." },
    { label = "History budget (KB)", show = function()
        return (tonumber(st.history_kb) or 0) <= 0 and ("auto: " .. math.floor(agent.budget(S) / 1024) .. " (a quarter of the RAM, max 3072)") or tostring(st.history_kb)
      end, num = { "history_kb", 0, 3072 },
      hint = "When a chat's messages exceed this, the oldest turns are dropped (or use /compact). Keep it well under the RAM." },
    { label = "Tool result limit (KB)", show = function() return tostring(st.tool_result_kb) end, num = { "tool_result_kb", 1, 64 },
      hint = "Longer tool output is cut before it is sent." },
    { label = "Extra system prompt", show = function() return st.system_prompt ~= "" and st.system_prompt or "(none)" end, text = "system_prompt",
      hint = "Added to the system prompt of new chats." },
    { label = "Log to chat box", show = function() return st.log_chat end, act = function() st.log_chat = cycle({ "off", "errors", "all" }, st.log_chat); save() end,
      hint = "Needs a Computronics Chat Box. Lines land in your client's logs/latest.log. Scrubbed, but nearby players see them." },
    { label = "Log upload", show = function() return st.log_upload .. ((st.log_upload ~= "off" and kernel.logStatus) and ("  (" .. kernel.logStatus .. ")") or "") end, act = function() st.log_upload = cycle({ "off", "url", "gist", "pastebin" }, st.log_upload); save() end,
      hint = "Sends scrubbed log lines (no keys, ids, paths or chat text) to log URL / gist comments / unlisted pastebin." },
    { label = "Log URL", show = function() return st.log_url ~= "" and st.log_url or "(none)" end, text = "log_url",
      hint = "For 'url': where tools/logrecv.py listens, e.g. http://your-public-ip:8778/log" },
    { label = "Log gist id", show = function() return st.log_gist ~= "" and st.log_gist or "(none)" end, text = "log_gist",
      hint = "For 'gist': the id of a secret gist (create it on github.com first)." },
    { label = "Log token / Pastebin key", show = function() return st.log_token ~= "" and "set" or "(none)" end, text = "log_token", mask = true,
      hint = "GitHub token with only the gist scope, the Pastebin api_dev_key, or the logrecv.py token." },
    { label = "Debug log (local only)", show = onoff("log_debug"), act = function() st.log_debug = not st.log_debug; save() end,
      hint = "More detail in /claude/data/log.txt. Debug lines never leave the computer." },
    { label = "Show sidebar", show = onoff("sidebar"), act = function() st.sidebar = not st.sidebar; save() end, hint = "F3 toggles it." },
    { label = "Fit text to the screen", show = function() return st.fit_screen == false and "off (full GPU resolution)" or ("on (" .. gfx.W .. "x" .. gfx.H .. ")") end,
      act = function() st.fit_screen = st.fit_screen == false; save(); kernel.fitScreen(st.fit_screen); gfx.init(); S.dirty = true end,
      hint = "On: a resolution matching the screen's shape, so the picture fills it with no black bars." },
    { label = "API key", show = function() return S.key and (S.key:sub(1, 10) .. "…" .. S.key:sub(-4)) or "(none)" end,
      act = function() S.overlay = nil; setup.keyScreen(S) end, hint = "Enter the key again (Enter on this row)." },
    { label = "Encrypt key with a passphrase", show = function() return store.keyKind() == "aes" and "encrypted" or "plain" end,
      act = function() S.overlay = nil; setup.encryptScreen(S) end, hint = "Needs a tier 2+ Data Card. The passphrase is asked at every boot." },
    { label = "Auto-compact", show = onoff("auto_compact"), act = function() st.auto_compact = not st.auto_compact; save() end,
      hint = "When a chat nears the history budget, Claude summarizes it instead of dropping turns (old turns go to an archive file)." },
    { label = "Workers", show = function()
        if not net.available() then return "no network card" end
        local n = 0
        for _, w in ipairs(net.workers) do n = n + w.n end
        return #net.workers .. " found (" .. n .. " components)  Enter: search again"
      end, act = function() S.overlay = nil; S.scanWorkers(true) end,
      hint = "Worker computers lend their components over the network. /worker-flash makes one." },
    { label = "Update signature check", show = function()
        local a = component.list("data")()
        local card = a and component.proxy(a)
        if card and card.ecdsa then return "on (Tier 3 Data Card: /update only installs signed releases)" end
        return "off (needs a Tier 3 Data Card; files are still SHA-256 checked)"
      end, hint = "Releases are signed on the publisher's PC; the Tier 3 Data Card checks the signature before installing." },
    { label = "Write Claude BIOS to the EEPROM", show = function() return setup.biosState() end,
      act = function() S.overlay = nil; setup.flash(S) end, hint = "Replaces the EEPROM's contents with /claude/bios.lua." },
  }
end

function S.settingsActivate(r)
  if r.act then r.act()
  elseif r.num or r.text then
    S.setui.edit = edit.new({ mask = r.mask })
    S.setui.edit:set(r.num and tostring(S.settings[r.num[1]]) or S.settings[r.text])
  end
  S.dirty = true
end

-- OpenComputers never passes Esc to the computer (its screen window closes instead), so
-- Ctrl+C (character 3) cancels everywhere. Esc (code 1) is still accepted in case a
-- version does send it.
local function isCancel(ch, code) return code == 1 or ch == 3 end

local function settingsKey(ch, code)
  local st = S.setui
  local rows = S.settingsRows()
  local r = rows[st.sel]
  if st.edit then
    if isCancel(ch, code) then st.edit = nil; return end
    local res = st.edit:key(ch, code, S.mods)
    if res == "submit" then
      local v = st.edit:text()
      if r.num then
        local n = tonumber(v)
        if n then
          if not r.num.decimal then n = math.floor(n) end
          S.settings[r.num[1]] = math.max(r.num[2], math.min(r.num[3], n))
          if r.num[1] == "credit_usd" then S.settings.credit_spent = 0 end
        end
      else
        S.settings[r.text] = v
      end
      store.saveSettings(S.settings)
      st.edit = nil
    end
    return
  end
  if isCancel(ch, code) or code == 60 then S.overlay = nil -- Ctrl+C or F2 closes
  elseif code == 200 then st.sel = (st.sel - 2) % #rows + 1
  elseif code == 208 then st.sel = st.sel % #rows + 1
  elseif code == 28 or ch == 32 then S.settingsActivate(r) end
end

-------------------------------------------------------------------- commands
local function cmd(line)
  local sp = line:find(" ", 1, true) or #line + 1 -- plain finds: arg may be long
  local name, arg = line:sub(2, sp - 1):lower(), line:sub(sp + 1)
  arg = arg:sub(1, 400):match("^%s*(.-)%s*$") .. (#arg > 400 and arg:sub(401) or "")
  local conv = S.conv
  if name == "new" or name == "clear" then S.newChat()
  elseif name == "help" then S.open("help")
  elseif name == "compact" then
    if S.busy then return S.flashMsg("Claude is still working") end
    agent.compact(S)
  elseif name == "model" then
    if arg == "" then
      local ids = {}
      for _, m in ipairs(api.MODELS) do ids[#ids + 1] = m.id end
      S.settings.model = cycle(ids, S.settings.model)
    else
      local found
      for _, m in ipairs(api.MODELS) do
        if m.id:find(arg:lower(), 1, true) or m.name:lower():find(arg:lower(), 1, true) then found = m.id; break end
      end
      S.settings.model = found or arg
    end
    store.saveSettings(S.settings)
    S.flashMsg("Model: " .. S.settings.model)
  elseif name == "effort" then
    for _, e in ipairs(api.EFFORTS) do if e == arg then S.settings.effort = e end end
    if arg == "" then S.settings.effort = cycle(api.EFFORTS, S.settings.effort) end
    store.saveSettings(S.settings)
    S.flashMsg("Effort: " .. S.settings.effort)
  elseif name == "mode" then
    local want = arg:lower()
    for _, m in ipairs(MODE_ORDER) do if m:lower():find(want, 1, true) == 1 then S.setMode(m); return end end
    S.cycleMode()
  elseif name == "rename" and arg ~= "" then
    conv.title = arg
    if #conv.msgs > 0 then store.save(conv); S.list = store.list() end
  elseif name == "cost" then
    local u = conv.usage
    agent.note(S, conv, string.format("This chat: input %s, cache writes %s, cache reads %s, output %s tokens, $%.4f. Session: $%.4f. History %s B in %d messages.",
      ui.fmtk(u.input), ui.fmtk(u.cache_write), ui.fmtk(u.cache_read), ui.fmtk(u.output), conv.cost or 0, S.sessionCost, ui.fmtk(conv.bytes), #conv.msgs))
  elseif name == "clear-tasks" then conv.tasks = {}
  elseif name == "key" then setup.keyScreen(S)
  elseif name == "flash" then setup.flash(S)
  elseif name == "run" then S.runProgram(arg)
  elseif name == "clone" then S.clone(arg)
  elseif name == "tape" then S.tapeCmd(arg)
  elseif name == "pool" then require("poolcmd")(S, arg)
  elseif name == "flash-spare" then setup.spareBios(S)
  elseif name == "workers" then S.scanWorkers(true)
  elseif name == "worker-flash" then setup.workerFlash(S)
  elseif name == "update" then S.update()
  elseif name == "log" then
    local ls = kernel.logLines()
    agent.note(S, conv, "Last log lines (local, not sent to Claude):\n" .. table.concat(ls, "\n", math.max(1, #ls - 25), #ls))
  elseif name == "reboot" then S.shutdown(true)
  elseif name == "lock" then
    local who = S.lastPlayer
    if not who then return S.flashMsg("Type something first so the computer knows who you are", gfx.c.red) end
    local ok, err = computer.addUser(who)
    kernel.log("I", "lock users=" .. #({ computer.users() }))
    S.flashMsg(ok and ("Locked: only " .. who .. " (and server operators) can use this computer now")
      or ("Could not lock: " .. tostring(err)), ok and gfx.c.green or gfx.c.red)
  elseif name == "unlock" then
    for _, u in ipairs({ computer.users() }) do computer.removeUser(u) end
    S.flashMsg("Unlocked: anyone can use this computer", gfx.c.yellow)
  elseif name == "system" then
    S.settings.system_prompt = arg
    store.saveSettings(S.settings)
    S.flashMsg("Extra system prompt saved (applies to new chats)")
  else
    S.flashMsg("Unknown command /" .. name .. " (F1 for help)", gfx.c.red)
  end
  S.dirty = true
end

local COMMANDS = { "/run ", "/clone ", "/tape ", "/pool ", "/flash-spare", "/new", "/compact", "/model ", "/effort ", "/mode ", "/rename ", "/cost", "/clear-tasks", "/key",
  "/flash", "/workers", "/worker-flash", "/update", "/log", "/lock", "/unlock", "/reboot", "/system ", "/help" }

local function submit()
  local text = S.ed:text()
  local a, b = 1, #text -- trim without patterns (text may be long)
  while a <= b and text:byte(a) <= 32 do a = a + 1 end
  while b >= a and text:byte(b) <= 32 do b = b - 1 end
  local trimmed = text:sub(a, b)
  if trimmed == "" then return end
  S.history[#S.history + 1] = text
  if #S.history > 50 then table.remove(S.history, 1) end
  S.ed:clear()
  S.mods = {}
  if trimmed:sub(1, 1) == "/" and not trimmed:find("\n", 1, true) then return cmd(trimmed) end
  if S.busy then
    S.ed:set(text)
    return S.flashMsg("Claude is still working (Ctrl+C to interrupt)")
  end
  if not S.key then return setup.keyScreen(S) end
  agent.send(S, text)
end

-------------------------------------------------------------------- drops
local OSFILES = { ["init.lua"] = "/init.lua", ["bios.lua"] = "/claude/bios.lua" }
for _, m in ipairs({ "app", "agent", "api", "edit", "gfx", "http", "json", "md", "net", "pool", "poolcmd", "setup", "sha256", "store", "tapefs", "tools", "ui", "worker" }) do
  OSFILES[m .. ".lua"] = "/claude/" .. m .. ".lua"
end

local function onDrop(name, data)
  name = tostring(name):gsub("\\", "/")
  local base = name:match("([^/]+)$") or name
  S.drops = S.drops or {}
  S.drops[#S.drops + 1] = { name = name, base = base, data = data }
  S.dropAt = computer.uptime()
  kernel.log("I", "drop " .. #data .. "B")
end

local function processDrops()
  local drops = S.drops
  S.drops = nil
  local osf, saved = {}, 0
  for _, d in ipairs(drops) do
    local dest = OSFILES[d.base]
    if dest then
      d.dest = dest
      osf[#osf + 1] = d
    else
      local path = fs.canonical("/home/" .. d.name)
      if fs.write(path, d.data) then saved = saved + 1 end
    end
  end
  if saved > 0 then S.flashMsg("Saved " .. saved .. " dropped file(s) in /home", gfx.c.green) end
  if #osf > 0 then S.overlay, S.overlayData = "drop", { files = osf } end
  S.dirty = true
end

function S.installDrop(install)
  local files = S.overlayData.files
  S.overlay = nil
  if not install then
    for _, d in ipairs(files) do fs.write("/home/drop/" .. d.base, d.data) end
    S.flashMsg("Saved in /home/drop", gfx.c.green)
    return
  end
  for _, d in ipairs(files) do
    local f, err = load(d.data, "=" .. d.base)
    if not f then
      S.flashMsg(d.base .. " has a syntax error; nothing installed", gfx.c.red)
      kernel.log("E", "drop syntax " .. d.base .. ": " .. tostring(err))
      return
    end
  end
  for _, d in ipairs(files) do fs.writeSafe(d.dest, d.data) end
  kernel.log("I", "update installed " .. #files .. " files")
  local hasBios = false
  for _, d in ipairs(files) do if d.base == "bios.lua" then hasBios = true end end
  if hasBios and setup.biosState() ~= "Claude BIOS (current)" then
    S.confirm("Write the new BIOS to the EEPROM too?", function() setup.writeBios(); S.shutdown(true) end,
      { nofn = function() S.shutdown(true) end })
  else
    S.shutdown(true)
  end
end

-------------------------------------------------------------------- /tape
-- /tape                 list tape drives and what is on their tapes
-- /tape format <id>     prepare a tape for files (wipes its file list)
-- /tape compact <id>    reclaim the space of deleted or replaced files
local function tapeDrives()
  local out = {}
  for _, m in ipairs(fs.mounts()) do if m.tape then out[#out + 1] = m end end
  return out
end
local function findTape(id)
  id = tostring(id or ""):gsub("^/mnt/", ""):gsub("/$", "")
  local found
  for _, m in ipairs(tapeDrives()) do
    if #id >= 3 and m.addr:sub(1, #id) == id then found = m end
  end
  if not found and #tapeDrives() == 1 and id == "" then found = tapeDrives()[1] end
  return found
end
function S.tapeCmd(arg)
  local sub, id = arg:match("^(%S*)%s*(%S*)")
  local drives = tapeDrives()
  if #drives == 0 then return S.flashMsg("No Tape Drive connected", gfx.c.red) end
  if sub == "" or sub == "list" then
    local lines = {}
    for _, m in ipairs(drives) do
      local ok, i = pcall(m.tape.info, m.tape)
      if not ok then lines[#lines + 1] = "  " .. m.path .. "  " .. tostring(i)
      elseif not i.formatted then lines[#lines + 1] = string.format("  %s  %s: %d KB tape, not formatted (/tape format %s)", m.path, tostring(i.label or "tape"), math.floor((i.size or 0) / 1024), m.addr:sub(1, 3))
      else
        lines[#lines + 1] = string.format("  %s  %s: %d files, %d KB used, %d KB free, %d KB reclaimable (/tape compact)", m.path,
          tostring(i.label or "tape"), i.files, math.floor(i.used / 1024), math.floor(i.free / 1024), math.floor(i.waste / 1024))
      end
    end
    agent.note(S, S.conv, "Tape drives:\n" .. table.concat(lines, "\n"))
  elseif sub == "format" then
    local m = findTape(id)
    if not m then return S.flashMsg("Which tape? /tape format <id> (see /tape)", gfx.c.red) end
    local okP, inPool = pcall(m.tape.isDirectory, m.tape, "pool")
    if okP and inPool then
      return S.flashMsg("That tape holds storage pool data: /pool remove " .. tostring(m.tape:id()) .. " first", gfx.c.red)
    end
    S.confirm("Format the tape in " .. m.path .. "? Its file list is wiped; anything on it is lost.", function()
      local ok, err = m.tape:format("Claude tape")
      kernel.log("I", "tape format " .. tostring(ok))
      S.flashMsg(ok and ("Tape in " .. m.path .. " is ready for files") or ("Format failed: " .. tostring(err)), ok and gfx.c.green or gfx.c.red)
    end, { title = "Format tape", col = gfx.c.red })
  elseif sub == "compact" then
    local m = findTape(id)
    if not m then return S.flashMsg("Which tape? /tape compact <id>", gfx.c.red) end
    if S.busy then return S.flashMsg("Claude is still working") end
    S.busy, S.t0, S.status = true, computer.uptime(), "compacting the tape"
    S.spawn(function()
      local freed, err = m.tape:compact(function() S.wait(0) end)
      S.busy, S.status = false, nil
      S.flashMsg(freed and ("Tape compacted: " .. math.floor(freed / 1024) .. " KB freed") or ("Compact failed: " .. tostring(err)),
        freed and gfx.c.green or gfx.c.red)
    end)
  else
    S.flashMsg("Usage: /tape, /tape format <id>, /tape compact <id>", gfx.c.red)
  end
  S.dirty = true
end

-------------------------------------------------------------------- /clone
-- Copies Claude OS onto another drive (a fresh hard disk in this computer, then moved to a new
-- one): /init.lua and /claude/*.lua. "/clone <drive> data" also copies /claude/data (key,
-- settings, chats), so the new computer starts without setup (an encrypted key still needs its
-- passphrase and a tier 2+ Data Card there).
function S.clone(arg)
  local target, withData = arg:match("^(%S+)%s*(%S*)$")
  if not target then return S.flashMsg("Usage: /clone /mnt/<drive> [data]", gfx.c.red) end
  target = fs.canonical(target)
  local addr = fs.resolve(target)
  if addr == fs.resolve("/") then return S.flashMsg("That is the boot drive; pick another drive under /mnt/", gfx.c.red) end
  local info = fs.info(target)
  if info.readOnly then return S.flashMsg("That drive is read-only", gfx.c.red) end
  local files = { { "/init.lua", "/init.lua" } }
  for _, n in ipairs(fs.list("/claude") or {}) do
    if n:sub(-4) == ".lua" or n == "manifest.txt" then files[#files + 1] = { "/claude/" .. n, "/claude/" .. n } end
  end
  if withData == "data" then
    local function walk(dir)
      for _, n in ipairs(fs.list(dir) or {}) do
        if n:sub(-1) == "/" then walk(dir .. "/" .. n:sub(1, -2))
        elseif not n:match("%.new$") then files[#files + 1] = { dir .. "/" .. n, dir .. "/" .. n } end
      end
    end
    walk("/claude/data")
  end
  local bytes = 0
  for _, f in ipairs(files) do
    local data = fs.read(f[1])
    if data then
      local ok, err = fs.write(target .. f[2], data)
      if not ok then
        kernel.log("W", "clone failed at " .. f[1] .. ": " .. tostring(err))
        return S.flashMsg("Clone failed at " .. f[1] .. ": " .. tostring(err), gfx.c.red)
      end
      bytes = bytes + #data
    end
    kernel.yield()
  end
  pcall(component.invoke, addr, "setLabel", "Claude OS")
  kernel.log("I", "clone files=" .. #files .. " bytes=" .. bytes .. " data=" .. tostring(withData == "data"))
  agent.note(S, S.conv, string.format("Copied Claude OS to %s (%d files, %d KB%s). Put that drive in the new computer with a Claude BIOS EEPROM (/flash-spare makes one).",
    target, #files, math.floor(bytes / 1024), withData == "data" and ", with your key, settings and chats" or ""))
  S.dirty = true
end

-------------------------------------------------------------------- /run
-- Runs a Lua program full-screen; Claude OS comes back when it returns, errors, or the user
-- presses Ctrl+Alt+C. Programs get the plain OpenComputers API (component, computer with
-- pullSignal, unicode) plus a little OpenOS compatibility: require("component" | "computer" |
-- "event"), event.pull([timeout], [name]) and os.sleep(seconds). No shell, term or io.
local INTERRUPT = {}
function S.runProgram(path)
  if S.busy then return S.flashMsg("Claude is still working (Ctrl+C to interrupt)") end
  if not path or path == "" then return S.flashMsg("Usage: /run <path to a .lua file>", gfx.c.red) end
  if path:sub(1, 1) ~= "/" then path = "/home/" .. path end
  path = fs.canonical(path)
  local src, err = fs.read(path)
  if not src then return S.flashMsg("Cannot read " .. path .. ": " .. tostring(err), gfx.c.red) end
  local held = {}
  local function pull(timeout)
    local sig = table.pack(computer.pullSignal(timeout))
    if sig[1] == "key_down" or sig[1] == "key_up" then
      local code = sig[4]
      if code == 29 or code == 157 then held.ctrl = sig[1] == "key_down" end
      if code == 56 or code == 184 then held.alt = sig[1] == "key_down" end
      if sig[1] == "key_down" and code == 46 and held.ctrl and held.alt then error(INTERRUPT, 0) end
    end
    return table.unpack(sig, 1, sig.n)
  end
  local comp = setmetatable({ pullSignal = pull }, { __index = computer })
  local function sleep(t)
    local deadline = computer.uptime() + (tonumber(t) or 0)
    repeat pull(math.max(0, deadline - computer.uptime())) until computer.uptime() >= deadline
  end
  local event = { pull = function(...)
    local a = table.pack(...)
    local timeout, name = nil, a[1]
    if type(a[1]) == "number" then timeout, name = a[1], a[2] end
    local deadline = timeout and computer.uptime() + timeout
    repeat
      local sig = table.pack(pull(deadline and math.max(0, deadline - computer.uptime()) or nil))
      if sig.n > 0 and (not name or sig[1] == name) then return table.unpack(sig, 1, sig.n) end
    until deadline and computer.uptime() >= deadline
  end }
  local env = setmetatable({ computer = comp, os = setmetatable({ sleep = sleep }, { __index = os }), fs = fs },
    { __index = _G })
  env._G = env
  local dir = fs.parent(path)
  local function find(rel) -- a path relative to the program's folder, or absolute
    if rel:sub(1, 1) == "/" then return fs.canonical(rel) end
    return fs.canonical(dir .. "/" .. rel)
  end
  env.loadfile = function(p) local s, e = fs.read(find(p)); if not s then return nil, e end; return load(s, "=" .. find(p), "t", env) end
  env.dofile = function(p) local f, e = env.loadfile(p); if not f then error(e, 2) end; return f() end
  -- require: built-ins, then <name>.lua (dots = folders) in the program's folder, its lib/,
  -- /home/lib and lib/ on every drive (so a big program can spread over several Raids)
  local loaded = {}
  env.require = function(n)
    if n == "component" then return component elseif n == "computer" then return comp
    elseif n == "event" then return event elseif n == "filesystem" then return fs
    elseif n == "pool" then return require("pool") end
    if loaded[n] ~= nil then return loaded[n] end
    local rel = tostring(n):gsub("%.", "/") .. ".lua"
    local tries = { dir .. "/" .. rel, dir .. "/lib/" .. rel, "/home/lib/" .. rel }
    for _, m in ipairs(fs.mounts()) do tries[#tries + 1] = m.path .. "lib/" .. rel end
    for _, p in ipairs(tries) do
      p = fs.canonical(p)
      local s = fs.exists(p) and fs.read(p)
      if s then
        local f, e = load(s, "=" .. p, "t", env)
        if not f then error(e, 2) end
        local v = f(n)
        if v == nil then v = true end
        loaded[n] = v
        return v
      end
    end
    error("module '" .. tostring(n) .. "' not found (looked in the program's folder, its lib/, /home/lib and lib/ on every drive)", 2)
  end
  local f, lerr = load(src, "=" .. path, "t", env)
  if not f then
    agent.note(S, S.conv, "Could not start " .. path .. ": " .. tostring(lerr), "error")
    S.dirty = true
    return
  end
  kernel.log("I", "run " .. path)
  gfx.direct(true) -- the program draws on the screen itself
  pcall(component.invoke, kernel.gpu, "setBackground", 0x000000)
  pcall(component.invoke, kernel.gpu, "setForeground", 0xFFFFFF)
  pcall(component.invoke, kernel.gpu, "fill", 1, 1, gfx.W, gfx.H, " ")
  local ok, e = xpcall(f, debug.traceback)
  kernel.yield() -- in case the machine stopped the program for running too long
  gfx.init()     -- restores the palette, resolution and video buffer
  gfx.full()
  S.mods = {}
  if not ok and e ~= INTERRUPT then
    kernel.log("W", "run failed " .. path .. ": " .. tostring(e):sub(1, 200))
    agent.note(S, S.conv, path .. " stopped with an error:\n" .. tostring(e), "error")
  else
    S.flashMsg(e == INTERRUPT and "Program stopped (Ctrl+Alt+C)" or "Program ended", gfx.c.green)
  end
  S.dirty = true
end

-------------------------------------------------------------------- workers
function S.scanWorkers(report)
  if not net.available() then
    if report then S.flashMsg("No network card in this computer", gfx.c.red) end
    return
  end
  S.spawn(function()
    local found, err = net.discover(S.wait, 2)
    if report and S.conv then
      local lines = {}
      for _, w in ipairs(found or {}) do
        lines[#lines + 1] = string.format("  %s  (%s)  %d components, %d KB free", w.name, w.id, w.n, math.floor(w.mem / 1024))
      end
      agent.note(S, S.conv, found and (#found .. " worker computer(s) answered" .. (#found > 0 and ":\n" .. table.concat(lines, "\n") or
        ". Check that each worker is running, has the same token (/worker-flash) and is connected through relays or the rack.")) or
        ("Worker search failed: " .. tostring(err)), found and "info" or "error")
    end
    S.dirty = true
  end)
end

-------------------------------------------------------------------- /update
-- Release signing key (EC P-256, X.509 DER). Releases are signed on the publisher's PC
-- (tools/Sign.java); with a Tier 3 Data Card, /update refuses anything not signed by it.
local UPDATE_PUBKEY = "3059301306072a8648ce3d020106082a8648ce3d0301070342000456ee202db0256db8dbfc5592b21111c9d2ae5605b84f73cdd148c26d07da6526b8cf857fbc37ffc769fcf004fe0e4875b7344e114777f62a1160ac39c32d89dc"
local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end

-- "verified", or nil + reason. Needs a Tier 3 Data Card (ecdsa); "nocard" without one.
function S.verifyManifest(man, sigHex)
  local a = component.list("data")()
  local card = a and component.proxy(a)
  if not (card and card.ecdsa and card.deserializeKey) then return "nocard" end
  if not sigHex or not sigHex:match("^%x+%s*$") then return nil, "the release has no signature" end
  -- Data card calls return nil + reason (e.g. "not enough energy") instead of raising.
  local key, kerr = S.cardCall(card, "deserializeKey", 20, unhex(UPDATE_PUBKEY), "ec-public")
  if not key then return nil, "cannot load the release key: " .. tostring(kerr) end
  local good, gerr = S.cardCall(card, "ecdsa", 20 + #man * 0.1, man, key, unhex(sigHex:match("%x+")))
  if good == true then return "verified" end
  if good == nil and gerr then return nil, "the Data Card could not check the signature: " .. tostring(gerr) end
  return nil, "the release signature does not match"
end

-- Calls a Data Card method. The card takes its energy from the network's stored energy
-- (ECDSA: 10 + 0.1 per byte by default) and answers nil, "not enough energy" when short:
-- then wait for the network to refill, up to ~60 s.
-- Returns the result, or nil + reason.
function S.cardCall(card, method, need, ...)
  local err
  for _ = 1, 30 do
    local ok, r, e = pcall(card[method], ...)
    if ok and r ~= nil then return r end
    err = tostring(ok and e or r)
    if not err:find("energy", 1, true) then return nil, err end
    if computer.maxEnergy() < need then
      return nil, string.format("not enough energy: this needs %.0f, but the network stores at most %.0f (add a Capacitor)", need, computer.maxEnergy())
    end
    kernel.log("W", string.format("data card %s waits for energy need=%.0f have=%.0f", method, need, computer.energy()))
    S.status = string.format("waiting for energy for the Data Card (%.0f needed, %.0f stored)", need, computer.energy())
    S.dirty = true
    S.wait(2)
  end
  return nil, string.format("%s (waited a minute; the network has %.0f of %.0f stored)", err, computer.energy(), computer.maxEnergy())
end

-- SHA-256 as hex, in plain Lua (sha256.lua): any computer can check downloads, no energy.
-- Not the Data Card's sha256: in game it returns nothing for inputs over its 8 KB soft limit.
function S.sha256hex(data)
  return require("sha256").hex(data, function() S.wait(0) end)
end
-- Downloads manifest.txt and every file it lists from settings.update_url, checks sizes and
-- syntax, then swaps them in and reboots. Nothing changes unless every file checks out.
function S.update()
  if S.busy then return S.flashMsg("Claude is still working") end
  local http = require("http")
  S.spawn(function()
    S.busy, S.cancel, S.t0, S.status = true, false, computer.uptime(), "checking for updates"
    local base = S.settings.update_url
    local function fail(msg)
      kernel.log("W", "update failed: " .. msg)
      agent.note(S, S.conv, "Update failed: " .. msg, "error")
      S.busy, S.status = false, nil
    end
    local code, man, err = http.fetch(base .. "manifest.txt", nil, nil, "GET", S.wait, 30)
    if code ~= 200 or not man then return fail("manifest: " .. tostring(code or err)) end
    local scode, sig = http.fetch(base .. "manifest.sig", nil, nil, "GET", S.wait, 30)
    local vstate, verr = S.verifyManifest(man, scode == 200 and sig or nil)
    if not vstate then return fail(verr .. " (nothing was installed)") end
    kernel.log("I", "update manifest " .. vstate)
    local files = {}
    local i = 1
    while i <= #man do -- plain finds: the manifest may grow past 500 bytes
      local j = man:find("\n", i, true) or #man + 1
      local line = man:sub(i, j - 1)
      i = j + 1
      local n, size, sha = line:match("^(%S+)%s+(%d+)%s*(%x*)")
      if n and n ~= "claude-install.lua" then files[#files + 1] = { name = n, size = tonumber(size), sha = sha ~= "" and sha or nil } end
    end
    local changed = {}
    for i, f in ipairs(files) do
      if S.cancel then return fail("cancelled") end
      S.status = string.format("downloading %s (%d/%d)", f.name, i, #files)
      S.dirty = true
      local dest = f.name == "init.lua" and "/init.lua" or ("/claude/" .. f.name)
      local c2, data, e2 = http.fetch(base .. f.name, nil, nil, "GET", S.wait, 60)
      if c2 ~= 200 or not data then return fail(f.name .. ": " .. tostring(c2 or e2)) end
      if #data ~= f.size then return fail(f.name .. ": size " .. #data .. " ~= " .. f.size) end
      if f.sha then
        S.status = string.format("checking %s (%d/%d)", f.name, i, #files)
        if S.sha256hex(data) ~= f.sha then return fail(f.name .. ": SHA-256 does not match the manifest (nothing was installed)") end
      end
      if f.name:sub(-4) == ".lua" and not load(data, "=" .. f.name) then return fail(f.name .. ": syntax error") end
      if fs.read(dest) ~= data then
        fs.write("/claude/update/" .. f.name, data)
        changed[#changed + 1] = { name = f.name, dest = dest }
      end
      data = nil
    end
    S.busy, S.status = false, nil
    local how = vstate == "verified" and "signature verified with the Tier 3 Data Card" or
      "not signature-checked: that needs a Tier 3 Data Card"
    if #changed == 0 then
      agent.note(S, S.conv, "Claude OS is up to date (" .. #files .. " files checked; " .. how .. ").")
      return
    end
    local names = {}
    for _, f in ipairs(changed) do names[#names + 1] = f.name end
    S.confirm("Install " .. #changed .. " updated file(s) and restart? (" .. how .. ")\n" .. table.concat(names, ", "), function()
      for _, f in ipairs(changed) do
        fs.writeSafe(f.dest, fs.read("/claude/update/" .. f.name))
        fs.remove("/claude/update/" .. f.name)
      end
      kernel.log("I", "update installed " .. #changed .. " files")
      if setup.biosState() == "Claude BIOS (older)" then setup.writeBios() end
      S.shutdown(true)
    end, { title = "Update" })
  end)
end

-------------------------------------------------------------------- input
local MODKEYS = { [42] = "shift", [54] = "shift", [29] = "ctrl", [157] = "ctrl", [56] = "alt", [184] = "alt" }

local function keyDown(ch, code)
  local mods = S.mods
  if MODKEYS[code] then mods[MODKEYS[code]] = true; return end
  S.dirty = true
  if S.overlay == "settings" then return settingsKey(ch, code) end
  if S.overlay == "help" then S.overlay = nil; return end
  if S.overlay == "confirm" or S.overlay == "drop" then
    local k = string.char(ch % 256):lower()
    if S.overlay == "drop" then
      if k == "y" then S.installDrop(true) elseif k == "n" or isCancel(ch, code) then S.installDrop(false) end
      return
    end
    local cf = S.overlayData
    if k == "y" or code == 28 then S.overlay = nil; cf.fn()
    elseif k == "n" or isCancel(ch, code) then S.overlay = nil; if cf.nofn then cf.nofn() end end
    return
  end
  if S.ask then
    local k = string.char(ch % 256):lower()
    if k == "y" or code == 28 then S.ask.answer = "yes"
    elseif k == "a" then S.ask.answer = "always"
    elseif k == "n" or isCancel(ch, code) then S.ask.answer = "no" end
    return
  end
  local R = S.R or { ch = 20 }
  if isCancel(ch, code) then -- Ctrl+C
    if S.busy then S.cancel = true; S.status = "interrupting"
    elseif mods.ctrl then S.ed:clear() end
    return
  end
  if code == 59 then return S.open("help") end
  if code == 60 then return S.open("settings") end
  if code == 61 then S.settings.sidebar = not S.settings.sidebar; store.saveSettings(S.settings); return end
  if code == 62 then S.settings.tasks_panel = not S.settings.tasks_panel; store.saveSettings(S.settings); return end
  if code == 15 then -- Tab
    if mods.shift then return S.cycleMode() end
    local t = S.ed:text()
    if t:sub(1, 1) == "/" then
      for _, c in ipairs(COMMANDS) do
        if c:sub(1, #t) == t and c ~= t then S.ed:set(c); return end
      end
    end
    return
  end
  if code == 201 then S.scroll = S.scroll + R.ch - 2; return end
  if code == 209 then S.scroll = math.max(0, S.scroll - (R.ch - 2)); return end
  if mods.ctrl and code == 199 then S.scroll = 1e9; return end
  if mods.ctrl and code == 207 then S.scroll = 0; return end
  if mods.ctrl and ch == 14 then return S.newChat() end
  if mods.ctrl and (code == 200 or code == 208) then
    local list = S.list or {}
    local cur = 0
    for i, e in ipairs(list) do if S.conv and e.id == S.conv.id then cur = i end end
    local nxt = list[cur + (code == 208 and 1 or -1)]
    if nxt then S.openChat(nxt.id) end
    return
  end
  local res = S.ed:key(ch, code, mods)
  if res == "submit" then submit() end
end

local function handle(sig)
  local ev = sig[1]
  if ev == "key_down" or ev == "touch" or ev == "clipboard" then -- remember who is using it (for /lock)
    local who = sig[ev == "touch" and 6 or (ev == "clipboard" and 4 or 5)]
    if type(who) == "string" and who ~= "" then S.lastPlayer = who end
  end
  if ev == "key_down" then keyDown(sig[3] or 0, sig[4] or 0)
  elseif ev == "key_up" then
    local m = MODKEYS[sig[4] or 0]
    if m then S.mods[m] = nil end
  elseif ev == "clipboard" then
    if S.overlay == "settings" and S.setui.edit then S.setui.edit:insert(sig[3])
    elseif not S.overlay and not S.ask then S.ed:insert(sig[3]) end
    S.dirty = true
  elseif ev == "touch" then
    if not ui.click(sig[3], sig[4], sig[5]) and S.overlay then S.overlay = nil end
    S.dirty = true
  elseif ev == "scroll" then
    local x, dir = sig[3], sig[5] or 0
    if S.R and x <= S.R.sw then S.sideScroll = math.max(0, (S.sideScroll or 0) - dir * 3)
    else S.scroll = math.max(0, S.scroll + dir * 3) end
    S.dirty = true
  elseif ev == "drop_file" then onDrop(sig[3], sig[4] or "")
  elseif ev == "modem_message" then net.handle(sig)
  elseif ev == "screen_resized" then kernel.fitScreen(S.settings.fit_screen); gfx.init(); S.dirty = true
  elseif ev == "component_added" or ev == "component_removed" then fs.remount()
  end
end

-------------------------------------------------------------------- main
function app.main()
  gfx.init()
  S.settings = store.loadSettings()
  if not S.settings.log_tag then
    math.randomseed(computer.uptime() * 1000 + (os.time() or 0) % 100000)
    S.settings.log_tag = string.format("%06x", math.random(0, 0xFFFFFF))
    store.saveSettings(S.settings)
  end
  kernel.loadLogConfig(S.settings)
  fs.makeDirectory("/home")
  S.ed = edit.new({ multi = true, hist = S.history })
  setup.ensure(S)
  if not S.settings.worker_token or S.settings.worker_token == "" then
    local card = store.dataCard()
    local raw = card and card.random(12)
    local t = {}
    for i = 1, 12 do t[i] = string.format("%02x", raw and raw:byte(i) or math.random(0, 255)) end
    S.settings.worker_token = table.concat(t)
    store.saveSettings(S.settings)
  end
  net.init(S.settings.worker_token)
  if net.available() then S.scanWorkers(false) end
  S.list = store.list()
  S.newChat()
  kernel.log("I", "ready mem=" .. computer.freeMemory() .. " res=" .. gfx.W .. "x" .. gfx.H .. " vram=" .. tostring(gfx.buffered))
  local nextFrame = 0
  while true do
    local now = computer.uptime()
    local timeout = math.max(0, math.min(nextWake() - now, 1))
    if S.dirty then timeout = math.min(timeout, math.max(0, nextFrame - now)) end
    if S.busy then timeout = math.min(timeout, 0.25) end -- spinner
    if S.drops then timeout = math.min(timeout, 0.5) end
    local sig = kernel.pull(timeout)
    if sig then
      handle(sig)
      while kernel.pending() > 0 do handle(kernel.pull(0)) end
    end
    runTasks()
    if S.drops and computer.uptime() - S.dropAt > 1 then processDrops() end
    if S.needKey and not S.busy then S.needKey = false; setup.keyScreen(S) end
    kernel.logTick()
    if S.busy then S.dirty = true end
    if computer.uptime() - (S.lastTop or 0) >= 2 then -- keep the top bar (free memory) current
      S.lastTop = computer.uptime()
      if not S.dirty and not S.overlay then ui.drawTop(S) end
    end
    if S.dirty and computer.uptime() >= nextFrame then
      S.dirty = false
      ui.draw(S)
      nextFrame = computer.uptime() + (S.busy and 0.2 or 0.05)
    end
  end
end

return app
