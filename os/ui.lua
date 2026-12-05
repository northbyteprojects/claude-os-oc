-- Screen layout and drawing. Everything is redrawn into the VRAM buffer each frame
-- (cheap: VRAM calls cost nothing) and shown with one bitblt. Wrapped lines are cached
-- per chat item and dropped again for off-screen items when memory runs low.
local gfx = require("gfx")
local md = require("md")
local api = require("api")
local ui = {}
local c = gfx.c

local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local fg = {
  n = c.text, b = c.white, i = c.head, bi = c.white, c = c.icode, h = c.accent, k = c.text, m = c.dim,
  a = c.blue, u = c.dim, s = c.dim, acc = c.accent, ok = c.green, err = c.red, warn = c.yellow, dim = c.dim,
  usr = c.white,
}
local kindBg = { code = c.code, user = c.user }

-------------------------------------------------------------------- text helpers
local function words(line)
  local out, i = {}, 1
  while i <= #line do
    local j = line:find(" ", i, true) or #line + 1
    out[#out + 1] = line:sub(i, j - 1)
    i = j + 1
  end
  return out
end

-- Plain word wrap (user text, notes, tool output). Returns an array of strings.
function ui.wrap(text, w)
  local out = {}
  local i = 1
  text = tostring(text or "")
  repeat
    local j = text:find("\n", i, true) or #text + 1
    local para = text:sub(i, j - 1)
    if para:find("\t", 1, true) then -- expand tabs with plain finds (para may be long)
      local t, k = {}, 1
      repeat
        local q = para:find("\t", k, true) or #para + 1
        t[#t + 1] = para:sub(k, q - 1)
        k = q + 1
      until k > #para + 1
      para = table.concat(t, "    ")
    end
    i = j + 1
    local lead = 0 -- keep leading indentation (code in tool output)
    while para:byte(lead + 1) == 32 and lead < w / 2 do lead = lead + 1 end
    local cur, curw = {}, 0
    if lead > 0 then para = para:sub(lead + 1); cur[1] = string.rep(" ", lead - 1); curw = lead - 1 end
    for _, word in ipairs(words(para)) do
      local ww = gfx.width(word)
      if curw > 0 and curw + 1 + ww > w then
        out[#out + 1] = table.concat(cur, " "); cur, curw = {}, 0
      end
      while ww > w do -- hard split
        local head = gfx.clip(word, w - curw - (curw > 0 and 1 or 0))
        if head == "" then out[#out + 1] = table.concat(cur, " "); cur, curw = {}, 0; head = gfx.clip(word, w) end
        cur[#cur + 1] = head
        out[#out + 1] = table.concat(cur, " "); cur, curw = {}, 0
        word = word:sub(#head + 1)
        ww = gfx.width(word)
      end
      if word ~= "" or #cur == 0 then
        cur[#cur + 1] = word
        curw = curw + (curw > 0 and 1 or 0) + ww
      end
    end
    out[#out + 1] = table.concat(cur, " ")
  until i > #text + 1
  return out
end

local function L(kind, indent, ...) return { kind = kind, indent = indent or 0, ... } end
local function seg(t, s) return { t = t, s = s } end

-------------------------------------------------------------------- chat items -> lines
local STATUS = { input = { "dim", "" }, queued = { "dim", "" }, ask = { "warn", "  waiting for your answer" },
  running = { "warn", "  running…" }, ok = { "ok", "" }, error = { "err", "" }, denied = { "err", "  denied" } }

local function build(it, w)
  local out = {}
  local k = it.k
  if k == "user" then
    for n, l in ipairs(ui.wrap(it.text, w - 4)) do
      out[#out + 1] = L("user", 1, seg(n == 1 and "› " or "  ", "acc"), seg(l, "usr"))
    end
  elseif k == "text" then
    local text = it.text or (it._b and api.partial(it._b)) or ""
    for _, l in ipairs(md.render(text, w - 2)) do l.indent = (l.indent or 0) + 1; out[#out + 1] = l end
    if it._b then out[#out + 1] = L("p", 1, seg("▍", "acc")) end
  elseif k == "think" then
    local text = it.text or (it._b and api.partial(it._b)) or ""
    if it._b and text == "" then out[1] = L("p", 1, seg("✻ Thinking…", "acc"))
    elseif text == "" then out[1] = L("p", 1, seg("✻ Thought", "dim"))
    else
      local lines = ui.wrap(text, w - 4)
      out[1] = L("p", 1, seg("✻ ", "acc"), seg(lines[1], "i"))
      for n = 2, math.min(#lines, it.open and #lines or 6) do out[#out + 1] = L("p", 3, seg(lines[n], "dim")) end
      if #lines > 6 and not it.open then out[#out + 1] = L("p", 3, seg("… (" .. (#lines - 6) .. " more lines, click to expand)", "dim")) end
    end
  elseif k == "tool" then
    local st = STATUS[it.status or "ok"] or STATUS.ok
    local name = it.summary or it.name or "?"
    if it._b then name = (it.name or "?") .. "  " .. #api.partial(it._b) .. " B…" end
    out[1] = L("p", 1, seg("● ", st[1]), seg(name, "b"), seg(st[2], st[1]))
    if it.result and it.result ~= "" then
      local lines = ui.wrap(it.result, w - 8)
      local max = it.open and #lines or 4
      for n = 1, math.min(#lines, max) do
        out[#out + 1] = L("p", 3, seg(n == 1 and "⎿ " or "  ", "dim"), seg(lines[n], it.status == "error" and "err" or "dim"))
      end
      if #lines > max then out[#out + 1] = L("p", 5, seg("… " .. (#lines - max) .. " more lines (click)", "dim")) end
    end
  elseif k == "note" then
    local s = it.lvl == "error" and "err" or it.lvl == "warn" and "warn" or "dim"
    for n, l in ipairs(ui.wrap(it.text, w - 4)) do out[#out + 1] = L("p", 1, seg(n == 1 and "※ " or "  ", s), seg(l, s)) end
  end
  return out
end

local function lines(it, w)
  local v = (it.v or 0) + (it.open and 1000000 or 0)
  if it._lines and it._w == w and it._lv == v and not it._b then return it._lines end
  local ls = build(it, w)
  it._lines, it._w, it._lv, it._h = ls, w, v, #ls
  return ls
end

-------------------------------------------------------------------- drawing primitives
local function drawLine(l, x0, y, w)
  local bg = kindBg[l.kind] or c.bg
  gfx.fill(x0, y, w, 1, bg)
  local x = x0 + (l.indent or 0)
  if l.kind == "hr" then gfx.text(x, y, string.rep("─", w - (l.indent or 0) - 1), c.dim, bg); return end
  if l.kind == "quote" then gfx.text(x - 2, y, "▎", c.dim, bg) end
  for _, s in ipairs(l) do
    local f = fg[s.s] or c.text
    if l.kind == "h1" or l.kind == "h2" or l.kind == "h3" then f = s.s == "m" and c.dim or c.accent end
    local sbg = (s.s == "c") and c.code or bg
    x = x + gfx.text(x, y, s.t, f, sbg, x0 + w - x)
    if x >= x0 + w then break end
  end
end

local hits
local function hit(x, y, w, h, fn) hits[#hits + 1] = { x, y, x + w - 1, y + h - 1, fn } end
function ui.click(x, y, btn)
  if type(x) ~= "number" or type(y) ~= "number" or not hits then return false end
  for i = #hits, 1, -1 do
    local h = hits[i]
    if x >= h[1] and x <= h[3] and y >= h[2] and y <= h[4] then h[5](x, y, btn); return true end
  end
  return false
end

local function fmtk(n)
  n = n or 0
  if n >= 1e6 then return string.format("%.1fM", n / 1e6) end
  if n >= 1e3 then return string.format("%.1fk", n / 1e3) end
  return string.format("%.0f", n)
end
ui.fmtk = fmtk

local MODES = { default = { "Default", c.dim }, acceptEdits = { "Accept edits", c.green },
  plan = { "Plan (read-only)", c.blue }, bypass = { "Bypass permissions", c.red } }
ui.MODES = MODES

-------------------------------------------------------------------- regions
function ui.layout(S)
  local W, H = gfx.W, gfx.H
  local R = {}
  R.sw = S.settings.sidebar and math.max(20, math.floor(W * 0.17)) or 0
  local tasks = S.conv and #S.conv.tasks > 0 and S.settings.tasks_panel
  R.tw = tasks and math.max(24, math.floor(W * 0.2)) or 0
  R.cx = R.sw + 2
  R.cw = W - R.sw - R.tw - 2
  local rows = S.ed:layout(R.cw - 4)
  R.irows = math.min(#rows, 8)
  R.iy = H - 1 - R.irows -- input border line
  R.cy, R.ch = 2, R.iy - 2
  return R
end

-------------------------------------------------------------------- parts
-- Free memory as it is after Lua's next clean-up: the highest reading of the last 8 samples
-- (one per top-bar draw), since uncollected garbage only ever lowers the raw figure.
function ui.freeMem(S)
  local now = computer.uptime()
  S.memS = S.memS or {}
  if not S.memT or now - S.memT >= 2 then
    S.memT = now
    S.memS[#S.memS + 1] = computer.freeMemory()
    if #S.memS > 8 then table.remove(S.memS, 1) end
  end
  local best = 0
  for _, v in ipairs(S.memS) do if v > best then best = v end end
  return best
end

local function topbar(S, R)
  local W = gfx.W
  gfx.fill(1, 1, W, 1, c.side)
  local m = api.model(S.settings.model)
  local parts = { m.name .. " · " .. S.settings.effort }
  if S.ctx then parts[#parts + 1] = "ctx " .. fmtk(S.ctx) end
  local net = require("net")
  if #net.workers > 0 then parts[#parts + 1] = #net.workers .. " worker" .. (#net.workers > 1 and "s" or "") end
  if S.conv then parts[#parts + 1] = string.format("$%.4f", S.conv.cost or 0) end
  parts[#parts + 1] = string.format("session $%.4f", S.sessionCost or 0)
  local cr = tonumber(S.settings.credit_usd) or 0
  if cr > 0 then parts[#parts + 1] = string.format("credit ~$%.2f", cr - (tonumber(S.settings.credit_spent) or 0)) end
  parts[#parts + 1] = fmtk(ui.freeMem(S)) .. "B free"
  local right = table.concat(parts, "  │  ") .. " "
  local rw = gfx.width(right)
  local x = 2 + gfx.text(2, 1, "✻ Claude", c.accent, c.side)
  if S.conv then gfx.text(x, 1, "  " .. S.conv.title, c.dim, c.side, W - rw - x - 2) end
  gfx.text(W - rw + 1, 1, right, c.text, c.side)
  hit(W - rw + 1, 1, rw, 1, function() S.open("settings") end)
end

local function sidebar(S, R)
  if R.sw == 0 then return end
  local H, sw = gfx.H, R.sw
  gfx.fill(1, 2, sw, H - 1, c.side)
  gfx.text(2, 3, gfx.pad("+ New chat", sw - 2), S.busy and c.dim or c.text, c.panel)
  hit(1, 3, sw, 1, function() S.newChat() end)
  local list = S.list or {}
  local top, rows = 5, H - 8
  S.sideScroll = math.max(0, math.min(S.sideScroll or 0, #list - rows))
  for n = 1, rows do
    local e = list[n + S.sideScroll]
    if not e then break end
    local y = top + n - 1
    local cur = S.conv and e.id == S.conv.id
    gfx.text(2, y, gfx.pad(e.title or e.id, sw - 2), cur and c.white or c.text, cur and c.sel or c.side)
    hit(1, y, sw, 1, function(_, _, btn)
      if btn == 1 then S.confirm("Delete chat \"" .. (e.title or e.id) .. "\"?", function() S.deleteChat(e.id) end)
      else S.openChat(e.id) end
    end)
  end
  if #list == 0 then gfx.text(2, top, "No chats yet", c.dim, c.side) end
  gfx.text(2, H - 2, gfx.pad("⚙ Settings      F2", sw - 2), c.dim, c.side)
  hit(1, H - 2, sw, 1, function() S.open("settings") end)
  gfx.text(2, H - 1, gfx.pad("? Help          F1", sw - 2), c.dim, c.side)
  hit(1, H - 1, sw, 1, function() S.open("help") end)
end

local function taskpanel(S, R)
  if R.tw == 0 then return end
  local W, H = gfx.W, gfx.H
  local x0, w = W - R.tw + 1, R.tw
  gfx.fill(x0, 2, w, H - 1, c.side)
  local done = 0
  for _, t in ipairs(S.conv.tasks) do if t.status == "completed" then done = done + 1 end end
  gfx.text(x0 + 1, 3, "Tasks  " .. done .. "/" .. #S.conv.tasks, c.white, c.side)
  local y = 5
  for _, t in ipairs(S.conv.tasks) do
    local icon, col = "☐ ", c.text
    if t.status == "in_progress" then icon, col = "◐ ", c.accent
    elseif t.status == "completed" then icon, col = "☑ ", c.dim end
    for n, l in ipairs(ui.wrap(t.content, w - 5)) do
      if y > H - 1 then return end
      gfx.text(x0 + 1, y, (n == 1 and icon or "  ") .. l, col, c.side)
      y = y + 1
    end
  end
end

local function chat(S, R)
  local x0, y0, w, h = R.cx, R.cy, R.cw, R.ch
  gfx.fill(R.sw + 1, y0, w + 2, h, c.bg)
  local items = {}
  if S.conv then
    for _, n in ipairs(S.conv.notes or {}) do items[#items + 1] = n end
    for _, m in ipairs(S.conv.msgs) do
      for _, it in ipairs(m.view) do items[#items + 1] = it end
    end
  end
  if S.live then for _, it in ipairs(S.live.view) do items[#items + 1] = it end end
  if #items == 0 then
    local my = y0 + math.floor(h / 2) - 4
    local function center(t, col, dy) gfx.text(x0 + math.floor((w - gfx.width(t)) / 2), my + dy, t, col, c.bg) end
    center("✻", c.accent, 0)
    center("How can I help?", c.white, 2)
    center("Ask anything, or have me read the machines on this computer's Adapters.", c.dim, 4)
    center("Type below and press Enter.  /help lists commands.", c.dim, 5)
    return
  end
  local total = 0
  for i, it in ipairs(items) do
    local ls = lines(it, w)
    total = total + #ls + (i > 1 and 1 or 0)
  end
  S.total = total
  local maxScroll = math.max(0, total - h)
  S.scroll = math.max(0, math.min(S.scroll or 0, maxScroll))
  local first = math.max(1, total - h - S.scroll + 1) -- first visible global line
  local gl, y = 0, y0
  local shown = {}
  for i, it in ipairs(items) do
    if i > 1 then
      gl = gl + 1
    end
    local ls = it._lines
    local n = #ls
    if gl + n >= first and gl + 1 <= first + h - 1 then
      shown[it] = true
      for k = 1, n do
        local g = gl + k
        if g >= first and g <= first + h - 1 then
          y = y0 + (g - first)
          drawLine(ls[k], x0, y, w)
          if it.k == "tool" or it.k == "think" then
            hit(x0, y, w, 1, function() it.open = not it.open; S.dirty = true end)
          end
        end
      end
    end
    gl = gl + n
  end
  -- scrollbar
  if total > h then
    local bh = math.max(1, math.floor(h * h / total))
    local by = y0 + math.floor((h - bh) * (1 - S.scroll / maxScroll))
    gfx.fill(x0 + w, y0, 1, h, c.bg, "│")
    gfx.fg(c.dim)
    gfx.fill(x0 + w, y0, 1, h, nil, "│")
    gfx.fg(c.accent)
    gfx.fill(x0 + w, by, 1, bh, nil, "┃")
  end
  if computer.freeMemory() < 300000 then
    for _, it in ipairs(items) do if not shown[it] then it._lines = nil; it._w = nil end end
  end
end

local function inputbox(S, R)
  local W, H = gfx.W, gfx.H
  local x0, w = R.cx, R.cw
  local mode = MODES[S.settings.mode] or MODES.default
  gfx.fill(R.sw + 1, R.iy, w + 2, R.irows + 2, c.bg)
  gfx.fg(c.dim)
  gfx.fill(x0, R.iy, w, 1, c.bg, "─")
  gfx.text(x0 + 2, R.iy, " " .. mode[1] .. " ", mode[2], c.bg)
  hit(x0, R.iy, w, 1, function() S.cycleMode() end)
  local rows, crow, cx = S.ed:layout(w - 4)
  local top = math.max(1, crow - R.irows + 1)
  for n = 1, R.irows do
    local y = R.iy + n
    local r = rows[top + n - 1]
    gfx.text(x0, y, (top + n - 1 == 1) and "›" or " ", c.accent, c.bg)
    if r then gfx.text(x0 + 2, y, r, c.white, c.bg, w - 3) end
  end
  if S.ed:empty() then gfx.text(x0 + 2, R.iy + 1, S.busy and "Claude is working… (Ctrl+C to interrupt)" or "Message Claude", c.dim, c.bg) end
  -- cursor
  if not S.overlay and not S.ask then
    local cy = R.iy + 1 + (crow - top)
    local r = rows[crow] or ""
    local ch = " "
    -- character under the cursor
    local prefix = gfx.clip(r, cx)
    local rest = r:sub(#prefix + 1)
    if rest ~= "" then ch = unicode.sub(rest, 1, 1) end
    gfx.text(x0 + 2 + cx, cy, ch, c.bg, c.white)
  end
  hit(x0, R.iy + 1, w, R.irows, function() end)
  -- status line
  gfx.fill(1, H, W, 1, c.side)
  local left
  if S.busy then
    local t = computer.uptime() - (S.t0 or computer.uptime())
    local spin = SPIN[math.floor(computer.uptime() * 8) % #SPIN + 1]
    left = string.format(" %s %s  %ds  ·  Ctrl+C to interrupt", spin, S.status or "working", math.floor(t))
    gfx.text(1 + (R.sw > 0 and R.sw or 0), H, left, c.accent, c.side)
  else
    left = " Enter send · Shift+Enter newline · Shift+Ins paste · Shift+Tab mode · PgUp/PgDn scroll · F1 help"
    gfx.text(1 + (R.sw > 0 and R.sw or 0), H, left, c.dim, c.side)
  end
  if S.flash and computer.uptime() < S.flash.t then
    local t = S.flash.text .. " "
    gfx.text(W - gfx.width(t), H, t, S.flash.col or c.yellow, c.side)
  end
end

-------------------------------------------------------------------- overlays
local function box(x, y, w, h, title, col)
  gfx.fill(x, y, w, h, c.panel)
  gfx.fg(col or c.accent)
  gfx.fill(x, y, w, 1, nil, "─")
  gfx.fill(x, y + h - 1, w, 1, nil, "─")
  gfx.fill(x, y, 1, h, nil, "│")
  gfx.fill(x + w - 1, y, 1, h, nil, "│")
  gfx.text(x, y, "┌", col or c.accent, c.panel); gfx.text(x + w - 1, y, "┐", col or c.accent, c.panel)
  gfx.text(x, y + h - 1, "└", col or c.accent, c.panel); gfx.text(x + w - 1, y + h - 1, "┘", col or c.accent, c.panel)
  if title then gfx.text(x + 2, y, " " .. title .. " ", col or c.accent, c.panel) end
end
ui.box = box

local function button(x, y, label, col, fn)
  local w = gfx.text(x, y, "[" .. label .. "]", col or c.white, c.sel)
  hit(x, y, w, 1, fn)
  return w + 2
end
ui.button = button

local function preview(name, input)
  local t = {}
  if name == "write_file" then t = { "path: " .. tostring(input.path), "" , tostring(input.content) }
  elseif name == "edit_file" then t = { "path: " .. tostring(input.path), "- " .. tostring(input.old_text), "+ " .. tostring(input.new_text) }
  elseif name == "delete_path" then t = { "path: " .. tostring(input.path) }
  elseif name == "run_lua" then t = { tostring(input.code) }
  elseif name == "call_component" then
    local args = {}
    for _, a in ipairs(type(input.args) == "table" and input.args or {}) do args[#args + 1] = tostring(a) end
    t = { "address: " .. tostring(input.address), "method:  " .. tostring(input.method), "args:    " .. table.concat(args, ", ") }
  end
  return table.concat(t, "\n")
end

local function askbox(S, R)
  local a = S.ask
  local tools = require("tools")
  local x, w = R.cx, R.cw
  local body = ui.wrap(preview(a.name, a.input), w - 6)
  local n = math.min(#body, 14)
  local h = n + 6
  local y = R.iy - h
  box(x, y, w, h, "Permission", c.yellow)
  gfx.text(x + 2, y + 1, "Claude wants to run " .. tools.summary(a.name, a.input), c.white, c.panel, w - 4)
  if a.why then gfx.text(x + 2, y + 2, "(" .. a.why .. ")", c.yellow, c.panel, w - 4) end
  for k = 1, n do gfx.text(x + 3, y + 2 + k, body[k], c.dim, c.panel, w - 6) end
  if #body > n then gfx.text(x + 3, y + 3 + n - 1, "… " .. (#body - n + 1) .. " more lines", c.dim, c.panel) end
  local bx = x + 2
  bx = bx + button(bx, y + h - 2, "Y  Yes", c.green, function() a.answer = "yes" end)
  bx = bx + button(bx, y + h - 2, "A  Yes, always for " .. a.name .. " in this chat", c.green, function() a.answer = "always" end)
  button(bx, y + h - 2, "N  No", c.red, function() a.answer = "no" end)
end

local HELP = {
  "Keys",
  "  Enter              send            Shift+Enter / Ctrl+J   new line",
  "  Shift+Insert       paste (or middle click; the server allows 64 KB, 1024 lines)",
  "  Up / Down          move, or recall earlier messages        Ctrl+W / Ctrl+U / Ctrl+K  delete word / to start / to end",
  "  PgUp / PgDn, wheel scroll the chat     Ctrl+Home / Ctrl+End  top / bottom",
  "  Ctrl+C             interrupt Claude    Shift+Tab   cycle permission mode",
  "  Ctrl+N new chat    Ctrl+Up/Down switch chat    F2 settings    F3 sidebar    F4 task panel",
  "  Click a tool line or thinking line to expand it. Right-click a chat in the sidebar to delete it.",
  "",
  "Commands",
  "  /run <file.lua> (a program full-screen; Ctrl+Alt+C comes back)  /new  /compact  /model <id>  /effort <level>",
  "  /mode <name>  /rename <title>  /cost  /clear-tasks",
  "  /key (enter the API key again)  /flash (write the Claude BIOS to the EEPROM)  /log  /lock /unlock  /reboot",
  "  /workers (find worker computers)  /worker-flash (turn an EEPROM into a worker)",
  "",
  "Permission modes",
  "  Default: reads run, Claude asks before writing files, running Lua or calling components",
  "  Accept edits: file writes run too.  Plan: read-only.  Bypass: nothing asks (careful).",
  "",
  "Drop files on the screen (drag from your PC onto the open screen GUI): they are saved in /home,",
  "or offered as an update if they are Claude OS files.",
}

local function helpbox(S)
  local W, H = gfx.W, gfx.H
  local w, h = math.min(W - 8, 120), #HELP + 4
  local x, y = math.floor((W - w) / 2) + 1, math.floor((H - h) / 2) + 1
  box(x, y, w, h, "Help  (any key closes)")
  for i, l in ipairs(HELP) do
    gfx.text(x + 2, y + 1 + i, l, (l:sub(1, 1) ~= " " and l ~= "") and c.accent or c.text, c.panel, w - 4)
  end
  hit(1, 1, W, H, function() S.overlay = nil; S.dirty = true end)
end

local function confirmbox(S)
  local W, H = gfx.W, gfx.H
  local cf = S.overlayData
  local body = ui.wrap(cf.text, 70)
  local w, h = 76, #body + 5
  local x, y = math.floor((W - w) / 2) + 1, math.floor((H - h) / 2) + 1
  box(x, y, w, h, cf.title or "Confirm", cf.col)
  for i, l in ipairs(body) do gfx.text(x + 3, y + 1 + i, l, c.text, c.panel) end
  local bx = x + 3
  bx = bx + button(bx, y + h - 2, "Y  " .. (cf.yes or "Yes"), c.green, function() S.overlay = nil; cf.fn(); S.dirty = true end)
  button(bx, y + h - 2, "N  " .. (cf.no or "No"), c.red, function() S.overlay = nil; if cf.nofn then cf.nofn() end; S.dirty = true end)
end

-- settings rows are defined by the app (S.settingsRows)
local function settingsbox(S)
  local W, H = gfx.W, gfx.H
  local rows = S.settingsRows()
  local w, h = math.min(W - 8, 110), #rows + 6
  local x, y = math.floor((W - w) / 2) + 1, math.floor((H - h) / 2) + 1
  local st = S.setui
  box(x, y, w, h, "Settings  (Up/Down choose, Enter/Space change, F2 or Ctrl+C close)")
  for i, r in ipairs(rows) do
    local yy = y + 1 + i
    local sel = i == st.sel
    local bg = sel and c.sel or c.panel
    gfx.fill(x + 1, yy, w - 2, 1, bg)
    gfx.text(x + 3, yy, r.label, sel and c.white or c.text, bg, 34)
    local val = r.show()
    if st.edit and sel then
      local rowsE, _, cx = st.edit:layout(w - 42)
      val = rowsE[#rowsE] or ""
      gfx.text(x + 38, yy, val, c.white, bg, w - 42)
      gfx.text(x + 38 + cx, yy, " ", c.bg, c.white)
    else
      gfx.text(x + 38, yy, val, r.col or c.accent, bg, w - 42)
    end
    hit(x + 1, yy, w - 2, 1, function() st.sel = i; S.settingsActivate(r); S.dirty = true end)
  end
  local r = rows[st.sel]
  if r and r.hint then gfx.text(x + 3, y + h - 2, r.hint, c.dim, c.panel, w - 6) end
end

local function dropbox(S)
  local d = S.overlayData
  local W, H = gfx.W, gfx.H
  local w, h = 90, math.min(#d.files, 12) + 6
  local x, y = math.floor((W - w) / 2) + 1, math.floor((H - h) / 2) + 1
  box(x, y, w, h, "Claude OS update")
  gfx.text(x + 3, y + 2, #d.files .. " dropped files are Claude OS files:", c.text, c.panel)
  for i = 1, math.min(#d.files, 12) do gfx.text(x + 5, y + 2 + i, d.files[i].dest .. "  (" .. #d.files[i].data .. " B)", c.dim, c.panel) end
  local bx = x + 3
  bx = bx + button(bx, y + h - 2, "Y  Install and restart", c.green, function() S.installDrop(true) end)
  button(bx, y + h - 2, "N  Save them in /home/drop instead", c.text, function() S.installDrop(false) end)
end

-------------------------------------------------------------------- frame
-- Redraws only the top bar (the periodic refresh), copying just that row to the screen.
function ui.drawTop(S)
  if not hits or not S.R then return ui.draw(S) end
  local keep = #hits
  topbar(S, S.R)
  for i = #hits, keep + 1, -1 do hits[i] = nil end -- the full draw already registered its click area
  gfx.present(true)
end

function ui.draw(S)
  hits = {}
  local R = ui.layout(S)
  S.R = R
  topbar(S, R)
  sidebar(S, R)
  taskpanel(S, R)
  chat(S, R)
  inputbox(S, R)
  if S.ask then askbox(S, R) end
  if S.overlay == "help" then helpbox(S)
  elseif S.overlay == "confirm" then confirmbox(S)
  elseif S.overlay == "settings" then settingsbox(S)
  elseif S.overlay == "drop" then dropbox(S) end
  gfx.present()
end

return ui
