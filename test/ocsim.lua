-- A small OpenComputers machine simulator for headless tests (load after strict.lua).
-- Provides the globals a BIOS sees (component, computer) with fake components that follow
-- the behaviour read from OpenComputers 1.12.71: GPU with VRAM buffers and bitblt, file
-- systems backed by host folders (read returns at most 2048 bytes), EEPROM (4096 bytes),
-- internet card (request handle: finishConnect false until ready, errors on HTTP >= 400,
-- read "" while waiting and nil at the end, 2048-byte reads), keyboard, data card (fake
-- crypto), plus a virtual clock. A test "driver" is called whenever the machine would wait
-- for a signal: it looks at the screen and pushes events.
local sim = { clock = 0, queue = {}, comps = {}, requests = {}, log = {}, steps = 0 }
_G.sim = sim

local function uuid(n) return string.format("%08x-0000-4000-8000-%012x", n, n) end
local nextId = 1
local function add(ctype, methods, direct)
  local a = uuid(nextId); nextId = nextId + 1
  sim.comps[a] = { type = ctype, m = methods, direct = direct or {} }
  return a
end
sim.add = add

-------------------------------------------------------------------- component API
local function tick() sim.clock = sim.clock + 0.05 end
component = {}
function component.list(filter, exact)
  local t = {}
  for a, c in pairs(sim.comps) do
    if not filter or (exact and c.type == filter) or (not exact and c.type:find(filter, 1, true)) then t[a] = c.type end
  end
  local key
  return setmetatable(t, { __call = function() key = next(t, key); if key then return key, t[key] end end })
end
function component.type(a) local c = sim.comps[a]; return c and c.type end
function component.slot(a) return -1 end
function component.invoke(a, method, ...)
  local c = sim.comps[a]
  if not c then error("no such component", 2) end
  local f = c.m[method]
  if not f then error("no such method", 2) end
  if not c.direct[method] then tick() end
  return f(...)
end
function component.methods(a)
  local c = sim.comps[a]
  local t = {}
  for k in pairs(c.m) do t[k] = c.direct[k] or false end
  return t
end
function component.doc(a, m) return "function() -- " .. m end
function component.fields() return {} end
function component.proxy(a)
  local c = sim.comps[a]
  if not c then return nil, "no such component" end
  local p = { address = a, type = c.type }
  for k in pairs(c.m) do p[k] = function(...) return component.invoke(a, k, ...) end end
  return p
end

-------------------------------------------------------------------- computer API
local bootData = ""
computer = {}
function computer.address() return sim.computerAddr end
function computer.tmpAddress() return sim.tmpAddr end
function computer.totalMemory() return 2 * 1024 * 1024 end
function computer.freeMemory() return math.max(0, 2 * 1024 * 1024 - math.floor((T.gc("count") - (sim.memBase or 0)) * 1024)) end
function computer.uptime() return sim.clock end
function computer.realTime() return sim.clock end
function computer.energy() return 10000 end
function computer.maxEnergy() return 10000 end
function computer.beep() end
-- machine.lua: getBootAddress = computer.getBootAddress (nil: ComputerAPI has none), and
-- setBootAddress = spcall(nil) (raises). A BIOS has to define both, as the stock one does.
local function noBoot() error("attempt to call a nil value", 2) end
computer.getBootAddress, computer.setBootAddress = nil, noBoot
function computer.pushSignal(...) sim.push(...) end
-- like the real machine, shutdown is a yield to the host (sim.boot runs the BIOS as a coroutine)
function computer.shutdown(reboot) coroutine.yield({ shutdown = true, reboot = reboot }); error("resumed after shutdown") end
function computer.pullSignal(timeout)
  sim.steps = sim.steps + 1
  if sim.steps > (sim.maxSteps or 30000) then coroutine.yield({ stuck = true }) end
  if #sim.queue == 0 and sim.driver then sim.driver(sim) end
  local ev = sim.queue[1]
  if ev and ev.at <= sim.clock then
    table.remove(sim.queue, 1)
    return table.unpack(ev, 1, ev.n)
  end
  local wait = timeout or math.huge
  if ev then wait = math.min(wait, ev.at - sim.clock) end
  if wait == math.huge then wait = 1 end
  sim.clock = sim.clock + math.max(wait, 0.05)
  return nil
end
function sim.push(...)
  local e = table.pack(...)
  e.at = sim.clock
  sim.queue[#sim.queue + 1] = e
end
function sim.type(text) -- key_down per character (ASCII)
  for i = 1, #text do
    local b = text:byte(i)
    sim.push("key_down", sim.kbAddr, b, b == 13 and 28 or 0, "player")
  end
end
function sim.key(code, ch, mods)
  if code == 1 then return end -- like OpenComputers: Esc closes the screen window and never reaches the computer
  for _, m in ipairs(mods or {}) do sim.push("key_down", sim.kbAddr, 0, m, "player") end
  sim.push("key_down", sim.kbAddr, ch or 0, code, "player")
  for _, m in ipairs(mods or {}) do sim.push("key_up", sim.kbAddr, 0, m, "player") end
end
function sim.paste(text)
  local i = 1
  while i <= #text do -- one clipboard signal per line, separators kept (Keyboard.scala)
    local j = text:find("\n", i, true) or #text
    sim.push("clipboard", sim.kbAddr, text:sub(i, j), "player")
    i = j + 1
  end
end

-------------------------------------------------------------------- GPU + screen
local W, H = 160, 50
local function newBuf(w, h)
  local b = { w = w, h = h, ch = {}, fg = {}, bg = {} }
  for y = 1, h do
    b.ch[y], b.fg[y], b.bg[y] = {}, {}, {}
    for x = 1, w do b.ch[y][x] = " "; b.fg[y][x] = 0xFFFFFF; b.bg[y][x] = 0 end
  end
  return b
end
local screen = newBuf(W, H)
sim.screen = screen
local bufs, active, fgc, bgc = {}, 0, 0xFFFFFF, 0
local function cur() return active == 0 and screen or bufs[active] end
local function chars(s)
  local out = {}
  local n = unicode.len(s)
  for i = 1, n do out[i] = unicode.sub(s, i, i) end
  return out
end
local gpu = {}
function gpu.bind() return true end
function gpu.getScreen() return sim.screenAddr end
function gpu.maxResolution() return 160, 50 end
function gpu.getResolution() return W, H end
function gpu.setResolution(w, h)
  if w == W and h == H then return false end
  W, H = w, h
  screen = newBuf(W, H); sim.screen = screen
  sim.push("screen_resized", sim.screenAddr, W, H)
  return true
end
function gpu.getViewport() return W, H end
function gpu.maxResolutionReset() W, H = 160, 50; screen = newBuf(W, H); sim.screen = screen end
function gpu.getDepth() return 8 end
function gpu.maxDepth() return 8 end
function gpu.setDepth() return 8 end
function gpu.setForeground(c) local o = fgc; fgc = c; return o end
function gpu.setBackground(c) local o = bgc; bgc = c; return o end
function gpu.getForeground() return fgc end
function gpu.getBackground() return bgc end
function gpu.setPaletteColor(i, c) return 0 end
function gpu.getPaletteColor() return 0 end
function gpu.set(x, y, s)
  local b = cur()
  if y < 1 or y > b.h then return true end
  for _, ch in ipairs(chars(s)) do
    if x >= 1 and x <= b.w then b.ch[y][x] = ch; b.fg[y][x] = fgc; b.bg[y][x] = bgc end
    x = x + (unicode.wlen(ch) == 2 and 2 or 1)
  end
  return true
end
function gpu.fill(x, y, w, h, ch)
  local b = cur()
  for yy = math.max(1, y), math.min(b.h, y + h - 1) do
    for xx = math.max(1, x), math.min(b.w, x + w - 1) do
      b.ch[yy][xx] = ch; b.fg[yy][xx] = fgc; b.bg[yy][xx] = bgc
    end
  end
  return true
end
function gpu.get(x, y) local b = cur(); return b.ch[y][x], b.fg[y][x], b.bg[y][x] end
function gpu.copy() return true end
function gpu.allocateBuffer(w, h)
  w, h = w or 160, h or 50
  local id = #bufs + 1
  bufs[id] = newBuf(w, h)
  return id
end
function gpu.setActiveBuffer(i) active = i; return i end
function gpu.getActiveBuffer() return active end
function gpu.freeBuffer(i) bufs[i] = nil; if active == i then active = 0 end; return true end
function gpu.freeAllBuffers() bufs = {}; active = 0 end
function gpu.buffers() local t = {}; for i in pairs(bufs) do t[#t + 1] = i end; table.sort(t); return t end
function gpu.totalMemory() return 160 * 50 * 3 end
function gpu.bitblt(dst, col, row, w, h, src, fc, fr)
  local d = dst == 0 and screen or bufs[dst]
  local s = (src or active) == 0 and screen or bufs[src or active]
  col, row, fc, fr = col or 1, row or 1, fc or 1, fr or 1
  w, h = w or d.w, h or d.h
  for y = 0, h - 1 do
    for x = 0, w - 1 do
      local sy, sx, dy, dx = fr + y, fc + x, row + y, col + x
      if s.ch[sy] and s.ch[sy][sx] and d.ch[dy] and d.ch[dy][dx] then
        d.ch[dy][dx] = s.ch[sy][sx]; d.fg[dy][dx] = s.fg[sy][sx]; d.bg[dy][dx] = s.bg[sy][sx]
      end
    end
  end
  sim.frames = (sim.frames or 0) + 1
  return true
end
local gdirect = {}
for k in pairs(gpu) do gdirect[k] = true end

function sim.screenText()
  local out = {}
  for y = 1, H do out[y] = table.concat(screen.ch[y]) end
  return table.concat(out, "\n")
end
function sim.sees(text) return sim.screenText():find(text, 1, true) ~= nil end
function sim.find(text) -- x, y of the first occurrence on screen
  for y = 1, H do
    local row = table.concat(screen.ch[y])
    local b = row:find(text, 1, true)
    if b then return unicode.len(row:sub(1, b - 1)) + 1, y end
  end
end

-------------------------------------------------------------------- filesystem
local function fsComp(root, label, cap)
  host.mkdir(root)
  local handles, nh = {}, 0
  local function p(path) return root .. "/" .. tostring(path):gsub("^/+", "") end
  local m = {}
  function m.exists(path) return host.exists(p(path)) end
  function m.isDirectory(path) return host.isdir(p(path)) end
  function m.size(path) return host.size(p(path)) end
  function m.lastModified() return 0 end
  function m.list(path)
    if not host.isdir(p(path)) then return nil, "no such directory" end
    return host.list(p(path))
  end
  function m.makeDirectory(path) return host.mkdir(p(path)) end
  function m.remove(path)
    local full = p(path)
    local function rm(f)
      if host.isdir(f) then for _, n in ipairs(host.list(f)) do rm(f .. "/" .. n:gsub("/$", "")) end end
      return host.remove(f)
    end
    return rm(full)
  end
  function m.rename(a, b) return host.rename(p(a), p(b)) end
  function m.open(path, mode)
    mode = mode or "r"
    local full = p(path)
    if mode:sub(1, 1) == "r" then
      local data = host.read(full)
      if not data then return nil, path end
      nh = nh + 1; handles[nh] = { data = data, pos = 1 }
    else
      if mode:sub(1, 1) == "w" then host.write(full, "") end
      nh = nh + 1; handles[nh] = { path = full }
    end
    return nh
  end
  function m.seek(h, whence, off)
    local f = handles[h]
    if not f or not f.data then return nil, "bad file descriptor" end
    local base = whence == "cur" and f.pos - 1 or whence == "end" and #f.data or 0
    f.pos = math.max(0, base + (off or 0)) + 1
    return f.pos - 1
  end
  function m.read(h, n)
    local f = handles[h]
    if f.pos > #f.data then return nil end
    n = math.min(n or 2048, 2048)
    local s = f.data:sub(f.pos, f.pos + n - 1)
    f.pos = f.pos + #s
    return s
  end
  local function used(dir)
    local n = 0
    for _, e in ipairs(host.list(dir) or {}) do
      if e:sub(-1) == "/" then n = n + used(dir .. "/" .. e:sub(1, -2)) else n = n + (host.size(dir .. "/" .. e) or 0) end
    end
    return n
  end
  function m.write(h, s)
    if cap and used(root) + #s > cap then return nil, "not enough space" end
    host.append(handles[h].path, s); return true
  end
  function m.close(h) handles[h] = nil end
  function m.getLabel() return label end
  function m.setLabel(l) label = l; return l end
  function m.spaceUsed() return cap and used(root) or 0 end
  function m.spaceTotal() return cap or 4 * 1024 * 1024 end
  function m.isReadOnly() return false end
  local direct = { exists = true, isDirectory = true, size = true, list = true, read = true, open = true, close = true, getLabel = true }
  return m, direct
end
sim.fsComp = fsComp

-------------------------------------------------------------------- internet
-- sim.http(url, body, headers, method) -> { code=, headers=, chunks={...} } (set by tests)
local function internet()
  local m = {}
  function m.isHttpEnabled() return true end
  function m.isTcpEnabled() return false end
  function m.request(url, body, headers, method)
    local req = { url = url, body = body, headers = headers or {}, method = method }
    sim.requests[#sim.requests + 1] = req
    if body then
      for i = 1, #body, 400 do if body:sub(i, i + 399):find("[\128-\255]") then req.nonascii = true end end
    end
    local res = sim.http(url, body, headers, method) or { code = 404, chunks = {} }
    local polls, idx, closed = res.connectPolls or 2, 1, false
    local h = {}
    function h.finishConnect()
      tick()
      if closed then error("connection lost") end
      if polls > 0 then polls = polls - 1; return false end
      if res.netError then error(res.netError) end
      if res.code >= 400 then error("Server returned HTTP response code: " .. res.code .. " for URL: " .. url) end
      return true
    end
    function h.response()
      if polls > 0 then return nil end
      return res.code, res.message or "OK", res.headers or {}
    end
    function h.read(n)
      tick()
      if closed then error("connection lost") end
      if polls > 0 then return "" end
      local ch = res.chunks[idx]
      if ch == nil then return nil end
      if ch == "" or ch == false then idx = idx + 1; return "" end -- simulated wait
      n = math.min(n or 2048, 2048)
      if #ch > n then res.chunks[idx] = ch:sub(n + 1); return ch:sub(1, n) end
      idx = idx + 1
      return ch
    end
    function h.close() closed = true end
    return h
  end
  return m, { isHttpEnabled = true, request = false }
end

-------------------------------------------------------------------- data card (fake crypto)
local function datacard()
  local m = {}
  function m.sha256(s)
    local h = {}
    for i = 1, 32 do
      local acc = i * 131
      for j = 1, #s do acc = (acc * 31 + s:byte(j) + j * i) % 251 end
      h[i] = string.char(acc)
    end
    return table.concat(h)
  end
  local function xor(data, key, iv)
    local out = {}
    for i = 1, #data do
      local k = key:byte((i - 1) % #key + 1) + iv:byte((i - 1) % #iv + 1)
      out[i] = string.char((data:byte(i) + k) % 256)
    end
    return table.concat(out)
  end
  function m.encrypt(d, k, iv) return "E" .. xor(d, k, iv) end
  function m.decrypt(d, k, iv)
    local out = {}
    d = d:sub(2)
    for i = 1, #d do
      local kk = k:byte((i - 1) % #k + 1) + iv:byte((i - 1) % #iv + 1)
      out[i] = string.char((d:byte(i) - kk) % 256)
    end
    return table.concat(out)
  end
  function m.random(n) local t = {}; for i = 1, n do t[i] = string.char(math.random(0, 255)) end; return table.concat(t) end
  -- tier 3: real SHA-256 and ECDSA verification through the test runner's Java
  if sim.dataTier3 then
    -- As seen in game (1.12.71-GTNH): sha256 returns nothing for inputs over the card's 8 KB
    -- soft limit. Claude OS must not rely on it for files.
    function m.sha256(s)
      if #s > 8192 then return nil end
      return host.sha256(s)
    end
    function m.deserializeKey(data, kind) return { kind = kind, der = data } end
    -- like the card when the network is short of energy: nil, "not enough energy"
    function m.ecdsa(data, key, sig)
      if (sim.dataNoEnergy or 0) > 0 then sim.dataNoEnergy = sim.dataNoEnergy - 1; return nil, "not enough energy" end
      return host.ecdsaVerify(data, key.der, sig)
    end
  end
  return m
end

-------------------------------------------------------------------- network
-- Network cards: messages limited like OpenComputers (port + at most 8 parts, 8192 bytes).
-- Workers are separate small machines (own components, own signal queue) running their
-- EEPROM code as a coroutine; a message to one wakes it until it waits again.
local function checkPacket(...)
  local parts = table.pack(...)
  if parts.n > 8 then error("packet has too many parts", 3) end
  local size = 0
  for i = 1, parts.n do
    local v = parts[i]
    size = size + (type(v) == "string" and #v or 8) + 2
  end
  if size > 8192 then error("packet too big (" .. size .. " bytes)", 3) end
end

local function deliver(toAddr, fromAddr, port, ...)
  if toAddr == sim.modemAddr then
    if sim.hubOpen and sim.hubOpen[port] then sim.push("modem_message", sim.modemAddr, fromAddr, port, 0, ...) end
    return
  end
  for _, w in ipairs(sim.workers or {}) do
    if w.modem == toAddr or toAddr == nil then w.receive(fromAddr, port, ...) end
  end
end

local function modemComp(selfAddr, opened)
  local m = {}
  function m.open(port) opened[port] = true; return true end
  function m.close(port) opened[port] = nil; return true end
  function m.isOpen(port) return opened[port] == true end
  function m.isWireless() return false end
  function m.maxPacketSize() return 8192 end
  function m.send(to, port, ...) checkPacket(...); sim.netSent = (sim.netSent or 0) + 1; deliver(to, selfAddr, port, ...); return true end
  function m.broadcast(port, ...) checkPacket(...); sim.netSent = (sim.netSent or 0) + 1
    if selfAddr == sim.modemAddr then deliver(nil, selfAddr, port, ...) else deliver(sim.modemAddr, selfAddr, port, ...) end
    return true
  end
  return m
end

-- opts: code (EEPROM source), label, comps = { {type=, methods={...}}, ... }
function sim.addWorker(opts)
  local w = { queue = {}, comps = {}, opened = {} }
  local n = 0
  local function wadd(t, methods)
    n = n + 1
    local a = string.format("%08x-1111-4000-8000-%012x", 0x77000000 + #(sim.workers or {}) * 256 + n, n)
    w.comps[a] = { type = t, m = methods }
    return a
  end
  w.modem = wadd("modem", modemComp(nil, w.opened))
  w.comps[w.modem].m = modemComp(w.modem, w.opened)
  wadd("eeprom", { getLabel = function() return opts.label end, getData = function() return "" end,
    set = function() error("must not be written") end, setData = function() error("must not be written") end })
  for _, c in ipairs(opts.comps or {}) do c.addr = wadd(c.type, c.methods) end
  local wc = {}
  function wc.list(filter)
    local t = {}
    for a, c in pairs(w.comps) do if not filter or c.type:find(filter, 1, true) then t[a] = c.type end end
    local key
    return setmetatable(t, { __call = function() key = next(t, key); if key then return key, t[key] end end })
  end
  function wc.type(a) return w.comps[a] and w.comps[a].type end
  function wc.invoke(a, m, ...)
    local c = w.comps[a]
    if not c then error("no such component", 2) end
    if not c.m[m] then error("no such method", 2) end
    return c.m[m](...)
  end
  function wc.methods(a) local t = {}; for k in pairs(w.comps[a].m) do t[k] = false end; return t end
  function wc.doc(a, m) return "function() -- " .. m end
  local wcomp = { freeMemory = function() return 900000 end, uptime = function() return sim.clock end,
    pullSignal = function() return coroutine.yield() end }
  local env = { component = wc, computer = wcomp, string = string, table = table, math = math, pairs = pairs,
    ipairs = ipairs, type = type, tostring = tostring, tonumber = tonumber, pcall = pcall, error = error,
    select = select, next = next, setmetatable = setmetatable,
    load = function(src, name, mode, e) return load(src, name, mode, e) end }
  local f = assert(load(opts.code, "=worker", "t", env))
  w.co = coroutine.create(f)
  local function run(...)
    local ok, err = coroutine.resume(w.co, ...)
    if not ok then w.dead = tostring(err) end
  end
  run()
  function w.receive(from, port, ...)
    if w.dead or not w.opened[port] then return end
    w.requests = (w.requests or 0) + 1
    run("modem_message", w.modem, from, port, 0, ...)
  end
  sim.workers = sim.workers or {}
  sim.workers[#sim.workers + 1] = w
  return w
end

-------------------------------------------------------------------- tape drive
local function tapeDrive(size)
  local parts, pos, label = {}, 0, ""
  local CH = 4096
  local function getByte(i) -- 0-based
    local c = parts[math.floor(i / CH)]
    if not c then return "\0" end
    local k = i % CH + 1
    return c:sub(k, k)
  end
  local m = {}
  function m.isReady() return true end
  function m.getSize() return size end
  function m.getPosition() return pos end
  function m.isEnd() return pos >= size end
  function m.getLabel() return label end
  function m.setLabel(l) label = l; return l end
  function m.seek(n) local old = pos; pos = math.max(0, math.min(size, pos + n)); return pos - old end
  function m.read(n)
    n = math.min(n or 1, size - pos)
    local out = {}
    for i = 0, n - 1 do out[#out + 1] = getByte(pos + i) end
    pos = pos + n
    return table.concat(out)
  end
  function m.write(s)
    if type(s) == "number" then s = string.char(s % 256) end
    for i = 1, #s do
      local at = pos + i - 1
      if at >= size then break end
      local ci = math.floor(at / CH)
      local c = parts[ci] or string.rep("\0", CH)
      local k = at % CH + 1
      parts[ci] = c:sub(1, k - 1) .. s:sub(i, i) .. c:sub(k + 1)
    end
    pos = math.min(size, pos + #s)
  end
  -- test control (not a component method): put another cassette in the drive; returns the old one
  sim.tapeSwap = function(cassette)
    local old = { parts = parts, label = label }
    cassette = cassette or {}
    parts, label, pos = cassette.parts or {}, cassette.label or "", 0
    return old
  end
  return m, { isReady = true, getSize = true, getPosition = true, isEnd = true }
end

-------------------------------------------------------------------- machine setup
-- opts: root (host folder for drives), eeprom (code), bootFiles (map path->content)
function sim.setup(opts)
  sim.comps, sim.queue, sim.requests, sim.clock, sim.steps = {}, {}, {}, 0, 0
  computer.getBootAddress, computer.setBootAddress = nil, noBoot -- undo the last BIOS
  T.gc()
  sim.memBase = T.gc("count")
  nextId = 1
  bufs, active = {}, 0
  sim.computerAddr = add("computer", { beep = function() end })
  sim.screenAddr = add("screen", { getKeyboards = function() return { sim.kbAddr } end, isOn = function() return true end,
    getAspectRatio = function() return sim.blocksW or 8, sim.blocksH or 6 end })
  gpu.maxResolutionReset()
  sim.kbAddr = add("keyboard", {})
  sim.gpuAddr = add("gpu", gpu, gdirect)
  local eepromCode = opts.eeprom or ""
  sim.eepromData = opts.eepromData or ""
  sim.eepromAddr = add("eeprom", {
    get = function() return eepromCode end,
    set = function(c) if #c > 4096 then error("not enough space") end; eepromCode = c; sim.eepromCode = c end,
    getSize = function() return 4096 end, getDataSize = function() return 256 end,
    getData = function() return sim.eepromData end, setData = function(d) sim.eepromData = d end,
    getLabel = function() return "EEPROM" end, setLabel = function(l) sim.eepromLabel = l; return l end,
  }, { get = true, getSize = true, getData = true })
  sim.eepromCode = eepromCode
  local m, d = fsComp(opts.root .. "/hdd", "hdd")
  sim.hddAddr = add("filesystem", m, d)
  local tm, td = fsComp(opts.root .. "/tmp", "tmpfs")
  sim.tmpAddr = add("filesystem", tm, td)
  if opts.tape then
    local tm2, td2 = tapeDrive(opts.tape)
    sim.tapeAddr = add("tape_drive", tm2, td2)
  end
  -- opts.raids = { capacity, ... }: drives labeled "raid"; opts.tapes = { size, ... }: more tape drives
  sim.raidAddrs, sim.tapeAddrs = {}, {}
  for i, cap in ipairs(opts.raids or {}) do
    local rm, rd = fsComp(opts.root .. "/raid" .. i, "raid", cap)
    sim.raidAddrs[i] = add("filesystem", rm, rd)
  end
  for i, size in ipairs(opts.tapes or {}) do
    local tm3, td3 = tapeDrive(size)
    sim.tapeAddrs[i] = add("tape_drive", tm3, td3)
  end
  if opts.drive2 then
    local dm, dd = fsComp(opts.root .. "/drive2", "spare")
    sim.drive2Addr = add("filesystem", dm, dd)
    host.write(opts.root .. "/drive2/readme.txt", "second drive")
  end
  local im, id = internet()
  sim.netAddr = add("internet", im, id)
  if opts.data ~= false then sim.dataAddr = add("data", datacard()) end
  sim.workers, sim.hubOpen, sim.modemAddr = {}, nil, nil
  if opts.modem then
    sim.hubOpen = {}
    sim.modemAddr = add("modem", {})
    sim.comps[sim.modemAddr].m = modemComp(sim.modemAddr, sim.hubOpen)
  end
  for _, mach in ipairs(opts.machines or {}) do add(mach.type, mach.methods) end
  if opts.chatbox then
    sim.chat = {}
    add("chat_box", { say = function(t) sim.chat[#sim.chat + 1] = t; return true end })
  end
end

-- Boots the EEPROM code like machine.lua does. Returns "shutdown"/"reboot"/"stuck" or an error.
function sim.boot()
  local code = component.invoke(sim.eepromAddr, "get")
  local f, err = load(code, "=bios")
  if not f then return "bios load error: " .. tostring(err) end
  local co = coroutine.create(f)
  local ok, e = coroutine.resume(co)
  if not ok then return "error: " .. tostring(e) .. "\n" .. debug.traceback(co) end
  if coroutine.status(co) == "dead" then return "halted" end
  if type(e) == "table" then
    if e.shutdown then return e.reboot and "reboot" or "shutdown" end
    if e.stuck then return "stuck" end
  end
  return "yielded " .. tostring(e)
end

return sim
