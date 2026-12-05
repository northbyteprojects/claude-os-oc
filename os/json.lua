-- JSON encoder/decoder for OpenComputers (Lua 5.2 and 5.3).
-- No patterns on long strings (OC's pure-Lua pattern engine is slow above 500 bytes), table-buffered
-- output, sorted object keys (byte-stable output), pure-ASCII encoded text.
-- Optional json.tick: a function called about every 2000 values / 16 KB so long jobs can yield.
local json = {}

local byte, sub, find, char, format = string.byte, string.sub, string.find, string.char, string.format
local concat, sort = table.concat, table.sort
local floor, huge = math.floor, math.huge
local setmetatable, getmetatable, type, pairs, tonumber, error = setmetatable, getmetatable, type, pairs, tonumber, error

json.null = setmetatable({}, { __tostring = function() return "null" end })
json.array_mt = { __name = "json.array" }
json.object_mt = { __name = "json.object" }
local array_mt, object_mt, null = json.array_mt, json.object_mt, json.null
local raw_mt = { __name = "json.raw" }

function json.array(t) return setmetatable(t or {}, array_mt) end
function json.object(t) return setmetatable(t or {}, object_mt) end
function json.raw(s) return setmetatable({ raw = s }, raw_mt) end

local TICK_VALUES, TICK_BYTES, MAXDEPTH = 2000, 16384, 500

-- ------------------------------------------------------------------ encode
local esc = {}
for b = 0, 31 do esc[b] = format("\\u%04x", b) end
esc[8], esc[9], esc[10], esc[12], esc[13] = "\\b", "\\t", "\\n", "\\f", "\\r"
esc[34], esc[92], esc[127] = '\\"', "\\\\", "\\u007f"

local function u16(cp)
  if cp >= 0x10000 then
    cp = cp - 0x10000
    return format("\\u%04x\\u%04x", 0xD800 + floor(cp / 1024), 0xDC00 + cp % 1024)
  end
  return format("\\u%04x", cp)
end

local function cont(x) return x and x >= 0x80 and x <= 0xBF end

-- escape one chunk (< 500 bytes), returns a string
local function esc_chunk(c)
  if find(c, '^[ !#-Z%[%]^-~]*$') then return c end
  local out, n, i, len = {}, 0, 1, #c
  while i <= len do
    local b = byte(c, i)
    local r, adv = nil, 1
    if b < 0x80 then
      r = esc[b] or char(b)
    else
      local b1, b2, b3 = byte(c, i + 1, i + 3)
      if b >= 0xC2 and b <= 0xDF and cont(b1) then
        r, adv = u16((b - 0xC0) * 64 + b1 - 0x80), 2
      elseif b >= 0xE0 and b <= 0xEF and cont(b1) and cont(b2)
          and not (b == 0xE0 and b1 < 0xA0) and not (b == 0xED and b1 > 0x9F) then
        r, adv = u16((b - 0xE0) * 4096 + (b1 - 0x80) * 64 + b2 - 0x80), 3
      elseif b >= 0xF0 and b <= 0xF4 and cont(b1) and cont(b2) and cont(b3)
          and not (b == 0xF0 and b1 < 0x90) and not (b == 0xF4 and b1 > 0x8F) then
        r, adv = u16((b - 0xF0) * 262144 + (b1 - 0x80) * 4096 + (b2 - 0x80) * 64 + b3 - 0x80), 4
      else
        r = "\\ufffd"
      end
    end
    n = n + 1; out[n] = r
    i = i + adv
  end
  return concat(out)
end

local function fmt_number(n)
  if n ~= n or n == huge or n == -huge then return "null" end
  if n == 0 then return "0" end
  if n == floor(n) and n > -9007199254740992 and n < 9007199254740992 then
    return format("%.0f", n) -- exact below 2^53; %d is only 32-bit in some Lua 5.2 builds
  end
  for p = 15, 17 do
    local s = format("%." .. p .. "g", n)
    if p == 17 or tonumber(s) == n then return s end
  end
end

function json.encode(v)
  local buf, bn, cnt = {}, 0, 0
  local function put(s) bn = bn + 1; buf[bn] = s end
  local function tick(w)
    cnt = cnt + w
    if cnt >= TICK_VALUES then
      cnt = 0
      if json.tick then json.tick() end
    end
  end
  local enc
  local function enc_string(s)
    put('"')
    local len = #s
    if len < 500 then
      put(esc_chunk(s))
    else
      local pos = 1
      while pos <= len do
        local e = pos + 399
        if e < len then
          -- do not cut inside a UTF-8 sequence
          local k = 0
          while k < 3 do
            local x = byte(s, e + 1)
            if x >= 0x80 and x <= 0xBF then e = e - 1; k = k + 1 else break end
          end
        else
          e = len
        end
        put(esc_chunk(sub(s, pos, e)))
        tick(50)
        pos = e + 1
      end
    end
    put('"')
  end
  function enc(v, depth)
    tick(1)
    local t = type(v)
    if t == "string" then return enc_string(v)
    elseif t == "number" then return put(fmt_number(v))
    elseif t == "boolean" then return put(v and "true" or "false")
    elseif t == "nil" or v == null then return put("null")
    elseif t ~= "table" then error("json: cannot encode " .. t, 3) end
    local mt = getmetatable(v)
    if mt == raw_mt then return put(v.raw) end
    if depth > MAXDEPTH then error("json: nesting too deep", 3) end
    local n = #v
    local as_array
    if mt == array_mt then as_array = true
    elseif mt == object_mt then as_array = false
    elseif n > 0 then
      local c = 0
      for _ in pairs(v) do c = c + 1 end
      as_array = (c == n)
    else
      as_array = false
    end
    if as_array then
      put("[")
      for i = 1, n do
        if i > 1 then put(",") end
        enc(v[i], depth + 1)
      end
      return put("]")
    end
    local keys, vals, kn = {}, {}, 0
    for k, x in pairs(v) do
      local ks
      if type(k) == "string" then ks = k
      elseif type(k) == "number" and k == floor(k) and k > -huge and k < huge then ks = format("%.0f", k)
      else error("json: unsupported key type " .. type(k), 3) end
      kn = kn + 1; keys[kn] = ks; vals[ks] = x
    end
    sort(keys)
    put("{")
    for i = 1, kn do
      if i > 1 then put(",") end
      enc_string(keys[i])
      put(":")
      enc(vals[keys[i]], depth + 1)
    end
    return put("}")
  end
  enc(v, 0)
  return concat(buf)
end

-- ------------------------------------------------------------------ decode
local function utf8char(cp)
  if cp < 0x80 then return char(cp)
  elseif cp < 0x800 then return char(0xC0 + floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64, 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
end

local simple = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t" }

function json.decode(s)
  if type(s) ~= "string" then error("json: string expected", 2) end
  local len, i = #s, 1
  local bs = find(s, "\\", 1, true) or false -- next backslash at or after some point (false: none left)
  local cnt, tickpos = 0, TICK_BYTES
  local function fail(what, pos) error("json: " .. what .. " at byte " .. (pos or i), 0) end
  local function ws()
    while true do
      local c = byte(s, i)
      if c == 32 or c == 10 or c == 13 or c == 9 then i = i + 1 else return end
    end
  end

  local function hex4(p)
    local h = sub(s, p, p + 3)
    if #h == 4 and find(h, "^%x%x%x%x$") then return tonumber(h, 16) end
  end

  local function pstring()
    local st = i + 1
    local j, q, parts, np = st, nil, nil, 0
    while true do
      if not q or q < j then
        q = find(s, '"', j, true)
        if not q then fail("unterminated string", i) end
      end
      if bs and bs < j then bs = find(s, "\\", j, true) or false end
      if not bs or bs > q then
        local run = sub(s, st, q - 1)
        i = q + 1
        if parts then parts[np + 1] = run; return concat(parts) end
        return run
      end
      parts = parts or {}
      np = np + 1; parts[np] = sub(s, st, bs - 1)
      local c = byte(s, bs + 1)
      local adv = 2
      local r = simple[c]
      if not r then
        if c ~= 117 then fail("bad escape", bs) end
        local cp = hex4(bs + 2)
        if not cp then fail("bad \\u escape", bs) end
        adv = 6
        if cp >= 0xD800 and cp <= 0xDBFF then
          local lo = (sub(s, bs + 6, bs + 7) == "\\u") and hex4(bs + 8)
          if lo and lo >= 0xDC00 and lo <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
            adv = 12
          else
            cp = 0xFFFD
          end
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          cp = 0xFFFD
        end
        r = utf8char(cp)
      end
      np = np + 1; parts[np] = r
      j = bs + adv
      st = j
    end
  end

  local function digits()
    local a = i
    while true do
      local c = byte(s, i)
      if c and c >= 48 and c <= 57 then i = i + 1 else break end
    end
    if i == a then fail("bad number", i) end
  end

  local function pnumber()
    local a = i
    if byte(s, i) == 45 then i = i + 1 end
    if byte(s, i) == 48 then i = i + 1 else digits() end
    if byte(s, i) == 46 then i = i + 1; digits() end
    local c = byte(s, i)
    if c == 101 or c == 69 then
      i = i + 1
      c = byte(s, i)
      if c == 43 or c == 45 then i = i + 1 end
      digits()
    end
    return tonumber(sub(s, a, i - 1))
  end

  local function literal(word, val)
    if sub(s, i, i + #word - 1) ~= word then fail("unexpected character", i) end
    i = i + #word
    return val
  end

  local parse
  function parse(depth)
    ws()
    cnt = cnt + 1
    if cnt >= TICK_VALUES or i >= tickpos then
      cnt, tickpos = 0, i + TICK_BYTES
      if json.tick then json.tick() end
    end
    local c = byte(s, i)
    if not c then fail("unexpected end of input", i) end
    if c == 34 then return pstring()
    elseif c == 123 or c == 91 then
      if depth > MAXDEPTH then fail("nesting too deep", i) end
      if c == 91 then
        local arr, n = setmetatable({}, array_mt), 0
        i = i + 1
        ws()
        if byte(s, i) == 93 then i = i + 1; return arr end
        while true do
          n = n + 1; arr[n] = parse(depth + 1)
          ws()
          local d = byte(s, i)
          if d == 44 then i = i + 1
          elseif d == 93 then i = i + 1; return arr
          else fail("expected ',' or ']'", i) end
        end
      end
      local obj = setmetatable({}, object_mt)
      i = i + 1
      ws()
      if byte(s, i) == 125 then i = i + 1; return obj end
      while true do
        ws()
        if byte(s, i) ~= 34 then fail("expected string key", i) end
        local k = pstring()
        ws()
        if byte(s, i) ~= 58 then fail("expected ':'", i) end
        i = i + 1
        obj[k] = parse(depth + 1)
        ws()
        local d = byte(s, i)
        if d == 44 then i = i + 1
        elseif d == 125 then i = i + 1; return obj
        else fail("expected ',' or '}'", i) end
      end
    elseif c == 116 then return literal("true", true)
    elseif c == 102 then return literal("false", false)
    elseif c == 110 then return literal("null", null)
    elseif c == 45 or (c >= 48 and c <= 57) then return pnumber()
    end
    fail("unexpected character", i)
  end

  local v = parse(0)
  ws()
  if i <= len then fail("trailing garbage", i) end
  return v
end

return json
