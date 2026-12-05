-- Unit tests for http.sse, api helpers, edit, ui.wrap and the kernel log scrubber.
--   bash test/run.sh both test/test_core.lua
assert(load(host.read("test/strict.lua"), "=strict"))()
local cache = {}
function require(n) if not cache[n] then cache[n] = T.load(n) end return cache[n] end
kernel = { fs = {}, log = function() end, yield = function() end }
computer = { uptime = host.time, freeMemory = function() return 1e6 end, totalMemory = function() return 2e6 end }
component = { list = function() return function() end end, invoke = function() end }

local json = require("json")
local http = require("http")

-------------------------------------------------------------------- SSE
local stream = "event: message_start\ndata: {\"a\":1}\n\n: comment\n\nevent: ping\r\ndata: {}\r\n\r\n" ..
  "data: line1\ndata: line2\n\nevent: x\ndata: {\"long\":\"" .. string.rep("y", 3000) .. "\"}\n\n"
for _, size in ipairs({ 1, 2, 7, 64, 2048, #stream }) do
  local got = {}
  local p = http.sse(function(e, d) got[#got + 1] = e .. "=" .. #d end)
  for i = 1, #stream, size do p:feed(stream:sub(i, i + size - 1)) end
  p:finish()
  T.eq(table.concat(got, ","), "message_start=7,ping=2,message=11,x=3011", "sse chunk size " .. size)
end
T.eq(http.statusFromError("Server returned HTTP response code: 529 for URL: x"), 529, "status from error")

-------------------------------------------------------------------- api
local api = require("api")
local body, beta = api.body({ model = "claude-haiku-5-5", max_tokens = 1000, effort = "low", fallbacks = true,
  system = '[{"type":"text","text":"s"}]', tools = "[]", messages = { '{"role":"user","content":"hi"}' } })
local b = json.decode(body)
T.eq(beta, nil, "haiku has no fallback beta")
T.eq(b.fallbacks, nil, "no fallbacks param for haiku")
T.eq(b.max_tokens, 1000, "max_tokens")
T.eq(b.messages[1].content, "hi", "messages raw")
local _, beta2 = api.body({ model = "claude-opus-5-5", max_tokens = 1, fallbacks = true, messages = {} })
T.eq(beta2, "server-side-fallback-2026-07-01", "opus fallback beta")
T.eq(string.format("%.4f", api.cost("claude-opus-5-5", { input = 1e6, output = 1e6, cache_write = 1e6, cache_read = 1e6 })), "29.2000", "cost")

local content = {
  { type = "thinking", thinking = "", signature = "s1" },
  { type = "text", text = "partial" },
  { type = "tool_use", id = "t1", name = "x", input = {} },
  { type = "fallback", from = { model = "a" }, to = { model = "b" } },
  { type = "thinking", thinking = "", signature = "s2" },
  { type = "text", text = "after" },
}
local e = api.echoable(content)
local types = {}
for _, x in ipairs(e) do types[#types + 1] = x.type end
T.eq(table.concat(types, ","), "text,fallback,thinking,text", "fallback echo rule")
T.eq(#api.echoable({ { type = "text", text = "a" } }), 1, "no fallback: unchanged")

-------------------------------------------------------------------- edit
unicode.char = unicode.char
local edit = require("edit")
local ed = edit.new({ multi = true })
ed:insert("hello world")
T.eq(ed:key(0, 203, { ctrl = true }), "changed", "ctrl-left")
ed:insert("big ")
T.eq(ed:text(), "hello big world", "insert at word")
ed:insert("a\r\nb")
T.eq(ed:text(), "hello big a\nbworld", "paste CRLF splits lines")
T.eq(ed:key(13, 28, {}), "submit", "enter submits")
T.eq(ed:key(13, 28, { shift = true }), "changed", "shift-enter newline")
local ed2 = edit.new()
ed2:set(string.rep("x", 25))
local rows, crow, cx = ed2:layout(10)
T.eq(#rows, 3, "wrap rows")
T.eq(crow .. ":" .. cx, "3:5", "cursor after text")
ed2:set(string.rep("x", 20))
rows, crow, cx = ed2:layout(10)
T.eq(#rows .. " " .. crow .. ":" .. cx, "3 3:0", "cursor on new row at exact fit")
local ed3 = edit.new({ mask = true })
ed3:set("sk-ant-api03-secret-ABCD")
T.eq(ed3:layout(80)[1]:sub(-4), "ABCD", "mask shows last 4")
T.ok(not ed3:layout(80)[1]:find("secret", 1, true), "mask hides the rest")
local h = { "first", "second" }
local ed4 = edit.new({ multi = true, hist = h })
ed4:insert("draft")
ed4:key(0, 200, {})
T.eq(ed4:text(), "second", "history up")
ed4:key(0, 200, {})
T.eq(ed4:text(), "first", "history up again")
ed4:key(0, 208, {}); ed4:key(0, 208, {})
T.eq(ed4:text(), "draft", "history back to draft")

-------------------------------------------------------------------- ui.wrap
kernel.gpu = nil
local gfx = require("gfx")
local ui = require("ui")
local w = ui.wrap("aaa bbb ccc " .. string.rep("z", 30) .. "\n\tx", 10)
for _, l in ipairs(w) do T.ok(unicode.wlen(l) <= 10, "wrap width: " .. l) end
T.eq(w[#w], "    x", "tab expanded")
local long = string.rep("word ", 400)
local t0 = host.time()
local wl = ui.wrap(long, 77)
T.ok(#wl > 20, "long paragraph wrapped without slow patterns")
print(string.format("wrap 2000 chars: %.1f ms", (host.time() - t0) * 1000))

-------------------------------------------------------------------- sha256 (plain Lua) vs Java
local sha256 = require("sha256")
local function javaHex(s) return (host.sha256(s):gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
T.eq(sha256.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 of empty string")
T.eq(sha256.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 of abc")
for _, n in ipairs({ 55, 56, 63, 64, 65, 119, 120, 1000 }) do
  local s = string.rep("\255", n)
  T.eq(sha256.hex(s), javaHex(s), "sha256 padding at " .. n .. " bytes")
end
local yields = 0
local t1 = host.time()
local all = {}
for _, f in ipairs({ "app", "agent", "tools", "init", "md", "ui", "sha256" }) do
  local d = host.read("os/" .. f .. ".lua")
  all[#all + 1] = d
  T.eq(sha256.hex(d, function() yields = yields + 1 end), javaHex(d), "sha256 of os/" .. f .. ".lua")
end
local bytes = #table.concat(all)
print(string.format("sha256 %d KB: %.0f ms, %d yields", math.floor(bytes / 1024), (host.time() - t1) * 1000, yields))
T.ok(yields >= math.floor(bytes / 16384) - 7, "sha256 yields every 16 KB")

T.done("core")
