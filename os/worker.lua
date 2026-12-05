-- Claude OS worker firmware (EEPROM, < 4096 bytes). No drive or OS needed: CPU, RAM,
-- network card, this EEPROM, component buses. Lends its components to Claude OS over
-- the network. The shared token below is filled in by /worker-flash in Claude OS.
-- in : port P  "CLW", token, id, op, a, b, c    op = hello | list | info | invoke
-- out: to sender "CLR", id, seq, total, ok, chunk (reply = Lua literal, 6000-byte chunks)
local C, P, PORT = component, computer, 4711
local function I(a, m, ...) return C.invoke(a, m, ...) end
local ee = C.list("eeprom")()
local token = "@TOKEN@"
local modem = C.list("modem")()
if not modem then error("worker: no network card", 0) end
I(modem, "open", PORT)

local function ser(v, d)
  local t = type(v)
  if t == "string" then return string.format("%q", v) end
  if t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "0/0" end
    return string.format(v % 1 == 0 and v > -2^53 and v < 2^53 and "%.0f" or "%.17g", v)
  end
  if t == "boolean" or t == "nil" then return tostring(v) end
  if t ~= "table" or (d or 0) > 8 then return string.format("%q", tostring(v)) end
  local out = {}
  for k, x in pairs(v) do
    out[#out + 1] = "[" .. ser(k, 9) .. "]=" .. ser(x, (d or 0) + 1)
  end
  return "{" .. table.concat(out, ",") .. "}"
end

local DENY = { internet = 1, modem = 1, tunnel = 1, computer = 1 }
local EEW = { set = 1, setData = 1, setLabel = 1, makeReadonly = 1 }

local function handle(op, a, b, c)
  if op == "hello" then
    local n = 0
    for _ in C.list() do n = n + 1 end
    return { name = ee and I(ee, "getLabel") or "worker", n = n, mem = P.freeMemory(), v = 1 }
  elseif op == "list" then
    local r = {}
    for addr, t in C.list() do r[#r + 1] = { addr, t } end
    return r
  elseif op == "info" then
    local t = C.type(a)
    if not t then error("no such component", 0) end
    local r = {}
    for m, direct in pairs(C.methods(a)) do
      local ok, doc = pcall(C.doc, a, m)
      r[#r + 1] = { m, direct, ok and doc and doc:sub(1, 160) or "" }
    end
    return { type = t, methods = r }
  elseif op == "invoke" then
    local t = C.type(a)
    if not t then error("no such component", 0) end
    if DENY[t] or (t == "eeprom" and EEW[b]) then error("not allowed on a worker: " .. t .. "." .. tostring(b), 0) end
    local args = {}
    if type(c) == "string" and c ~= "" then
      local f = load("return " .. c, "=args", "t", {})
      args = f and f() or {}
    end
    return table.pack(I(a, b, table.unpack(args, 1, args.n or #args)))
  end
  error("unknown op", 0)
end

local gpu, scr = C.list("gpu")(), C.list("screen")()
local served = 0
local function status()
  if not (gpu and scr) then return end
  pcall(I, gpu, "bind", scr)
  pcall(I, gpu, "set", 1, 1, string.format("Claude worker %s  port %d  requests %d  free %d KB   ",
    ee and I(ee, "getLabel") or "?", PORT, served, math.floor(P.freeMemory() / 1024)))
end
status()

while true do
  local ev, _, from, port, _, magic, tok, id, op, a, b, c = P.pullSignal()
  if ev == "modem_message" and port == PORT and magic == "CLW" and tok == token then
    local ok, res = pcall(handle, op, a, b, c)
    local s = ok and ser(res) or tostring(res)
    local total = math.max(1, math.ceil(#s / 6000))
    for seq = 1, total do
      I(modem, "send", from, PORT, "CLR", id, seq, total, ok, s:sub(seq * 6000 - 5999, seq * 6000))
    end
    served = served + 1
    status()
  end
end
