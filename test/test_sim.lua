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
local MODS = { "app", "agent", "api", "edit", "gfx", "http", "json", "md", "net", "pool", "poolcmd", "setup", "sha256", "store", "tapefs", "tools", "ui", "bios", "worker" }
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
-- where Claude OS mounted a component (addresses in the sim share their first characters)
function sim.mountOf(addr)
  for _, m in ipairs(kernel.fs.mounts()) do if m.addr == addr then return m.path:sub(1, -2) end end
end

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
sim.setup({ root = ROOT, eeprom = STOCK, chatbox = true, drive2 = true, machines = {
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
local names = kernel.public("1.1|I|tool list_components ok c=gt_machine:e351,call_component")
T.ok(names:find("list_components", 1, true) and names:find("gt_machine", 1, true) and names:find("call_component", 1, true), "tool names and component types are kept: " .. names)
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
  -- run_lua that fails after switching the GPU to its own buffer (as happened in game): the OS
  -- must get its buffer back, or the screen freezes on the last frame
  local gpuA = component.list("gpu")()
  local before = component.invoke(gpuA, "getActiveBuffer")
  out, err = lua('local g = component.proxy(component.list("gpu")()); local b = g.allocateBuffer(20, 5); g.setActiveBuffer(b); g.setForeground(1); error("invalid palette index")')
  T.ok(err and out:find("invalid palette index", 1, true), "run_lua: the failing GPU test reports its error")
  local bl = component.invoke(gpuA, "buffers")
  T.ok(component.invoke(gpuA, "getActiveBuffer") == before and #bl == 1 and bl[1] == before,
    "after run_lua the OS buffer is active again and the leaked buffer is freed")
  -- other drives: / shows mnt/, /mnt lists the drive, the drive's files are readable
  local root = tools.run("list_files", { path = "/" }, ctx)
  T.ok(root:find("mnt/", 1, true) ~= nil, "list / shows mnt/: " .. root)
  local mnt, merr = tools.run("list_files", { path = "/mnt" }, ctx)
  local id = sim.drive2Addr:sub(1, 3)
  T.ok(not merr and mnt:find(id .. "/", 1, true) ~= nil, "list /mnt shows the second drive: " .. mnt)
  local d2, derr = tools.run("list_files", { path = "/mnt/" .. id }, ctx)
  T.ok(not derr and d2:find("readme.txt", 1, true) ~= nil, "list /mnt/<id> works: " .. d2)
  local full, ferr = tools.run("list_files", { path = "/mnt/" .. sim.drive2Addr }, ctx)
  T.ok(not ferr and full:find("readme.txt", 1, true) ~= nil, "list /mnt/<full address> works: " .. full)
  local comps = tools.run("list_components", { filter = "filesystem" }, ctx)
  T.ok(comps:find("boot drive", 1, true) and comps:find("files at /mnt/" .. id .. "/", 1, true) and comps:find("RAM disk", 1, true),
    "list_components says where each drive is: " .. comps)
  T.eq((tools.permission("call_component", { address = sim.hddAddr, method = "spaceUsed" }, "bypass", conv, settings)), "allow", "boot drive info call allowed")
  T.eq((tools.permission("call_component", { address = sim.hddAddr, method = "open", args = { "/x" } }, "bypass", conv, settings)), "deny", "boot drive file access still denied")
  local rd, rerr = tools.run("read_file", { path = "/mnt/" .. id .. "/readme.txt" }, ctx)
  T.ok(not rerr and rd:find("second drive", 1, true) ~= nil, "read a file on the second drive: " .. rd)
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
  if sim.sees("Second answer.") and not sim.sees("Ctrl+C to interrupt") and not st.open then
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


-------------------------------------------------------------------- boot 3: workers + auto-compact
-- Main computer with a network card; one worker running the real worker.lua firmware with
-- two machines and an internet card. History budget 2 KB, so auto-compact runs mid-turn.
do
  local setPath = ROOT .. "/hdd/claude/data/settings.json"
  local st3 = json.decode(host.read(setPath))
  T.ok(type(st3.worker_token) == "string" and #st3.worker_token == 24, "worker token generated")
  st3.history_kb, st3.auto_compact, st3.log_upload, st3.credit_usd, st3.credit_spent = 2, true, "off", 100, 0
  host.write(setPath, json.encode(st3))
  posts = {}
  sim.setup({ root = ROOT, eeprom = savedEeprom, modem = true, drive2 = true, tape = 65536, machines = {} })
  sim.eepromData = sim.hddAddr
  local fw = host.read("os/worker.lua")
  local at = fw:find("@TOKEN@", 1, true)
  fw = fw:sub(1, at - 1) .. st3.worker_token .. fw:sub(at + 7)
  T.ok(#fw <= 4096, "worker firmware with token fits the EEPROM (" .. #fw .. " bytes)")
  local ebf = { type = "gt_machine", methods = {
    getSensorInformation = function() return { "Progress: 5 / 10 s", "Stored Energy: 777 EU" } end,
    isMachineActive = function() return false end } }
  local inet = { type = "internet", methods = { request = function() error("worker internet must not be used") end } }
  local w = sim.addWorker({ code = fw, label = "Worker 1", comps = { ebf, { type = "gt_machine", methods = {
    getSensorInformation = function() return { "Idle" } end } }, inet } })
  T.ok(not w.dead, "worker firmware started: " .. tostring(w.dead))
  local wid = w.modem:sub(1, 8)

  local summaries = 0
  local function toolUse(id, name, input)
    return {
      ev({ type = "content_block_start", index = 0, content_block = O({ type = "tool_use", id = id, name = name, input = O({}) }) }),
      ev({ type = "content_block_delta", index = 0, delta = O({ type = "input_json_delta", partial_json = json.encode(input) }) }),
      ev({ type = "content_block_stop", index = 0 }),
    }
  end
  local function msg(blocks, stop)
    local out = { ev({ type = "message_start", message = O({ id = "msg_w", model = "claude-opus-5-5", usage = O({ input_tokens = 10, output_tokens = 1 }) }) }) }
    for _, b in ipairs(blocks) do for _, e in ipairs(b) do out[#out + 1] = e end end
    out[#out + 1] = ev({ type = "message_delta", delta = O({ stop_reason = stop }), usage = O({ output_tokens = 30 }) })
    out[#out + 1] = ev({ type = "message_stop" })
    return { code = 200, chunks = chunked(table.concat(out), 500) }
  end
  local function reindex(blocks)
    for i, b in ipairs(blocks) do
      for _, e in ipairs(b) do end
    end
    return blocks
  end
  script = {
    function() -- list everything, read a worker machine, try the worker's internet card
      local b1 = toolUse("toolu_L", "list_components", {})
      local b2 = toolUse("toolu_R", "call_component", { address = wid .. "/" .. ebf.addr:sub(1, 8), method = "getSensorInformation" })
      local b3 = toolUse("toolu_I", "call_component", { address = wid .. "/" .. inet.addr:sub(1, 8), method = "request", args = { "https://example.com" } })
      local all = {}
      for i, b in ipairs({ b1, b2, b3 }) do
        for _, e in ipairs(b) do all[#all + 1] = (e:gsub('"index":0', '"index":' .. (i - 1))) end
      end
      return msg({ all }, "tool_use")
    end,
    function() -- a Lua loop over the worker (needs permission)
      return msg({ toolUse("toolu_Lua", "run_lua", { code = 'local out = {}\nfor _, c in ipairs(remote.list("' .. wid .. '")) do\n  if c.type == "gt_machine" then out[#out+1] = remote.invoke(c.address, "getSensorInformation")[1] end\nend\nreturn table.concat(out, ";")' }) }, "tool_use")
    end,
    function() return { code = 200, chunks = streamText("Worker machines read.", "msg_w3") } end,
  }
  sim.http = function(url, body, headers, method)
    if not url:find("/v1/messages", 1, true) then return { code = 404, chunks = {} } end
    posts[#posts + 1] = { body = body, headers = headers }
    if body:find("Write a summary of our conversation so far", 1, true) then
      summaries = summaries + 1
      return { code = 200, chunks = streamText("SUMMARY-" .. summaries .. ": worker " .. wid .. " has two GT machines; EBF stores 777 EU.", "msg_sum") }
    end
    local f = table.remove(script, 1)
    if not f then return { code = 500, chunks = {} } end
    return f()
  end
  st = {}
  sim.driver = function()
    if sim.sees("Claude OS stopped") or sim.sees("BIOS - boot error") then return end
    if sim.sees("The API key is encrypted") and not st.unlock then st.unlock = true; sim.paste("pw"); sim.type("\r"); return end
    if sim.sees("How can I help?") and sim.sees("1 worker") and not st.sent then st.sent = true; sim.type("check the worker machines\r"); return end
    if sim.sees("Permission") and not st.allowed then st.allowed = true; sim.type("y"); return end
    if sim.sees("Worker machines read.") and not sim.sees("Ctrl+C to interrupt") and not st.run1 then st.run1 = true; sim.type("/run prog.lua\r"); return end
    if st.run1 and sim.sees("HELLO PROG") and not st.q then st.q = true; sim.type("q"); return end
    if st.q and sim.sees("Program ended") and not st.run2 then st.run2 = true; sim.type("/run /home/loop.lua\r"); return end
    if st.run2 and sim.sees("LOOPING") and not st.stop then st.stop = true; sim.key(46, 3, { 29, 56 }); return end
    if st.stop and sim.sees("Program stopped (Ctrl+Alt+C)") and not st.big then st.big = true; sim.type("/run /home/big/main.lua\r"); return end
    if st.big and sim.sees("MODULE OK 42 true") and not st.bigq then st.bigq = true; sim.type("q"); return end
    if st.bigq and sim.sees("Program ended") and not st.clone then
      st.clone = true; sim.type("/clone " .. sim.mountOf(sim.drive2Addr) .. " data\r"); return
    end
    if st.clone and sim.sees("Copied Claude OS to") and not st.tlist then st.tlist = true; sim.type("/tape\r"); return end
    if st.tlist and sim.sees("not formatted") and not st.tfmt then
      st.tfmt = true; sim.type("/tape format " .. sim.mountOf(sim.tapeAddr) .. "\r"); return
    end
    if st.tfmt and sim.sees("Format the tape") and not st.tyes then st.tyes = true; sim.type("y"); return end
    if st.tyes and sim.sees("ready for files") and not st.trun then
      st.trun = true
      local tp = sim.mountOf(sim.tapeAddr)
      st.tw1 = kernel.fs.write(tp .. "/game/main.lua", 'local gpu = component.proxy(component.list("gpu")())\ngpu.set(5, 5, "FROM TAPE " .. require("helper").x)\nwhile true do local ev, _, ch = require("event").pull("key_down"); if ch == string.byte("q") then return end end')
      st.tw2 = kernel.fs.write(tp .. "/game/lib/helper.lua", "return { x = 7 }")
      sim.type("/run " .. tp .. "/game/main.lua\r")
      return
    end
    if st.trun and sim.sees("FROM TAPE 7") and not st.tq then st.tq = true; sim.type("q"); return end
    if st.tq and sim.sees("Program ended") and not st.done then st.done = true; sim.type("/reboot\r"); return end
  end
  host.write(ROOT .. "/hdd/home/prog.lua", [==[
local event = require("event")
local gpu = component.proxy(component.list("gpu")())
gpu.set(5, 5, "HELLO PROG")
while true do
  local ev, _, ch = event.pull("key_down")
  if ch == string.byte("q") then return end
end
]==])
  host.write(ROOT .. "/hdd/home/big/main.lua", [==[
local util = require("util")            -- from this program's lib/ folder
local data = dofile("data.lua")         -- relative to the program
local gpu = component.proxy(component.list("gpu")())
gpu.set(5, 5, "MODULE OK " .. util.double(data.n) .. " " .. tostring(fs.exists("/home/big/main.lua")))
while true do
  local ev, _, ch = require("event").pull("key_down")
  if ch == string.byte("q") then return end
end
]==])
  host.write(ROOT .. "/hdd/home/big/lib/util.lua", "return { double = function(x) return x * 2 end }")
  host.write(ROOT .. "/hdd/home/big/data.lua", "return { n = 21 }")
  host.write(ROOT .. "/hdd/home/loop.lua", [==[
local gpu = component.proxy(component.list("gpu")())
local n = 0
while true do n = n + 1; gpu.set(5, 5, "LOOPING " .. n); os.sleep(0.05) end
]==])
  local r3 = sim.boot()
  local screen3 = sim.screenText()
  T.eq(r3, "reboot", "third boot ends with /reboot")
  if r3 ~= "reboot" then print(screen3) end
  T.ok(st.sent, "worker found at boot (top bar shows 1 worker)")
  local st3b = json.decode(host.read(setPath))
  T.ok((st3b.credit_spent or 0) > 0, "credit estimate counts this computer's spending (" .. tostring(st3b.credit_spent) .. ")")
  T.ok(screen3:find("credit ~$99.", 1, true) ~= nil, "top bar shows the credit estimate")
  T.ok(st.q and st.stop and st.done, "/run: program shown, ended with q; looping program stopped with Ctrl+Alt+C; back in Claude OS")
  T.ok(st.bigq, "/run: a program with a lib/ module, dofile and fs works")
  T.ok(st.tw1 and st.tw2, "files written to a formatted tape")
  T.ok(st.tq, "a program with a module runs straight from the tape")
  -- the tape as a folder (kernel.fs over tapefs)
  local fs2, tp = kernel.fs, sim.mountOf(sim.tapeAddr)
  T.ok(fs2.isDirectory(tp) and fs2.isDirectory(tp .. "/game"), "tape root and folders are directories")
  local l = fs2.list(tp .. "/game") or {}
  T.eq(table.concat(l, ","), "lib/,main.lua", "tape folder listing")
  T.eq(fs2.read(tp .. "/game/lib/helper.lua"), "return { x = 7 }", "read back from tape")
  T.ok(fs2.write(tp .. "/log.txt", "a") and fs2.write(tp .. "/log.txt", "b", true) and fs2.write(tp .. "/log.txt", "c", true), "append on tape")
  T.eq(fs2.read(tp .. "/log.txt"), "abc", "appended data")
  T.ok(fs2.write(tp .. "/game/lib/helper.lua", "return { x = 8 }"), "overwrite on tape")
  T.ok(fs2.rename(tp .. "/log.txt", tp .. "/log2.txt") and fs2.read(tp .. "/log2.txt") == "abc", "rename on tape")
  T.ok(fs2.remove(tp .. "/log2.txt") and not fs2.exists(tp .. "/log2.txt"), "delete on tape")
  local tape = fs2.tape(tp)
  local before = tape:info()
  T.ok(before.waste > 0, "replaced files leave reclaimable space (" .. before.waste .. " B)")
  local freed = tape:compact()
  T.eq(freed, before.waste, "compact frees exactly the wasted space")
  T.eq(fs2.read(tp .. "/game/lib/helper.lua"), "return { x = 8 }", "files intact after compact")
  T.eq(fs2.read(tp .. "/game/main.lua"):sub(1, 20), 'local gpu = componen', "first file intact after compact")
  local big = string.rep("x", 70000)
  local okBig, errBig = fs2.write(tp .. "/big.bin", big)
  T.ok(not okBig and tostring(errBig):find("full", 1, true), "writing more than the tape holds fails cleanly: " .. tostring(errBig))
  T.eq(fs2.size(tp .. "/game/lib/helper.lua"), 16, "fs.size works on a tape file (no 'size' field hiding the method)")
  local id1 = tape:id()
  T.ok(type(id1) == "string" and #id1 == 6, "a formatted tape has an id: " .. tostring(id1))
  T.ok(tostring(tape:info().label):find(id1, 1, true), "the tape's label carries its id")
  -- swap in a second Claude tape with the same size and the same label: the cached directory
  -- must not be reused (it would be written over the other tape's files)
  local first = sim.tapeSwap()
  tape:format("Claude tape")
  fs2.write(tp .. "/other.txt", "second tape")
  local id2 = tape:id()
  local second = sim.tapeSwap(first)
  T.ok(id2 ~= id1, "the second tape gets its own id")
  T.eq(fs2.read(tp .. "/game/lib/helper.lua"), "return { x = 8 }", "first tape's files are read after swapping it back")
  T.ok(not fs2.exists(tp .. "/other.txt"), "the second tape's files are not shown for the first tape")
  -- an old-format tape (no id, plain label) gets an id the first time it is loaded
  local old = sim.tapeSwap()
  tape:format(nil)
  tape.dir.id = nil; tape:save(); tape.dir = nil
  pcall(component.invoke, sim.tapeAddr, "setLabel", "Claude tape")
  local id3 = tape:id()
  T.ok(type(id3) == "string" and tape:info().label == "Claude tape " .. id3, "a tape formatted before ids gets one and a matching label")
  sim.tapeSwap(old)
  local D2 = ROOT .. "/drive2"
  T.eq(host.read(D2 .. "/init.lua"), host.read(ROOT .. "/hdd/init.lua"), "/clone copied init.lua")
  T.ok(host.exists(D2 .. "/claude/app.lua") and host.exists(D2 .. "/claude/worker.lua") and host.exists(D2 .. "/claude/bios.lua"), "/clone copied the modules")
  T.ok(host.exists(D2 .. "/claude/data/key.aes") and host.exists(D2 .. "/claude/data/settings.json"), "/clone data copied the key and settings")
  local nchats = 0
  for _, n in ipairs(host.list(D2 .. "/claude/data/chats") or {}) do if n:match("%.chat$") then nchats = nchats + 1 end end
  T.ok(nchats >= 1, "/clone data copied the chats (" .. nchats .. ")")
  local all = {}
  for _, pp in ipairs(posts) do all[#all + 1] = pp.body end
  all = table.concat(all, "\n")
  T.ok(all:find(wid .. "/", 1, true) ~= nil, "list_components shows worker components")
  T.ok(all:find("777 EU", 1, true) ~= nil, "worker machine read through the network")
  T.ok(all:find("a worker's internet is not available", 1, true) ~= nil, "worker internet card refused")
  T.ok(all:find("Progress: 5 / 10 s;Idle", 1, true) ~= nil or all:find("Idle;Progress: 5 / 10 s", 1, true) ~= nil, "run_lua remote.list/invoke loop works")
  T.ok(summaries >= 1, "auto-compact ran (" .. summaries .. " summaries)")
  local after
  for _, pp in ipairs(posts) do
    local b = json.decode(pp.body)
    local first = b.messages[1] and b.messages[1].content and b.messages[1].content[1]
    if first and type(first.text) == "string" and first.text:find("Summary of our earlier conversation", 1, true) then after = b end
  end
  T.ok(after ~= nil, "a later request starts from the summary")
  T.ok(after and after.messages[1].content[1].text:find("continue it", 1, true) ~= nil, "mid-turn summary asks to continue")
  local arch = false
  for _, n in ipairs(host.list(ROOT .. "/hdd/claude/data/chats")) do if n:match("%.archive$") then arch = true end end
  T.ok(arch, "compacted turns archived")
  T.eq(w.dead, nil, "worker still running")
  print(string.format("workers: %d requests served, %d network messages", w.requests or 0, sim.netSent or 0))
end


-------------------------------------------------------------------- boot 4: signed updates (Tier 3 Data Card)
-- The real release files from os/ are served; the manifest's signature is checked with the
-- runner's Java ECDSA (as the Tier 3 card does), then a forged signature must be refused.
do
  local D = ROOT .. "/hdd/claude/data/"
  host.remove(D .. "key.aes")
  host.write(D .. "key.txt", "sk-ant-test-0123456789") -- plain key: the fake tier 2 KDF differs from tier 3's
  -- install the current release files so the update finds nothing to change
  host.write(ROOT .. "/hdd/init.lua", host.read("os/init.lua"))
  for _, m in ipairs(MODS) do host.write(ROOT .. "/hdd/claude/" .. m .. ".lua", host.read("os/" .. m .. ".lua")) end
  sim.dataTier3 = true
  sim.setup({ root = ROOT, eeprom = savedEeprom, machines = {} })
  sim.dataTier3 = nil
  sim.eepromData = sim.hddAddr
  local forge = false
  sim.http = function(url)
    local name = url:match("/os/([^/]+)$")
    if not name then return { code = 404, chunks = {} } end
    local data = host.read("os/" .. name)
    if name == "manifest.sig" and forge then data = string.rep("30", 70) .. "\n" end
    if not data then return { code = 404, chunks = {} } end
    return { code = 200, chunks = { data } }
  end
  st = {}
  sim.driver = function()
    if sim.sees("Claude OS stopped") or sim.sees("BIOS - boot error") then return end
    if sim.sees("How can I help?") and not st.u1 then
      st.u1 = true
      sim.dataNoEnergy = 3 -- the card is short of energy at first: /update must wait for it
      sim.type("/update\r"); return
    end
    if st.u1 and sim.sees("signature verified with the Tier 3") and not st.u2 then
      st.ok1 = sim.sees("up to date") and sim.dataNoEnergy == 0
      st.u2 = true; forge = true; sim.type("/update\r"); return
    end
    if st.u2 and sim.sees("release signature does not match") and not st.u3 then
      st.forged = true
      st.u3 = true; forge = false; sim.dataNoEnergy = 100000; sim.type("/update\r"); return
    end
    if st.u3 and sim.sees("waited a minute") and not st.done then
      st.noenergy = sim.sees("nothing was installed")
      st.done = true; sim.dataNoEnergy = nil; sim.type("/reboot\r"); return
    end
  end
  local r4 = sim.boot()
  if r4 ~= "reboot" then print(sim.screenText()) end
  T.eq(r4, "reboot", "fourth boot ends with /reboot")
  T.ok(st.ok1, "a correctly signed release is accepted and found up to date (signature and SHA-256 checked)")
  T.ok(st.forged, "a release with a forged signature is refused")
  T.ok(st.noenergy, "when the Data Card never gets the energy to check the signature, /update stops with the reason and installs nothing")
end

-------------------------------------------------------------------- boot 5: storage pools (pool.lua, /pool)
-- Three 1.2 MB drives labeled raid and two small tape drives. A 1.5 MB file spans drives;
-- /pool remove moves the data off a drive; the tape pool drains by tape id; programs get
-- require("pool"); /tape format refuses a tape with pool data.
do
  local CAP = 1200000
  sim.setup({ root = ROOT, eeprom = savedEeprom, machines = {}, raids = { CAP, CAP, CAP }, tapes = { 120000, 120000 } })
  sim.eepromData = sim.hddAddr
  local function blob(n, seed) -- deterministic bytes, not one repeated character
    local t = {}
    for i = 1, n, 64 do t[#t + 1] = string.format("%-64s", string.format("%d:%d:", seed, i)) end
    return table.concat(t):sub(1, n)
  end
  local BIG, TAPE = blob(1500000, 1), blob(20000, 2)
  st = {}
  local pool, A
  sim.driver = function()
    if sim.sees("Claude OS stopped") or sim.sees("BIOS - boot error") then return end
    if sim.sees("How can I help?") and not st.lib then
      st.lib = true
      pool = require("pool")
      for _, m in ipairs(kernel.fs.mounts()) do if m.tape then m.tape:format("Claude tape") end end
      local dp = pool.disks()
      st.dmembers = #dp.members
      st.w1 = dp:write("game/big.bin", BIG) and dp:write("Save Game.txt", "level 3")
      local m = dp:stat("game/big.bin")
      local on = {}
      for _, id in ipairs(m.at) do on[id] = (on[id] or 0) + 1 end
      A = m.at[1]
      st.layout = on[A] == 2 and #m.at == 3 and m.at[3] ~= A -- fills the first drive, then the next
      local p2 = pool.disks()
      st.r1 = p2:read("game/big.bin") == BIG and p2:read("game/big.bin", 524000, 2000) == BIG:sub(524001, 526000)
      local r = p2:reader("game/big.bin")
      st.r2 = r:read(1048570, 20) == BIG:sub(1048571, 1048590) and p2:read("Save Game.txt") == "level 3"
      local tp = pool.tapes({ chunk = 8192 })
      st.tmembers = #tp.members
      st.tw = tp:write("level1.pak", TAPE)
      local tm = tp:stat("level1.pak")
      st.tapeHome = tm.at[1]
      local moved, n = tp:drain(tm.at[1])
      local tp2 = pool.tapes()
      st.tdrain = moved == 20000 and n == 1 and #tp.members == 1 and tp2:read("level1.pak") == TAPE
      pool.setMember("tape", st.tapeHome, "exclude")
      host.write(ROOT .. "/hdd/home/p.lua", 'local p = require("pool").disks(); fs.write("/home/out.txt", #p.members .. " " .. #p:list())')
      sim.type("/pool\r"); return
    end
    if st.lib and not st.st1 and sim.sees("Disk pool: 3 member") then
      st.st1 = sim.sees("Tape pool: 1 member") and sim.sees("removed (/pool add")
      sim.type("/pool remove " .. A .. "\r"); return
    end
    if st.st1 ~= nil and not st.y and sim.sees("Move all pool data off disk " .. A) then st.y = true; sim.type("y"); return end
    if st.y and not st.rm and sim.sees("left the disk pool") then
      st.rm = true
      local holder -- the tape that now holds the pool file
      for _, m in ipairs(kernel.fs.mounts()) do if m.tape and m.tape:id() ~= st.tapeHome then holder = m.path end end
      sim.type("/tape format " .. holder:match("/mnt/([^/]+)") .. "\r"); return
    end
    if st.rm and not st.fmt and (sim.sees("holds storage pool data") or sim.sees("Format the tape")) then
      st.fmt = true
      st.refused = sim.sees("holds storage pool data")
      if not st.refused then sim.type("n") end
      sim.type("/run /home/p.lua\r"); return
    end
    if st.fmt and not st.ran and host.read(ROOT .. "/hdd/home/out.txt") then
      st.ran = true
      sim.type("/reboot\r"); return
    end
  end
  local r5 = sim.boot()
  if r5 ~= "reboot" then print(sim.screenText()) end
  T.eq(r5, "reboot", "fifth boot ends with /reboot")
  T.eq(st.dmembers, 3, "the three drives labeled raid form the disk pool")
  T.ok(st.w1, "files written to the disk pool")
  T.ok(st.layout, "a file fills the drive with the most room first, then continues on the next")
  T.ok(st.r1 and st.r2, "whole file, ranges across chunk borders and the cached reader read back the same bytes")
  T.eq(st.tmembers, 2, "both formatted tapes form the tape pool")
  T.ok(st.tw and st.tdrain, "draining a tape moves its file to the other tape intact")
  T.ok(st.st1, "/pool lists members and a removed tape")
  T.ok(st.rm, "/pool remove finishes")
  local dp = pool.disks()
  T.eq(#dp.members, 2, "the removed drive is out of the disk pool")
  T.ok(dp:read("game/big.bin") == BIG and dp:read("Save Game.txt") == "level 3", "every file is intact after the drive's data was moved")
  local gone = true
  for i, a in ipairs(sim.raidAddrs) do if a:sub(1, 8) == A and host.exists(ROOT .. "/raid" .. i .. "/pool") then gone = false end end
  T.ok(gone, "the removed drive's pool folder is deleted")
  T.ok(pool.config().disk.exclude[A], "the removal is remembered in pool.json")
  T.ok(st.refused, "/tape format refuses a tape that holds pool data")
  T.eq(host.read(ROOT .. "/hdd/home/out.txt"), "2 2", "a /run program gets require(\"pool\")")
end
T.done("sim")
