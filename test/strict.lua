-- Test prelude: makes plain Lua (run by test/run.sh) look like an OpenComputers machine
-- closely enough for the modules in os/, and enforces the in-game performance rules.
--
-- * OC's machine.lua replaces string.find/match/gmatch/gsub with a pure-Lua pattern
--   engine for any subject string of 500 bytes or more (only plain finds stay native).
--   That engine is very slow, so os/ code must never use patterns on long strings.
--   Here such a call raises an error, so tests catch it.
-- * `unicode` is emulated (len/sub/wlen/wtrunc/char/isWide/charWidth) for UTF-8.
-- * T.load("json") loads os/json.lua the way init.lua does.

local SHORT = 500
local s_find, s_match, s_gmatch, s_gsub = string.find, string.match, string.gmatch, string.gsub
local SPECIALS = "^$*+?.([%-"
local function nospecials(p)
  for i = 1, #p do
    if s_find(SPECIALS, p:sub(i, i), 1, true) then return false end
  end
  return true
end
local function slow(name)
  error(name .. " with a pattern on a string of " .. SHORT .. "+ bytes (slow pure-Lua path in OC)", 3)
end
string.find = function(s, p, init, plain)
  if #s >= SHORT and not (plain or nospecials(p)) then slow("string.find") end
  return s_find(s, p, init, plain)
end
string.match = function(s, p, init)
  if #s >= SHORT then slow("string.match") end
  return s_match(s, p, init)
end
string.gmatch = function(s, p)
  if #s >= SHORT then slow("string.gmatch") end
  return s_gmatch(s, p)
end
string.gsub = function(s, p, r, n)
  if #s >= SHORT then slow("string.gsub") end
  return s_gsub(s, p, r, n)
end
-- method syntax ("x"):gsub goes through the string metatable's __index = string table, so
-- replacing the fields above covers it.

-- ---------------------------------------------------------------- unicode
local function decode(s)
  local cps, i, n = {}, 1, #s
  while i <= n do
    local c = s:byte(i)
    local cp, len
    if c < 0x80 then cp, len = c, 1
    elseif c >= 0xF0 then cp, len = c % 8, 4
    elseif c >= 0xE0 then cp, len = c % 16, 3
    elseif c >= 0xC0 then cp, len = c % 32, 2
    else cp, len = 0xFFFD, 1 end
    for k = 1, len - 1 do
      local b = s:byte(i + k) or 0x80
      cp = cp * 64 + (b % 64)
    end
    cps[#cps + 1] = cp
    i = i + len
  end
  return cps
end
local function encode1(cp)
  if cp < 0x80 then return string.char(cp)
  elseif cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  else
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
      0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
end
local function wide(cp)
  return (cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or
         (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF) or
         (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFF60) or
         (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x1F300 and cp <= 0x1F64F) or
         (cp >= 0x20000 and cp <= 0x3FFFD)
end
local function cat(cps, i, j)
  local out = {}
  for k = i, j do out[#out + 1] = encode1(cps[k]) end
  return table.concat(out)
end
unicode = {
  char = function(...)
    local out = {}
    for _, cp in ipairs({...}) do out[#out + 1] = encode1(cp) end
    return table.concat(out)
  end,
  len = function(s) return #decode(s) end,
  sub = function(s, i, j)
    local cps = decode(s)
    local n = #cps
    j = j or n
    if i < 0 then i = n + i + 1 end
    if j < 0 then j = n + j + 1 end
    if i < 1 then i = 1 end
    if j > n then j = n end
    if i > j then return "" end
    return cat(cps, i, j)
  end,
  wlen = function(s)
    local w = 0
    for _, cp in ipairs(decode(s)) do w = w + (wide(cp) and 2 or 1) end
    return w
  end,
  wtrunc = function(s, n)
    -- OC: returns the longest prefix whose width is < n
    local w, out = 0, {}
    for _, cp in ipairs(decode(s)) do
      local cw = wide(cp) and 2 or 1
      if w + cw >= n then break end
      w = w + cw
      out[#out + 1] = encode1(cp)
    end
    return table.concat(out)
  end,
  isWide = function(s) local c = decode(s)[1]; return c ~= nil and wide(c) end,
  charWidth = function(s) local c = decode(s)[1]; return (c and wide(c)) and 2 or 1 end,
  lower = string.lower, upper = string.upper,
}

-- ---------------------------------------------------------------- sandbox
-- machine.lua's sandbox has no collectgarbage (allowGC=false in the GTNH config), dofile,
-- loadfile, package, io, os.exit/getenv/remove/rename/execute/tmpname, and only
-- debug.getinfo/traceback/getlocal/getupvalue. Remove them here too.
local real_gc = collectgarbage
collectgarbage, dofile, loadfile, package, io = nil, nil, nil, nil, nil
for _, k in ipairs({ "exit", "getenv", "remove", "rename", "execute", "tmpname", "setlocale" }) do os[k] = nil end
do
  local keep = { getinfo = true, traceback = true, getlocal = true, getupvalue = true }
  for k in pairs(debug) do if not keep[k] then debug[k] = nil end end
end

-- ---------------------------------------------------------------- test helpers
T = { failures = 0, count = 0, gc = real_gc }
function T.load(name)
  local src = host.read("os/" .. name .. ".lua")
  assert(src, "missing os/" .. name .. ".lua")
  local f, err = load(src, "=" .. name, "t", _ENV or _G)
  assert(f, err)
  return f(name)
end
local function show(v)
  if type(v) == "string" then return string.format("%q", v) end
  return tostring(v)
end
function T.eq(got, want, msg)
  T.count = T.count + 1
  if got ~= want then
    T.failures = T.failures + 1
    print("FAIL " .. (msg or "") .. "\n  got:  " .. show(got) .. "\n  want: " .. show(want))
  end
end
function T.ok(cond, msg)
  T.count = T.count + 1
  if not cond then
    T.failures = T.failures + 1
    print("FAIL " .. (msg or "assertion"))
  end
end
function T.done(name)
  print(string.format("%s: %d checks, %d failures (%s)", name, T.count, T.failures, _VERSION))
  if T.failures > 0 then error("tests failed", 0) end
end
print = function(...)
  local t = table.pack(...)
  for i = 1, t.n do t[i] = tostring(t[i]) end
  host.out(table.concat(t, "\t", 1, t.n) .. "\n")
end
