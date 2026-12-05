-- The conversation loop: send, stream, run tools (asking permission), repeat.
--
-- History rules (preserved thinking, model-migration guide): messages are append-only and
-- replayed byte-for-byte, thinking blocks included. When memory forces a trim, whole turns
-- are dropped from the front (the first kept message is a user text turn) and thinking is
-- stripped from every kept message, since kept thinking would no longer match its prefix.
-- /compact replaces the history with one summary message. A 400 is retried once with all
-- thinking stripped (the API's documented recovery for a binding mismatch).
local json = require("json")
local api = require("api")
local tools = require("tools")
local store = require("store")
local agent = {}
local A, O = json.array, json.object

function agent.systemPrompt(S)
  local kinds, counts = {}, {}
  for _, t in component.list() do
    if not counts[t] then kinds[#kinds + 1] = t end
    counts[t] = (counts[t] or 0) + 1
  end
  table.sort(kinds)
  for i, t in ipairs(kinds) do kinds[i] = counts[t] > 1 and (t .. " x" .. counts[t]) or t end
  local p = {
    "You are Claude, running inside Claude OS, a small operating system on an OpenComputers computer in Minecraft 1.7.10 with the GT New Horizons 2.9 modpack. The user reads your replies on a 160x50 character in-game screen: keep them easy to read there. Markdown is rendered (headings, bold, italics, lists, tables, code blocks); images and HTML are not.",
    "",
    "There is no shell. The user runs a Lua program full-screen with the command /run <path> (Ctrl+Alt+C returns to Claude OS; so does the program ending). Such a program gets component, computer (computer.pullSignal for keys, touch and timing), unicode, os.sleep(seconds), and require(\"component\" | \"computer\" | \"event\") with event.pull([timeout], [name]); there is no term, io or print, so it draws with the GPU. For larger programs: require(\"name\") also loads name.lua from the program's folder, its lib/, /home/lib or lib/ on any drive (dots become folders), loadfile/dofile take paths relative to the program, and fs (read, write, list, exists, size, makeDirectory, remove) reaches every drive. require(\"pool\") gives storage pools built into Claude OS: pool.disks() (drives labeled raid or added with /pool add) and pool.tapes() (formatted tapes), each with p:write(name, data), p:read(name, offset, length), p:writer(name) for streaming, p:reader(name) for cached random reads, p:list(), p:size(), p:remove(), p:usage(); files can be bigger than one drive or tape. The user manages members with /pool, /pool add <id> and /pool remove <id> (which moves the data off first). When you write one, tell the user to start it with /run <path>.",
    "",
    "You have tools for this computer: files (/home is your working folder), running Lua, and listing and calling components. Adapters expose the blocks next to them as components; GregTech machines appear as gt_machine with methods such as getSensorInformation, getEUStored, getEUMaxStored, isMachineActive, getWorkProgress and getWorkMaxProgress. Check component_info before calling an unfamiliar component. Reading runs at once; writing files, Lua and most component calls ask the user first, and they may say no. For work with several steps, keep the task list current with update_tasks.",
    "",
    string.format("Computer at the start of this chat: %d KB RAM, components: %s. Date: %s.",
      math.floor(computer.totalMemory() / 1024), table.concat(kinds, ", "), os.date("%Y-%m-%d %H:%M") or "?"),
  }
  local extra = S.settings.system_prompt
  if extra and extra ~= "" then p[#p + 1] = ""; p[#p + 1] = extra end
  return table.concat(p, "\n")
end

local function note(S, conv, text, lvl)
  local view = { { k = "note", text = text, lvl = lvl or "info" } }
  if S.live then
    S.live.view[#S.live.view + 1] = view[1]
  else
    -- notes live in the view of the last message
    local last = conv.msgs[#conv.msgs]
    if last then last.view[#last.view + 1] = view[1] else conv.notes = view end
  end
  S.dirty = true
end
agent.note = note

-------------------------------------------------------------------- history
local function stripThinking(m)
  if m.role ~= "assistant" or not (m.json:find('"thinking"', 1, true) or m.json:find('"redacted_thinking"', 1, true)) then
    return 0
  end
  local ok, msg = pcall(json.decode, m.json)
  if not ok then return 0 end
  local kept = A({})
  for _, b in ipairs(msg.content or {}) do
    if b.type ~= "thinking" and b.type ~= "redacted_thinking" then kept[#kept + 1] = b end
  end
  if #kept == 0 then kept[1] = O({ type = "text", text = "(no visible reply)" }) end
  msg.content = kept
  local before = #m.json
  m.json = json.encode(msg)
  return before - #m.json
end

function agent.stripAll(conv)
  local saved = 0
  for _, m in ipairs(conv.msgs) do saved = saved + stripThinking(m); kernel.yield() end
  conv.bytes = conv.bytes - saved
  return saved
end

local function isUserText(m)
  return m.role == "user" and not m.json:find('"tool_result"', 1, true)
end

-- Keeps the history under the budget (called before a new user turn).
-- History budget in bytes: the setting, or (0 = auto) a quarter of the RAM. A request needs
-- the history twice at its peak (the messages plus the request text built from them), plus
-- what the screen shows, so a quarter leaves room. 2 MB -> 512 KB, 4 MB -> 1 MB. Capped at
-- 3 MB: the models' context window is about 1 million tokens (~3.5-4 MB of text), so more
-- would only fail (a 64 MB machine with Computronics' Magical Memory reaches the cap).
agent.MAX_HISTORY_KB = 3072
function agent.budget(S)
  local kb = tonumber(S.settings.history_kb) or 0
  if kb <= 0 then kb = math.max(64, math.floor(computer.totalMemory() * 0.25 / 1024)) end
  return math.min(kb, agent.MAX_HISTORY_KB) * 1024
end

function agent.trim(S, conv)
  local budget = agent.budget(S)
  if conv.bytes <= budget then return end
  local n, keep, size = #conv.msgs, nil, 0
  local sizes = {}
  for i = n, 1, -1 do
    size = size + #conv.msgs[i].json
    sizes[i] = size
  end
  for i = 2, n do
    if sizes[i] <= budget * 0.7 and isUserText(conv.msgs[i]) then keep = i; break end
  end
  if not keep then
    for i = n, 2, -1 do if isUserText(conv.msgs[i]) then keep = i; break end end
  end
  if not keep then return end
  local removed = keep - 1
  store.archive(conv, conv.msgs, 1, removed)
  local msgs = {}
  for i = keep, n do msgs[#msgs + 1] = conv.msgs[i] end
  conv.msgs = msgs
  conv.bytes = 0
  for _, m in ipairs(msgs) do conv.bytes = conv.bytes + #m.json end
  agent.stripAll(conv)
  conv.trimmed = (conv.trimmed or 0) + removed
  kernel.log("I", "trim removed=" .. removed .. " bytes=" .. conv.bytes)
  table.insert(msgs[1].view, 1, { k = "note", lvl = "warn",
    text = removed .. " earlier messages were dropped from Claude's context to fit in memory (/compact keeps a summary instead)." })
end

local function jsons(conv)
  local t = {}
  for i, m in ipairs(conv.msgs) do t[i] = m.json end
  return t
end

-------------------------------------------------------------------- streaming view
local function onEvent(S, live, map, kind, idx, b)
  if kind == "start" then
    local it
    local t = b.type
    if t == "text" then it = { k = "text", _b = b }
    elseif t == "thinking" then it = { k = "think", _b = b, text = "" }
    elseif t == "redacted_thinking" then it = { k = "think", text = "" }
    elseif t == "tool_use" then it = { k = "tool", name = b.name, id = b.id, status = "input", _b = b, summary = b.name }
    elseif t == "fallback" then
      local from, to = type(b.from) == "table" and b.from.model or "?", type(b.to) == "table" and b.to.model or "?"
      it = { k = "note", lvl = "warn", text = tostring(from) .. " declined this request; " .. tostring(to) .. " continued." }
    end
    if it then map[idx] = it; live.view[#live.view + 1] = it end
  elseif kind == "delta" then
    local it = map[idx]
    if it then it.v = (it.v or 0) + 1 end
  elseif kind == "stop" then
    local it = map[idx]
    if it and it._b then
      if it.k == "text" or it.k == "think" then
        it.text = api.partial(it._b); it._b = nil
      elseif it.k == "tool" then
        local ok, input = pcall(json.decode, api.partial(it._b))
        it.summary = tools.summary(it.name, ok and input or {})
        it.status = "queued"
        it._b = nil
      end
      it.v = (it.v or 0) + 1
    end
  elseif kind == "message" then
    S.model_used = b.model
  end
  S.dirty = true
end

-------------------------------------------------------------------- tools
local function ask(S, name, input, why)
  S.ask = { name = name, input = input, why = why }
  S.dirty = true
  pcall(computer.beep, 880, 0.08)
  while not S.ask.answer do
    if S.cancel then S.ask.answer = "no" end
    S.wait(0.1)
  end
  local a = S.ask.answer
  S.ask = nil
  S.dirty = true
  return a
end

local function runTool(S, conv, block, raw, item)
  item = item or { k = "tool", name = block.name }
  local name, input = block.name, block.input
  if raw and raw._bad then
    item.status = "error"; item.result = "invalid JSON input"
    local bad = raw._bad
    if #bad > 2000 then bad = bad:sub(1, 2000) end
    return json.encode(O({ INVALID_JSON = bad })), true
  end
  local verr = tools.validate(name, input)
  if verr then item.status = "error"; item.result = "invalid input: " .. verr; return "invalid input: " .. verr, true end
  item.summary = tools.summary(name, input)
  local perm, why = tools.permission(name, input, S.settings.mode, conv, S.settings)
  if perm == "deny" then
    item.status = "denied"; item.result = why
    return "Not allowed: " .. tostring(why), true
  end
  if perm == "ask" then
    item.status = "ask"
    S.dirty = true
    local a = ask(S, name, input, why)
    if a == "no" then
      item.status = "denied"; item.result = "denied by the user"
      return "The user declined this tool call.", true
    end
    if a == "always" then conv.allow[name] = true end
  end
  item.status = "running"
  S.dirty = true
  local t0 = computer.uptime()
  local text, isErr = tools.run(name, input, { conv = conv, settings = S.settings, wait = S.wait,
    cancelled = function() return S.cancel end })
  item.status = isErr and "error" or "ok"
  item.result = #text > 1200 and (text:sub(1, 1200) .. "…") or text
  item.v = (item.v or 0) + 1
  kernel.log(isErr and "W" or "I", string.format("tool %s %s %dB %.1fs%s", name, isErr and "err" or "ok", #text,
    computer.uptime() - t0, isErr and (" " .. text:sub(1, 120)) or ""))
  S.dirty = true
  return text, isErr
end

-------------------------------------------------------------------- the loop
local RETRY = { [408] = true, [429] = true, [500] = true, [502] = true, [503] = true, [504] = true, [529] = true }

local function account(S, conv, r, model)
  local u = r.usage or {}
  for _, k in ipairs({ "input", "output", "cache_write", "cache_read" }) do
    conv.usage[k] = (conv.usage[k] or 0) + (u[k] or 0)
  end
  local c = api.cost(model, u)
  conv.cost = (conv.cost or 0) + c
  S.sessionCost = (S.sessionCost or 0) + c
  if (tonumber(S.settings.credit_usd) or 0) > 0 then
    S.settings.credit_spent = (tonumber(S.settings.credit_spent) or 0) + c
    store.saveSettings(S.settings)
  end
  S.ctx = (u.input or 0) + (u.cache_read or 0) + (u.cache_write or 0) + (u.output or 0)
  S.lastUsage = u
  kernel.log("I", string.format("req m=%s stop=%s in=%.0f cw=%.0f cr=%.0f out=%.0f usd=%.4f t=%.1f mem=%.0f",
    (tostring(r.model or model):gsub("claude%-", "")), tostring(r.stop_reason), u.input or 0, u.cache_write or 0,
    u.cache_read or 0, u.output or 0, c, r.seconds or 0, computer.freeMemory()))
end

local function explain(r)
  local s = r.status
  if s == 401 then return "The API key was rejected (401). Use /key to enter it again." end
  if s == 403 then return "The key is not allowed to do this (403)." end
  if s == 404 then return "Model or endpoint not found (404). Check the model in settings (F2)." end
  if s == 413 then return "The request is too large (413). Try /compact." end
  if s == 400 then return "The API rejected the request (400). The card cannot read error bodies; see the log (request id " .. tostring(r.request_id) .. ")." end
  if s == 429 then return "Rate limited (429)." end
  if s and s >= 500 then return "Anthropic's servers had a problem (" .. s .. ")." end
  return tostring(r.err)
end

function agent.loop(S, conv)
  S.busy, S.cancel, S.t0 = true, false, computer.uptime()
  local stripped, steps, attempts = false, 0, 0
  while steps < 60 do
    local st = S.settings
    if st.auto_compact ~= false and conv.bytes > agent.budget(S) and #conv.msgs > 2 then
      agent.compactNow(S, conv, true) -- the history outgrew the budget during this turn
    end
    local model = st.model
    local body, beta = api.body({ model = model, max_tokens = st.max_tokens, effort = st.effort,
      show_thinking = st.show_thinking, fallbacks = st.fallbacks,
      system = json.encode(A({ O({ type = "text", text = conv.system }) })),
      tools = tools.json(), messages = jsons(conv) })
    local live, map = { view = {} }, {}
    S.live, S.status = live, "waiting"
    S.dirty = true
    kernel.log("D", "send model=" .. model .. " bytes=" .. #body .. " msgs=" .. #conv.msgs)
    local r = api.stream(S.key, body, beta, {
      wait = function() S.wait(0) end,
      cancelled = function() return S.cancel end,
      event = function(kind, idx, b) S.status = "streaming"; onEvent(S, live, map, kind, idx, b) end,
    })
    body = nil
    if not r.ok then
      S.live = nil
      if r.kind == "cancel" then
        local kept = A({})
        for _, b in ipairs(r.partial or {}) do
          if b.type == "text" then
            local t = api.partial(b)
            if t ~= "" then kept[#kept + 1] = O({ type = "text", text = t }) end
          end
        end
        local view = {}
        for _, it in ipairs(live.view) do if it.k == "text" then it.text = it.text or api.partial(it._b or {}) ; it._b = nil; view[#view + 1] = it end end
        if #kept > 0 then store.addMsg(conv, "assistant", O({ role = "assistant", content = kept }), view) end
        note(S, conv, "Interrupted.", "warn")
        break
      end
      kernel.log("W", string.format("fail kind=%s status=%s attempt=%d err=%s rid=%s", tostring(r.kind), tostring(r.status),
        attempts, tostring(r.err), tostring(r.request_id)))
      if r.status == 400 and not stripped then
        stripped = true
        local saved = agent.stripAll(conv)
        if saved > 0 then note(S, conv, "Request rejected; retrying without earlier thinking blocks.", "warn") end
        if saved > 0 then goto continue end
      end
      local overloaded = r.error_type == "overloaded_error" or r.error_type == "api_error"
      if (RETRY[r.status or 0] or r.kind == "net" or r.kind == "stall" or (r.kind == "stream" and overloaded)) and attempts < 4 then
        attempts = attempts + 1
        local delay = r.retry_after or (2 ^ attempts)
        local t1 = computer.uptime()
        while computer.uptime() - t1 < delay and not S.cancel do
          S.status = string.format("%s retrying in %d s", explain(r), math.ceil(delay - (computer.uptime() - t1)))
          S.dirty = true
          S.wait(0.5)
        end
        if S.cancel then note(S, conv, "Interrupted.", "warn"); break end
        goto continue
      end
      note(S, conv, explain(r), "error")
      if r.status == 401 then S.needKey = true end
      break
    end
    attempts = 0
    S.live = nil
    account(S, conv, r, model)
    do
      local stop = r.stop_reason
      if stop == "refusal" then
        local cat = type(r.stop_details) == "table" and r.stop_details.category
        note(S, conv, "Claude declined to answer this" .. (cat and cat ~= json.null and (" (" .. tostring(cat) .. ")") or "") .. ". You can rephrase and try again.", "warn")
        break
      end
      local content = api.echoable(r.content)
      if stop == "max_tokens" then
        local kept = {}
        for _, b in ipairs(content) do if b.type ~= "tool_use" then kept[#kept + 1] = b end end
        content = kept
        note(S, conv, "The reply hit the max tokens limit (" .. st.max_tokens .. "); raise it in settings (F2) if needed.", "warn")
      elseif stop == "model_context_window_exceeded" then
        note(S, conv, "The conversation filled the model's context window. Use /compact.", "warn")
      end
      if #content == 0 then
        note(S, conv, "Empty reply.", "warn")
        break
      end
      for i, it in ipairs(live.view) do if it.k == "tool" and it.status == "input" then it.status = "queued" end end
      store.addMsg(conv, "assistant", O({ role = "assistant", content = A(content) }), live.view)
      S.dirty = true
      if stop ~= "tool_use" then break end
      -- run the tools; all results go back in one user message
      local byId = {}
      for _, it in ipairs(live.view) do if it.k == "tool" and it.id then byId[it.id] = it end end
      local rawById = {}
      for _, b in ipairs(r.blocks) do if b.type == "tool_use" then rawById[b.id] = b end end
      local results = A({})
      for _, b in ipairs(content) do
        if b.type == "tool_use" then
          local text, isErr
          if S.cancel then text, isErr = "Cancelled by the user.", true
          else text, isErr = runTool(S, conv, b, rawById[b.id], byId[b.id]) end
          local res = O({ type = "tool_result", tool_use_id = b.id, content = text })
          if isErr then res.is_error = true end
          results[#results + 1] = res
        end
      end
      store.addMsg(conv, "user", O({ role = "user", content = results }), {})
      store.save(conv)
      if S.cancel then note(S, conv, "Interrupted.", "warn"); break end
    end
    steps = steps + 1
    ::continue::
  end
  if steps >= 60 then note(S, conv, "Stopped after 60 steps in one turn.", "warn") end
  S.busy, S.live, S.status = false, nil, nil
  store.save(conv)
  S.list = store.list()
  S.dirty = true
end

-- Starts a turn with the user's text.
function agent.send(S, text)
  local conv = S.conv
  if #conv.msgs == 0 and conv.title == "New chat" then
    local first = text:sub(1, (text:find("\n", 1, true) or #text + 1) - 1)
    conv.title = #first > 48 and (first:sub(1, 47) .. "…") or first
  end
  S.scroll = 0
  S.busy, S.cancel, S.t0 = true, false, computer.uptime()
  S.spawn(function()
    -- auto-compact before the history gets too big; plain trimming if it fails or is off
    if S.settings.auto_compact ~= false and conv.bytes > agent.budget(S) * 0.8 and #conv.msgs > 2 then
      agent.compactNow(S, conv, false)
    end
    agent.trim(S, conv)
    store.addMsg(conv, "user", O({ role = "user", content = A({ O({ type = "text", text = text }) }) }),
      { { k = "user", text = text } })
    if S.pendingSystem then
      store.addMsg(conv, "system", O({ role = "system", content = S.pendingSystem }), {})
      S.pendingSystem = nil
    end
    S.dirty = true
    agent.loop(S, conv)
  end)
end

local SUMMARY_PROMPT = "Write a summary of our conversation so far for your own future reference, because the history is about to be replaced by it. Keep: the goals, decisions, facts learned about this computer and its machines (component and worker addresses, methods that worked), files written and what they do, the current task list, and anything still open or in progress. Be complete but compact. Reply with the summary only, no tool calls."

-- Replaces the history with a summary written by Claude (inside a task). The old turns go to
-- the chat's archive file first. continuing: the turn is still running, so the summary ends
-- with a request to carry on. Returns true on success.
function agent.compactNow(S, conv, continuing)
  if #conv.msgs == 0 then return false end
  local before = S.status
  S.status = "compacting the conversation"
  S.dirty = true
  local msgs = jsons(conv)
  msgs[#msgs + 1] = json.encode(O({ role = "user", content = A({ O({ type = "text", text = SUMMARY_PROMPT }) }) }))
  local st = S.settings
  local body, beta = api.body({ model = st.model, max_tokens = 8000, effort = "low", fallbacks = st.fallbacks,
    system = json.encode(A({ O({ type = "text", text = conv.system }) })), tools = tools.json(), messages = msgs })
  msgs = nil
  local r = api.stream(S.key, body, beta, { wait = function() S.wait(0) end,
    cancelled = function() return S.cancel end, event = function() S.dirty = true end })
  body = nil
  S.status = before
  if not r.ok then
    note(S, conv, "Compacting failed: " .. explain(r), "error")
    return false
  end
  account(S, conv, r, st.model)
  local parts = {}
  for _, b in ipairs(r.content or {}) do if b.type == "text" then parts[#parts + 1] = b.text end end
  local summary = table.concat(parts, "\n")
  if summary == "" then note(S, conv, "Compacting failed: empty summary.", "error"); return false end
  local n, oldBytes = #conv.msgs, conv.bytes
  store.archive(conv, conv.msgs, 1, n)
  conv.msgs, conv.bytes = {}, 0
  local text = "Summary of our earlier conversation (the full history was replaced by this):\n\n" .. summary
  if continuing then text = text .. "\n\nYou were in the middle of the task above: continue it." end
  store.addMsg(conv, "user", O({ role = "user", content = A({ O({ type = "text", text = text }) }) }),
    { { k = "note", lvl = "info", text = "Compacted " .. n .. " messages (" .. math.floor(oldBytes / 1024) ..
      " KB) into this summary; the full messages are in the chat's archive file." }, { k = "text", text = summary } })
  conv.compactions = (conv.compactions or 0) + 1
  kernel.log("I", "compact msgs=" .. n .. " kb=" .. math.floor(oldBytes / 1024) .. " -> " .. math.floor(conv.bytes / 1024))
  store.save(conv)
  return true
end

-- /compact
function agent.compact(S)
  local conv = S.conv
  if #conv.msgs == 0 then return end
  S.busy, S.cancel, S.t0 = true, false, computer.uptime()
  S.spawn(function()
    agent.compactNow(S, conv, false)
    S.busy, S.status = false, nil
    store.save(conv)
    S.dirty = true
  end)
end

return agent
