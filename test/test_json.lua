assert(load(host.read("test/strict.lua"), "=strict"))()
local json = T.load("json")
local enc, dec = json.encode, json.decode

local function errmsg(f, ...)
  local ok, e = pcall(f, ...)
  if ok then return nil end
  return tostring(e)
end
local function has(s, part) return s ~= nil and string.find(s, part, 1, true) ~= nil end
local function pure_ascii(s)
  for p = 1, #s, 400 do
    if string.find(string.sub(s, p, p + 399), "[\128-\255]") then return false end
  end
  return true
end

-- scalars
T.eq(enc(nil), "null", "nil")
T.eq(enc(true), "true"); T.eq(enc(false), "false")
T.eq(enc("hi"), '"hi"')
T.eq(enc(json.null), "null")
T.eq(dec("null"), json.null); T.eq(dec("true"), true); T.eq(dec("false"), false)
T.eq(dec('"x"'), "x"); T.eq(dec("  42  "), 42)

-- nested
local v = dec('{"a":[1,2,{"b":[]}],"c":{"d":null,"e":"f"}}')
T.eq(v.a[3].b ~= nil and #v.a[3].b, 0, "nested empty array")
T.eq(getmetatable(v.a[3].b), json.array_mt)
T.eq(getmetatable(v.c), json.object_mt)
T.eq(v.c.d, json.null)
T.eq(enc(v), '{"a":[1,2,{"b":[]}],"c":{"d":null,"e":"f"}}', "nested re-encode")
T.eq(enc({ 1, { 2, 3 }, { x = { 4 } } }), '[1,[2,3],{"x":[4]}]')

-- empty array vs object
T.eq(enc({}), "{}", "unmarked empty")
T.eq(enc(json.array()), "[]"); T.eq(enc(json.object()), "{}")
T.eq(enc(json.array({ 1 })), "[1]")
T.eq(enc(dec("[]")), "[]"); T.eq(enc(dec("{}")), "{}")
T.eq(enc(dec(" [ ] ")), "[]"); T.eq(enc(dec("{ }")), "{}")
T.eq(enc({ a = json.array(), b = json.object() }), '{"a":[],"b":{}}')
T.eq(enc(dec(enc({ a = json.array(), b = json.object() }))), '{"a":[],"b":{}}')
-- mixed table is an object, integer keys stringified
T.eq(enc({ 1, 2, x = 3 }), '{"1":1,"2":2,"x":3}', "mixed")
T.eq(enc({ [3] = "a" }), '{"3":"a"}', "sparse")

-- sorted keys
T.eq(enc({ b = 1, a = 2, c = 3, B = 4, aa = 5, [10] = 6 }), '{"10":6,"B":4,"a":2,"aa":5,"b":1,"c":3}')
local big = {}
for i = 1, 200 do big["k" .. (i * 7919 % 200)] = i end
T.eq(enc(big), enc(dec(enc(big))), "sorted stable through round trip")
T.eq(enc(big), enc(big))

-- escapes
for b = 0, 31 do
  local want
  if b == 8 then want = '"\\b"' elseif b == 9 then want = '"\\t"' elseif b == 10 then want = '"\\n"'
  elseif b == 12 then want = '"\\f"' elseif b == 13 then want = '"\\r"'
  else want = '"\\u00' .. string.format("%02x", b) .. '"' end
  T.eq(enc(string.char(b)), want, "control " .. b)
  T.eq(dec(want), string.char(b), "decode control " .. b)
end
T.eq(enc('a"b\\c/d'), '"a\\"b\\\\c/d"', "quote backslash slash")
T.eq(enc("\127"), '"\\u007f"')
T.eq(dec('"\\"\\\\\\/\\b\\f\\n\\r\\t"'), '"\\/\b\f\n\r\t')
T.eq(dec('"\\u0041\\u00e9"'), "A\195\169")

-- non-ASCII
local mixed = "caf\195\169 \226\130\172 \228\184\173 \240\159\152\128 end"
local e = enc(mixed)
T.eq(e, '"caf\\u00e9 \\u20ac \\u4e2d \\ud83d\\ude00 end"', "encoded form")
T.ok(pure_ascii(e), "ascii")
T.eq(dec(e), mixed, "round trip")
T.eq(dec('"\\uD83D\\uDE00"'), "\240\159\152\128", "surrogate pair")
T.eq(dec('"\\ud83d"'), "\239\191\189", "lone high")
T.eq(dec('"\\ude00"'), "\239\191\189", "lone low")
T.eq(dec('"\\ud83dx"'), "\239\191\189x", "lone high then char")
T.eq(dec('"\\ud83d\\u0041"'), "\239\191\189A", "high then non-low")
T.eq(dec('"\\u0000"'), "\0")
T.eq(enc("\0"), '"\\u0000"')

-- invalid UTF-8
T.eq(enc("a\255b"), '"a\\ufffdb"', "0xFF")
T.eq(enc("\128"), '"\\ufffd"', "stray continuation")
T.eq(enc("\194"), '"\\ufffd"', "truncated 2")
T.eq(enc("\226\130"), '"\\ufffd\\ufffd"', "truncated 3")
T.eq(enc("\192\128"), '"\\ufffd\\ufffd"', "overlong 2")
T.eq(enc("\237\160\128"), '"\\ufffd\\ufffd\\ufffd"', "encoded surrogate")
T.eq(enc("\244\144\128\128"), '"\\ufffd\\ufffd\\ufffd\\ufffd"', "above U+10FFFF")
T.eq(enc("\240\159\152"), '"\\ufffd\\ufffd\\ufffd"', "truncated 4")

-- numbers
T.eq(enc(0), "0"); T.eq(enc(-0.0), "0", "-0"); T.eq(enc(-1), "-1"); T.eq(enc(123456789), "123456789")
T.eq(enc(1.5), "1.5"); T.eq(enc(-0.25), "-0.25")
T.eq(enc(3.0), "3", "3.0")
T.eq(enc(2^53 - 1), "9007199254740991")
T.eq(enc(-2^53), "-9007199254740992", "-2^53")
local n60 = enc(2^60)
T.ok(has(n60, "e") or #n60 >= 19, "2^60 float form: " .. n60)
T.eq(tonumber(n60), 2^60, "2^60 round trip")
T.ok(has(enc(1e300), "e+300"), "1e300: " .. enc(1e300))
T.eq(tonumber(enc(1e300)), 1e300)
T.eq(tonumber(enc(0.1)), 0.1); T.eq(enc(0.1), "0.1")
T.eq(tonumber(enc(1 / 3)), 1 / 3)
T.eq(enc(0 / 0), "null"); T.eq(enc(math.huge), "null"); T.eq(enc(-math.huge), "null")
T.eq(enc({ math.huge, 1 }), "[null,1]")
local i64 = load("return 1152921504606846976")()
T.eq(tonumber(enc(i64)), 2^60, "integer 2^60")
T.eq(dec("0"), 0); T.eq(dec("-0") == 0, true); T.eq(dec("12"), 12); T.eq(dec("-7"), -7)
T.eq(dec("1.5"), 1.5); T.eq(dec("1e3"), 1000); T.eq(dec("1E+2"), 100); T.eq(dec("2.5e-1"), 0.25)
T.eq(dec("1e300"), 1e300); T.eq(dec("-0.5"), -0.5)
T.eq(dec("[1,2.5,-3]")[2], 2.5)
if load("return 3 // 2") then T.eq(math.type(dec("12")), "integer", "5.3 integer decode") end

-- raw
T.eq(enc({ json.raw('{"x":1}'), 2 }), '[{"x":1},2]', "raw in array")
T.eq(enc({ b = json.raw("[1, 2]"), a = 1 }), '{"a":1,"b":[1, 2]}', "raw in object")
T.eq(enc(json.raw("true")), "true")
T.eq(enc({ json.null, json.null }), "[null,null]")
T.eq(enc({ a = json.null }), '{"a":null}')

-- unsupported
T.ok(has(errmsg(enc, print), "json:"), "function")
T.ok(errmsg(enc, { f = print }), "function in table")
T.ok(errmsg(enc, coroutine.create(print)), "thread")
T.ok(errmsg(enc, { [true] = 1 }), "boolean key")
T.ok(errmsg(enc, { [1.5] = 1 }), "float key")
T.ok(errmsg(enc, { [{}] = 1 }), "table key")

-- malformed
local function bad(src, pos, what)
  local m = errmsg(dec, src)
  T.ok(has(m, "json:") and has(m, " at byte " .. pos), (what or src) .. " -> " .. tostring(m))
end
bad('{"a":}', 6)
bad("[1,]", 4)
bad('"abc', 1, "unterminated")
bad('"ab\\', 1, "unterminated after backslash")
bad("[1,2", 5, "unterminated array")
bad('{"a":1', 7, "unterminated object")
bad("{} x", 4, "trailing garbage")
bad("1 2", 3, "trailing number")
bad("", 1, "empty")
bad("   ", 4, "blank")
bad('{"a" 1}', 6, "missing colon")
bad("{a:1}", 2, "unquoted key")
bad('{"a":1,}', 8, "trailing comma object")
bad("[1 2]", 4, "missing comma")
bad('"\\x"', 2, "bad escape")
bad('"\\u12g4"', 2, "bad hex")
bad("tru", 1); bad("nul", 1); bad("01x", 2); bad("-", 2); bad("1.", 3); bad("1e", 3); bad(".5", 1)
T.ok(has(errmsg(dec, 5), "json:"), "non-string input")

-- SSE payload
local sse = '{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\": \\"/home"}}'
local p = dec(sse)
T.eq(p.type, "content_block_delta"); T.eq(p.index, 0)
T.eq(p.delta.type, "input_json_delta")
T.eq(p.delta.partial_json, '{"path": "/home')
local p2 = dec('{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Caf\\u00e9 \\ud83d\\ude00\\n"}}')
T.eq(p2.delta.text, "Caf\195\169 \240\159\152\128\n")

-- large round trip
local pieces = {}
local unit = 'plain ascii text, "quoted" \\ back\\slash\nline\ttab \195\169\226\130\172\240\159\152\128 \1\31 end. '
for k = 1, 3000 do pieces[k] = unit .. k end
local bigs = table.concat(pieces)
T.ok(#bigs > 200000, "big string size " .. #bigs)
local arr = {}
for k = 1, 5000 do
  if k % 3 == 0 then arr[k] = { id = k, name = "item" .. k, tags = json.array(), ok = true }
  elseif k % 3 == 1 then arr[k] = k * 1.25
  else arr[k] = "s" .. k end
end
local doc = { text = bigs, list = arr, nested = { more = { bigs } } }
local ticks = 0
json.tick = function() ticks = ticks + 1 end
local t0 = host.time()
local text = enc(doc)
local t1 = host.time()
local back = dec(text)
local t2 = host.time()
json.tick = nil
print(string.format("large: %d bytes encoded in %.3fs, decoded in %.3fs, %d tick calls", #text, t1 - t0, t2 - t1, ticks))
T.ok(pure_ascii(text), "large output is ASCII")
T.eq(back.text == bigs, true, "big string equal")
T.eq(back.nested.more[1] == bigs, true, "nested big string equal")
T.eq(#back.list, 5000)
local same = true
for k = 1, 5000 do
  local a, b = arr[k], back.list[k]
  if type(a) == "table" then
    if b.id ~= a.id or b.name ~= a.name or b.ok ~= true or #b.tags ~= 0 then same = false end
  elseif a ~= b then same = false end
end
T.ok(same, "5000-element array equal")
T.ok(ticks >= 4, "json.tick called (" .. ticks .. ")")
T.eq(enc(back), text, "re-encode identical")
-- no tick set: nothing breaks
T.eq(enc(dec(text)), text)

-- a chunk boundary inside a multibyte sequence must not corrupt it
for shift = 0, 4 do
  local s = string.rep("a", 396 + shift) .. string.rep("\240\159\152\128", 300)
  T.eq(dec(enc(s)), s, "chunk boundary shift " .. shift)
end
-- many escapes in a long string (decode stays linear)
local many = string.rep("a\nb\"", 40000)
local t3 = host.time()
T.eq(dec(enc(many)), many, "many escapes")
print(string.format("many escapes: %.3fs", host.time() - t3))

T.done("json")
