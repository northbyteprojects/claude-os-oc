-- Workers: other computers running worker.lua (EEPROM firmware) that lend their components
-- to Claude OS over a network card. Their components appear in the tools as
-- "<worker id>/<component address>" (worker id = first 8 characters of its network card).
--
-- Why workers: a computer can only use 16 components (tier 3 CPU; 64 on a tier 3 server
-- with component buses), so a big base needs several. Relays (or the rack's thin
-- "network-only" lines) pass network messages without sharing components, so every
-- worker keeps its own machines and the limits never add up.
--
-- Protocol (port 4711): hub -> worker "CLW", token, id, op, a, b, c; worker -> hub
-- "CLR", id, seq, total, ok, chunk. Replies are Lua literals, read here by a strict
-- data-only parser (never load()), so a forged reply cannot run code.
local net = { PORT = 4711, workers = {}, scanned = 0 }
local pending, nextId = {}, 1

local function modem() return component.list("modem")() end
function net.available() return modem() ~= nil end

function net.init(token)
  net.token = token
  local m = modem()
  if m then pcall(component.invoke, m, "open", net.PORT) end
end

-------------------------------------------------------------------- serialisation
-- Lua literal writer (for invoke arguments)
local function ser(v, d)
  local t = type(v)
  if t == "string" then return string.format("%q", v) end
  if t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then return "0" end
    return string.format(v % 1 == 0 and v > -2 ^ 53 and v < 2 ^ 53 and "%.0f" or "%.17g", v)
  end
  if t == "boolean" or t == "nil" then return tostring(v) end
  if t ~= "table" or (d or 0) > 8 then return string.format("%q", tostring(v)) end
  local out = {}
  for k, x in pairs(v) do out[#out + 1] = "[" .. ser(k, 9) .. "]=" .. ser(x, (d or 0) + 1) end
  return "{" .. table.concat(out, ",") .. "}"
end
net.ser = ser

-- Strict parser for what worker.lua's ser() writes: %q strings, numbers, true/false/nil,
-- 0/0 and tables of [key]=value pairs. Anything else is an error. No patterns on the
-- (possibly long) input: byte scanning and plain finds only.
function net.parse(s)
  local i, n = 1, #s
  local value
  local function ws() while i <= n and s:byte(i) <= 32 do i = i + 1 end end
  local function fail(what) error("bad reply (" .. what .. " at " .. i .. ")", 0) end
  local function str()
    i = i + 1 -- opening quote
    local out = {}
    while true do
      local q = s:find('"', i, true)
      local b = s:find("\\", i, true)
      if not q then fail("unterminated string") end
      if b and b < q then
        out[#out + 1] = s:sub(i, b - 1)
        local c = s:sub(b + 1, b + 1)
        if c == "n" then out[#out + 1] = "\n"; i = b + 2
        elseif c == "\n" then out[#out + 1] = "\n"; i = b + 2
        elseif c == "r" then out[#out + 1] = "\r"; i = b + 2
        elseif c == "t" then out[#out + 1] = "\t"; i = b + 2
        elseif c == "\\" or c == '"' or c == "'" then out[#out + 1] = c; i = b + 2
        elseif c:match("%d") then
          local j = b + 1
          while j <= b + 3 and s:sub(j, j):match("%d") do j = j + 1 end
          out[#out + 1] = string.char(tonumber(s:sub(b + 1, j - 1)) % 256)
          i = j
        else fail("escape") end
      else
        out[#out + 1] = s:sub(i, q - 1)
        i = q + 1
        return table.concat(out)
      end
    end
  end
  function value()
    ws()
    local c = s:sub(i, i)
    if c == '"' then return str() end
    if c == "{" then
      i = i + 1
      local t = {}
      ws()
      if s:sub(i, i) == "}" then i = i + 1; return t end
      while true do
        ws()
        if s:sub(i, i) ~= "[" then fail("expected [") end
        i = i + 1
        local k = value()
        ws()
        if s:sub(i, i + 1) ~= "]=" then fail("expected ]=") end
        i = i + 2
        local v = value()
        if k ~= nil then t[k] = v end
        ws()
        local d = s:sub(i, i)
        i = i + 1
        if d == "}" then return t end
        if d ~= "," then fail("expected , or }") end
      end
    end
    if s:sub(i, i + 3) == "true" then i = i + 4; return true end
    if s:sub(i, i + 4) == "false" then i = i + 5; return false end
    if s:sub(i, i + 2) == "nil" then i = i + 3; return nil end
    if s:sub(i, i + 2) == "0/0" then i = i + 3; return 0 end
    local j = i
    while j <= n and s:sub(j, j):match("[%d%.eE%+%-]") do j = j + 1 end
    local num = tonumber(s:sub(i, j - 1))
    if not num then fail("value") end
    i = j
    return num
  end
  local v = value()
  ws()
  if i <= n then fail("trailing data") end
  return v
end

-------------------------------------------------------------------- messages
-- Called by the app for every modem_message signal.
function net.handle(sig)
  if sig[1] ~= "modem_message" or sig[4] ~= net.PORT or sig[6] ~= "CLR" then return false end
  local from, id, seq, total, ok, chunk = sig[3], sig[7], sig[8], sig[9], sig[10], sig[11]
  local p = pending[id]
  if not p then return true end
  if p.to and p.to ~= from then return true end -- only the asked worker may answer
  local r = p.replies[from]
  if not r then r = { parts = {}, got = 0 }; p.replies[from] = r end
  if type(seq) == "number" and not r.parts[seq] and type(chunk) == "string" then
    r.parts[seq], r.got, r.total, r.ok = chunk, r.got + 1, total, ok
  end
  return true
end

local function send(to, op, a, b, c)
  local m = modem()
  if not m then return nil, "no network card in this computer" end
  local id = nextId
  nextId = nextId + 1
  pending[id] = { to = to, replies = {} }
  local ok, err
  if to then ok, err = pcall(component.invoke, m, "send", to, net.PORT, "CLW", net.token, id, op, a, b, c)
  else ok, err = pcall(component.invoke, m, "broadcast", net.PORT, "CLW", net.token, id, op, a, b, c) end
  if not ok then pending[id] = nil; return nil, tostring(err) end
  return id
end

local function decode(r)
  local s = table.concat(r.parts, "", 1, r.total)
  if not r.ok then return nil, s end
  local ok, v = pcall(net.parse, s)
  if not ok then return nil, v end
  return true, v
end

-- One request to one worker (inside a task: wait yields to the app).
function net.request(to, op, a, b, c, wait, timeout)
  local id, err = send(to, op, a, b, c)
  if not id then return nil, err end
  local deadline = computer.uptime() + (timeout or 5)
  while computer.uptime() < deadline do
    local r = pending[id].replies[to]
    if r and r.total and r.got >= r.total then
      pending[id] = nil
      return decode(r)
    end
    wait(0.05)
  end
  pending[id] = nil
  return nil, "worker " .. to:sub(1, 8) .. " did not answer"
end

-- Asks every worker on the network to say hello; refreshes net.workers.
function net.discover(wait, timeout)
  local id, err = send(nil, "hello")
  if not id then return nil, err end
  local deadline = computer.uptime() + (timeout or 2)
  while computer.uptime() < deadline do wait(0.1) end
  local found = {}
  for from, r in pairs(pending[id].replies) do
    if r.total and r.got >= r.total then
      local ok, v = decode(r)
      if ok and type(v) == "table" then
        found[#found + 1] = { addr = from, id = from:sub(1, 8), name = tostring(v.name or "worker"),
          n = tonumber(v.n) or 0, mem = tonumber(v.mem) or 0 }
      end
    end
  end
  pending[id] = nil
  table.sort(found, function(x, y) return x.name < y.name end)
  net.workers, net.scanned = found, computer.uptime()
  for _, w in ipairs(found) do w.comps = nil end
  kernel.log("I", "workers found=" .. #found)
  return found
end

function net.ensure(wait)
  if net.available() and computer.uptime() - net.scanned > 60 then net.discover(wait) end
  return net.workers
end

function net.worker(prefix)
  for _, w in ipairs(net.workers) do
    if w.addr:sub(1, #prefix) == prefix then return w end
  end
end

-- A worker's component list (cached until the next discovery).
function net.components(w, wait)
  if w.comps then return w.comps end
  local ok, v = net.request(w.addr, "list", nil, nil, nil, wait)
  if not ok then return nil, v end
  local list = {}
  for _, e in ipairs(v) do
    if type(e) == "table" and type(e[1]) == "string" then list[#list + 1] = { addr = e[1], type = tostring(e[2]) } end
  end
  table.sort(list, function(x, y) return x.type < y.type end)
  w.comps = list
  return list
end

-- "<worker id>/<component prefix>" -> worker, component address, type
function net.resolve(addr, wait)
  local wp, cp = addr:match("^(%x+)/(.*)$")
  if not wp then return nil, "not a remote address" end
  net.ensure(wait)
  local w = net.worker(wp)
  if not w then return nil, "no worker " .. wp .. " (try /workers)" end
  local list, err = net.components(w, wait)
  if not list then return nil, err end
  local found
  for _, c in ipairs(list) do
    if c.addr:sub(1, #cp) == cp then
      if found then return nil, "component prefix " .. cp .. " is not unique on worker " .. w.id end
      found = c
    end
  end
  if not found then w.comps = nil; return nil, "no component " .. cp .. " on worker " .. w.id end
  return w, found.addr, found.type
end

function net.invoke(w, addr, method, args, wait)
  local ok, v = net.request(w.addr, "invoke", addr, method, ser(args or {}), wait, 10)
  if not ok then return nil, v end
  return true, v
end

return net
