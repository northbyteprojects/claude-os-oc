-- End-to-end test: boots Claude OS in the simulator twice and drives it like a player.
--   bash test/run.sh both test/test_sim.lua
assert(load(host.read("test/strict.lua"), "=strict"))()
assert(load(host.read("test/ocsim.lua"), "=ocsim"))()
local json = T.load("json")

local ROOT = "test/.sim"
local function rmrf(p)
  if host.isdir(p) then for _, n in ipairs(host.list(p)) do rmrf(p .. "/" .. n:gsub("/$", "")) end end
  host.remove(p)
end
rmrf(ROOT)
-- install like claude-install.lua does
local MODS = { "app", "agent", "api", "edit", "gfx", "http", "json", "md", "setup", "store", "tools", "ui", "bios" }
host.write(ROOT .. "/hdd/init.lua", host.read("os/init.lua"))
for _, m in ipairs(MODS) do host.write(ROOT .. "/hdd/claude/" .. m .. ".lua", host.read("os/" .. m .. ".lua")) end
local BIOS = host.read("os/bios.lua")
T.ok(#BIOS <= 4096, "bios.lua fits the EEPROM (" .. #BIOS .. " bytes)")

-- the real stock Lua BIOS from the OpenComputers jar (test/run.sh extracts it)
local STOCK = assert(host.read("test/.build/stock_bios.lua"), "run via test/run.sh")

-------------------------------------------------------------------- SSE helpers
local function ev(t) return "event: " .. t.type .. "\ndata: " .. json.encode(t) .. "\n\n" end
local function chunked(s, size)
  local out = {}
  for i = 1, #s, size do out[#out + 1] = s:sub(i, i + size - 1); out[#out + 1] = "" end
  return out
end
local O, A = json.object, json.array

local machineAddr
local function streamToolUse()
  local s = {}
  s[#s + 1] = ev({ type = "message_start", message = O({ id = "msg_test1", model = "claude-opus-5-5", usage = O({ input_tokens = 1200, cache_creation_input_tokens = 3000, cache_read_input_tokens = 0, output_tokens = 1 }) }) })
  s[#s + 1] = ev({ type = "content_block_start", index = 0, content_block = O({ type = "thinking", thinking = "", signature = "" }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 0, delta = O({ type = "signature_delta", signature = "sigABC123" }) })
  s[#s + 1] = ev({ type = "content_block_stop", index = 0 })
  s[#s + 1] = ": keepalive comment\n\n"
  s[#s + 1] = ev({ type = "ping" })
  s[#s + 1] = ev({ type = "content_block_start", index = 1, content_block = O({ type = "text", text = "" }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 1, delta = O({ type = "text_delta", text = "I'll check the **machine** — " }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 1, delta = O({ type = "text_delta", text = "and save a note. 日本語 ok." }) })
  s[#s + 1] = ev({ type = "content_block_stop", index = 1 })
  s[#s + 1] = ev({ type = "content_block_start", index = 2, content_block = O({ type = "tool_use", id = "toolu_A1", name = "call_component", input = O({}) }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 2, delta = O({ type = "input_json_delta", partial_json = '{"address": "' .. machineAddr:sub(1, 8) }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 2, delta = O({ type = "input_json_delta", partial_json = '", "method": "getSensorInformation"}' }) })
  s[#s + 1] = ev({ type = "content_block_stop", index = 2 })
  s[#s + 1] = ev({ type = "content_block_start", index = 3, content_block = O({ type = "tool_use", id = "toolu_B2", name = "write_file", input = O({}) }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 3, delta = O({ type = "input_json_delta", partial_json = '{"path": "/home/note.txt", "content": "hello\\nworld"}' }) })
  s[#s + 1] = ev({ type = "content_block_stop", index = 3 })
  s[#s + 1] = ev({ type = "content_block_start", index = 4, content_block = O({ type = "tool_use", id = "toolu_C3", name = "update_tasks", input = O({}) }) })
  s[#s + 1] = ev({ type = "content_block_delta", index = 4, delta = O({ type = "input_json_delta", partial_json = '{"tasks": [{"content": "Read the machine", "status": "completed"}, {"content": "Write a note", "status": "in_progress"}]}' }) })
  s[#s + 1] = ev({ type = "content_block_stop", index = 4 })
  s[#s + 1] = ev({ type = "message_delta", delta = O({ stop_reason = "tool_use" }), usage = O({ output_tokens = 180 }) })
  s[#s + 1] = ev({ type = "message_stop" })
  return chunked(table.concat(s), 37)
end
local function streamText(text, id)
  local s = {
    ev({ type = "message_start", message = O({ id = id or "msg_test2", model = "claude-opus-5-5", usage = O({ input_tokens = 50, cache_creation_input_tokens = 400, cache_read_input_tokens = 4200, output_tokens = 1 }) }) }),
    ev({ type = "content_block_start", index = 0, content_block = O({ type = "text", text = "" }) }),
    ev({ type = "content_block_delta", index = 0, delta = O({ type = "text_delta", text = text }) }),
    ev({ type = "content_block_stop", index = 0 }),
    ev({ type = "message_delta", delta = O({ stop_reason = "end_turn" }), usage = O({ output_tokens = 20 }) }),
    ev({ type = "message_stop" }),
  }
  return chunked(table.concat(s), 300)
end

-------------------------------------------------------------------- responder
local posts = {}
local gistPosts = {}
local script = {}
sim.http = function(url, body, headers, method)
  if url:find("/v1/models", 1, true) then
    return { code = headers["x-api-key"] == "sk-ant-test-0123456789" and 200 or 401, chunks = { '{"data":[]}' } }
  end
  if url:find("api.github.com/gists/", 1, true) then
    gistPosts[#gistPosts + 1] = { url = url, body = body, headers = headers }
    return { code = 201, chunks = { "{}" } }
  end
  if url:find("/v1/messages", 1, true) then
    posts[#posts + 1] = { body = body, headers = headers }
    local f = table.remove(script, 1)
    if not f then return { code = 500, chunks = {} } end
    return f()
  end
  return { code = 404, chunks = {} }
end

-------------------------------------------------------------------- boot 1
sim.setup({ root = ROOT, eeprom = STOCK, chatbox = true, machines = {
  { type = "gt_machine", methods = {
    getSensorInformation = function() return { "Progress: 10 / 20 s", "Stored Energy: 1000 EU" } end,
    isMachineActive = function() return true end } } } })
for a, t in component.list("gt_machine") do machineAddr = a end
script = { function() return { code = 200, chunks = streamToolUse() } end, function() return { code = 200, chunks = streamText("Done. **EU**: 1000 stored.") } end }

local st = {}
sim.driver = function(s)
  if sim.sees("Claude OS stopped") then return end
  if sim.sees("Welcome to Claude OS") and not st.welcome then st.welcome = true; sim.type("\r"); return end
  if sim.sees("Paste your Anthropic API key") and not st.key then
    st.key = true; sim.paste("sk-ant-test-0123456789\n"); sim.type("\r"); return
  end
  if sim.sees("Encrypt the key?") and not st.pass then st.pass = true; sim.type("pw\r"); return end
  if sim.sees("Write the Claude BIOS to the EEPROM?") and not st.flash then st.flash = true; sim.type("y"); return end
  if sim.sees("BIOS written") and not st.flashed then st.flashed = true; sim.type(" "); return end
  if sim.sees("How can I help?") and not st.sent then
    st.sent = true
    sim.type("Please read the machine")
    sim.key(28, 13, { 42 }) -- Shift+Enter: newline
    sim.type("and save a note\r")
    return
  end
  if sim.sees("Permission") and not st.allowed then st.allowed = true; sim.type("y"); return end
  if sim.sees("1000 stored") and not st.dropped then
    st.dropped = true
    sim.push("drop_file", sim.screenAddr, "notes\\hello.txt", "hi there")
    return
  end
  if sim.sees("Saved 1 dropped") and not st.cost then st.cost = true; sim.type("/cost\r"); return end
  if sim.sees("This chat: input") and not st.reboot then st.reboot = true; sim.type("/reboot\r"); return end
end

local r = sim.boot()
local screen1 = sim.screenText()
local g = kernel.loaded.gfx
print(string.format("bitblt: %d calls, %d cells copied (a full-frame copy each time would be %d)", sim.frames or 0, g.cells, (sim.frames or 0) * 8000))
T.ok(g.cells < (sim.frames or 0) * 8000 * 0.6, "only changed rows are copied")
T.eq(r, "reboot", "first boot ends with /reboot")
if r ~= "reboot" then print(screen1) end
T.eq(sim.eepromCode, BIOS, "setup flashed our BIOS")
T.eq(sim.eepromLabel, "Claude BIOS", "EEPROM label")
T.ok(host.exists(ROOT .. "/hdd/claude/data/key.aes") and not host.exists(ROOT .. "/hdd/claude/data/key.txt"), "key stored encrypted")
T.eq(#posts, 2, "two message requests")
local b1 = posts[1] and json.decode(posts[1].body)
local b2 = posts[2] and json.decode(posts[2].body)
if b1 and b2 then
  T.eq(posts[1].headers["anthropic-version"], "2026-10-21", "version header")
  T.eq(posts[1].headers["x-api-key"], "sk-ant-test-0123456789", "key header")
  T.eq(posts[1].headers["anthropic-beta"], "server-side-fallback-2026-07-01", "fallback beta")
  T.eq(b1.model, "claude-opus-5-5", "model")
  T.eq(b1.stream, true, "stream")
  T.eq(b1.thinking.type, "adaptive", "adaptive thinking")
  T.eq(b1.output_config.effort, "high", "effort")
  T.eq(b1.cache_control.type, "ephemeral", "cache_control")
  T.eq(b1.fallbacks, "default", "fallbacks")
  T.eq(#b1.tools, 11, "11 tools")
  T.eq(b1.tools[1].eager_input_streaming, true, "eager input streaming")
  T.eq(b1.messages[1].content[1].text, "Please read the machine\nand save a note", "user text with newline")
  T.ok(not sim.requests[2].nonascii and not sim.requests[3].nonascii, "bodies are ASCII")
  T.eq(#b2.messages, 3, "second request: user, assistant, tool results")
  local asst = b2.messages[2]
  T.eq(asst.content[1].type, "thinking", "thinking echoed first")
  T.eq(asst.content[1].signature, "sigABC123", "signature echoed")
  T.eq(asst.content[2].text, "I'll check the **machine** — and save a note. 日本語 ok.", "text echoed")
  T.eq(asst.content[3].input.method, "getSensorInformation", "tool input parsed")
  local res = b2.messages[3].content
  T.eq(#res, 3, "three tool results in one message")
  T.eq(res[1].tool_use_id, "toolu_A1", "result 1 id")
  T.ok(res[1].content:find("1000 EU", 1, true) ~= nil, "machine read without asking (get* auto-allow)")
  T.eq(res[2].tool_use_id, "toolu_B2", "result 2 id")
  T.ok(res[2].content:find("wrote", 1, true) ~= nil, "write_file ran after Allow: " .. tostring(res[2].content))
  T.ok(not res[2].is_error, "write ok")
  T.eq(res[3].content, "task list updated: 1/2 completed", "tasks updated")
  -- prefix stability: request 2 starts with request 1's messages byte for byte
  local function msgs(b) local i = b:find('"messages":[', 1, true); return b:sub(i + 12, -3) end
  local m1, m2 = msgs(posts[1].body), msgs(posts[2].body)
  T.ok(m1 and m2 and m2:sub(1, #m1) == m1, "messages prefix is byte-identical across requests")
  local p1 = posts[1].body:sub(1, posts[1].body:find('"messages"', 1, true))
  local p2 = posts[2].body:sub(1, posts[2].body:find('"messages"', 1, true))
  T.eq(p1, p2, "system/tools prefix identical")
end
T.eq(host.read(ROOT .. "/hdd/home/note.txt"), "hello\nworld", "note written")
T.eq(host.read(ROOT .. "/hdd/home/notes/hello.txt"), "hi there", "dropped file saved with its folder")
T.ok(screen1:find("1000 stored", 1, true) ~= nil, "reply on screen")
T.eq(#sim.screen.ch[1] .. "x" .. #sim.screen.ch, "135x50", "resolution fitted to an 8x6 screen")
T.ok(screen1:find("Tasks  1/2", 1, true) ~= nil, "task panel shown")
local logtxt = host.read(ROOT .. "/hdd/claude/data/log.txt") or ""
T.ok(logtxt:find("|I|req m=opus-5-5 stop=tool_use", 1, true) ~= nil, "request logged")
T.ok(not logtxt:find("sk-ant-test", 1, true), "key never logged")
local chats = host.list(ROOT .. "/hdd/claude/data/chats")
local chatFile
for _, n in ipairs(chats) do if n:match("%.chat$") then chatFile = n end end
T.ok(chatFile ~= nil, "chat saved")
T.ok(#(sim.chat or {}) == 0 or not table.concat(sim.chat):find("sk-ant", 1, true), "chat box lines scrubbed")

-------------------------------------------------------------------- log scrubbing
-- kernel.public() makes the copy of a log line that may leave the server (uploads, chat box)
local raw = "1.2|E|fail rid=req_011CabcdEFGH key sk-ant-api03-XYZsecret path /home/alice/notes.txt " ..
  "id toolu_01ABCDEFG msg_01QWERTYU \"user said hi\" addr 0f3a9c21-1111-2222-3333-444455556666 " ..
  "player SomePlayer field 'content' at /claude/app.lua:12 \226\128\148 end"
local pub = kernel.public(raw)
for _, bad in ipairs({ "sk-ant", "XYZsecret", "req_011", "toolu_01", "msg_01", "alice", "notes", "user said",
  "0f3a9c21", "SomePlayer", "\226" }) do
  T.ok(not pub:find(bad, 1, true), "scrubbed: " .. bad .. " in " .. pub)
end
T.ok(pub:find("'content'", 1, true) and pub:find("/claude/app.lua", 1, true), "code identifiers and OS paths kept: " .. pub)
T.ok(not kernel.redact("x sk-ant-api03-abc y"):find("api03", 1, true), "redact removes the whole key")
local crash = kernel.public("9.1|X|crash mem=1814235/2097152 app:80: boom 'collectgarbage'" .. string.rep("\\nmachine:823: in upvalue 'errorCapture' /home/alice/x.lua", 12))
T.ok(crash:find("mem=1814235/2097152", 1, true) ~= nil, "numbers with / are not paths: " .. crash:sub(1, 80))
T.ok(#crash > 300 and #crash <= 2100, "crash lines keep more of the traceback (" .. #crash .. " chars)")
T.ok(not crash:find("alice", 1, true), "paths in tracebacks scrubbed")

-------------------------------------------------------------------- tool hardening
-- The tools must never reach the internet card, write the EEPROM, touch the boot drive raw,
-- or read the key/settings, whatever the permission mode.
do
  local tools = kernel.loaded.tools
  local conv = { tasks = {}, allow = {} }
  local settings = { tool_result_kb = 8, auto_read_calls = true }
  local function perm(input) return (tools.permission("call_component", input, "bypass", conv, settings)) end
  T.eq(perm({ address = sim.netAddr, method = "request", args = { "https://example.com" } }), "deny", "internet card denied in bypass")
  T.eq(perm({ address = sim.eepromAddr, method = "set", args = { "x" } }), "deny", "EEPROM write denied in bypass")
  T.eq(perm({ address = sim.eepromAddr:sub(1, 8), method = "setData", args = { "x" } }), "deny", "EEPROM write by address prefix denied")
  T.eq(perm({ address = sim.eepromAddr, method = "getLabel" }), "allow", "EEPROM read allowed")
  T.eq(perm({ address = sim.hddAddr, method = "open", args = { "/claude/data/key.aes" } }), "deny", "raw boot drive denied")
  T.eq(perm({ address = machineAddr, method = "getSensorInformation" }), "allow", "machine read allowed")
  for _, pth in ipairs({ "/claude/data/key.aes", "/CLAUDE/DATA/KEY.AES", "/home/../claude/data/settings.json", "/claude//data/./key.aes" }) do
    T.eq((tools.permission("read_file", { path = pth }, "bypass", conv, settings)), "deny", "read_file denied: " .. pth)
  end
  local ctx = { conv = conv, settings = settings, wait = function() end, cancelled = function() return false end }
  local function lua(code) return tools.run("run_lua", { code = code }, ctx) end
  local out, err = lua('return component.invoke("' .. sim.netAddr .. '", "request", "https://example.com")')
  T.ok(err and out:find("reserved for Claude OS", 1, true), "run_lua: internet invoke refused: " .. out)
  out, err = lua('local p = component.proxy("' .. sim.netAddr .. '"); return p.request("https://example.com")')
  T.ok(err and out:find("reserved for Claude OS", 1, true), "run_lua: internet proxy refused: " .. out)
  out, err = lua('return component.invoke("' .. sim.eepromAddr .. '", "set", "boom")')
  T.ok(err and out:find("reserved for the user", 1, true), "run_lua: EEPROM write refused: " .. out)
  out, err = lua('return component.invoke("' .. sim.hddAddr .. '", "open", "/claude/data/key.aes")')
  T.ok(err and out:find("boot drive", 1, true), "run_lua: raw boot drive refused: " .. out)
  out = lua('return fs.read("/claude/data/key.aes"), fs.read("/Claude/Data/Settings.json")')
  T.ok(out:find("off limits", 1, true) and not out:find("CLAUDEKEY", 1, true), "run_lua: key and settings unreadable: " .. out:sub(1, 120))
  out, err = lua('local p = component.proxy("' .. machineAddr .. '"); return p.getSensorInformation()[2]')
  T.ok(not err and out:find("1000 EU", 1, true), "run_lua: machine proxy still works: " .. out)
  T.ok(#sim.requests == 0 or not sim.requests[#sim.requests].url:find("example.com", 1, true), "no request went out")
end

-------------------------------------------------------------------- boot 2: our BIOS, encrypted key, 429 retry, reopen chat
local setPath = ROOT .. "/hdd/claude/data/settings.json"
local st = json.decode(host.read(setPath))
st.log_upload, st.log_gist, st.log_token = "gist", "abc123gist", "ghp_testtoken"
host.write(setPath, json.encode(st))
posts = {}
local savedEeprom = sim.eepromCode
sim.setup({ root = ROOT, eeprom = savedEeprom, eepromData = sim.hddAddr, machines = {} })
-- setup() makes a fresh hdd component with the same files; boot address must point at it
sim.eepromData = sim.hddAddr
script = {
  function() return { code = 429, headers = { ["retry-after"] = { "1" } }, chunks = {} } end,
  function() return { code = 200, chunks = streamText("Second answer.", "msg_test3") } end,
}
st = {}
sim.driver = function(s)
  if sim.sees("Claude OS stopped") or sim.sees("BIOS - boot error") then return end
  if sim.sees("The API key is encrypted") and not st.unlock then st.unlock = true; sim.paste("pw"); sim.type("\r"); return end
  if sim.sees("How can I help?") and not st.sent then st.sent = true; sim.type("again\r"); return end
  if sim.sees("Second answer.") and not sim.sees("Esc to interrupt") and not st.open then
    st.open = true
    local x, y = sim.find("Please read the") -- the first chat's row in the sidebar (titles are clipped)
    sim.push("touch", sim.screenAddr, x, y, 0, "player")
    return
  end
  if st.open and sim.sees("1000 stored") and not st.back then
    st.back = true
    local x, y = sim.find("+ New chat") -- new chat, then back to the old one (crashed in game once)
    sim.push("touch", sim.screenAddr, x, y, 0, "player")
    return
  end
  if st.back and sim.sees("How can I help?") and not st.again then
    st.again = true
    local x, y = sim.find("Please read the")
    sim.push("touch", sim.screenAddr, x, y, 0, "player")
    return
  end
  if st.again and sim.sees("1000 stored") and not st.done then st.done = true; sim.type("/reboot\r"); return end
end
r = sim.boot()
local screen2 = sim.screenText()
T.eq(r, "reboot", "second boot ends with /reboot")
if r ~= "reboot" then print(screen2) end
T.eq(#posts, 2, "429 then retry")
T.ok(#gistPosts >= 1, "log lines posted to the gist (" .. #gistPosts .. " posts)")
if gistPosts[1] then
  local g1 = gistPosts[1]
  T.eq(g1.url, "https://api.github.com/gists/abc123gist/comments", "gist comments URL")
  T.eq(g1.headers["Authorization"], "Bearer ghp_testtoken", "gist token header")
  local all = ""
  for _, gp in ipairs(gistPosts) do all = all .. json.decode(gp.body).body end
  T.ok(all:find("|I|boot", 1, true) ~= nil, "boot line uploaded (lines from before the upload was enabled are included)")
  T.ok(all:find("|I|req m=opus-5-5", 1, true) ~= nil, "request line uploaded")
  T.ok(not all:find("sk-ant", 1, true) and not all:find("ghp_", 1, true), "no keys or tokens uploaded")
  T.ok(not all:find("again", 1, true) and not all:find("Second answer", 1, true), "no chat text uploaded")
  T.ok(not all:find(sim.hddAddr:sub(1, 8), 1, true), "no component addresses uploaded")
end
T.ok(st.unlock, "passphrase asked")
T.ok(st.open and st.done, "old chat reopened from the sidebar")

T.done("sim")
