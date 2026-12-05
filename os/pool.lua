-- pool.lua: storage pools over many drives or many cassette tapes, part of Claude OS.
-- (First written by Claude inside Claude OS as /home/lib/pool.lua, then made a module.)
--
--   local pool  = require("pool")      -- also in /run programs
--   local disks = pool.disks()         -- drives labeled "raid" plus drives added with /pool add
--   local tapes = pool.tapes()         -- Claude-formatted tapes (/tape format)
--
-- The two pools are separate because the media behave very differently (measured in game):
--   drive : seek is free, a read returns at most 2 KB (~4 ms per call, ~490 KB/s); writes ~10 MB/s.
--           Best for many small random reads.
--   tape  : every seek/read/write takes one tick (0.05 s) however far or big (4 MB in one read).
--           Writes only append. Best for big blocks read in one go, and write-once data.
--
-- A file is cut into chunks (512 KB on drives, 2 MB on tapes) that can sit on different members,
-- so one file can be bigger than any member. A new file starts on the member with the most free
-- space and stays there while it fits, so files spread over the members but each file touches as
-- few members as possible. Everything sits in a "pool/" folder on each member ("m/" = one small
-- manifest per file, "c/" = chunks); nothing else on the members is touched.
-- Drives are known by their address (it stays with the drive or Raid), tapes by the id Claude OS
-- gives each formatted tape (it stays with the tape when it moves to another drive).
--
-- Membership is kept in /claude/data/pool.json: { disk = { add = {id=true}, exclude = {id=true} },
-- tape = { exclude = {id=true} } }. /pool add and /pool remove change it; remove first moves the
-- member's data onto the others (Pool:drain).
--
-- API (failures return nil, "reason"):
--   p:write(name, data)          p:read(name [, offset [, length]])
--   p:writer(name) -> w:write(data) ... w:close() | w:abort()      (streams files bigger than RAM)
--   p:reader(name [, {block=, cache=}]) -> r:read(offset, length), r:size()   (block cache)
--   p:exists(name)  p:size(name)  p:stat(name)  p:remove(name)  p:list([prefix])
--   p:usage()  p:compact()  p:verify()  p:clean()  p:refresh()  p:drain(id [, progress])
--   p.yield: set to a function to be called between chunks of long jobs.
-- One program at a time per pool: there is no locking.
local json = require("json")
local pool = {}

local CONFIG = "/claude/data/pool.json"
local DEFAULTS = {
  disk = { chunk = 512 * 1024, block = 4096, cache = 64 },
  tape = { chunk = 2 * 1024 * 1024, block = 1024 * 1024, cache = 3 },
}
local MARGIN = 4096 -- room kept free per chunk for directory entries / file overhead
local function kfs() return kernel.fs end

------------------------------------------------------------------ names (short strings only)
local function enc(s) -- lower-case safe file name (the host disk may ignore case)
  return (s:gsub("[^a-z0-9_%-]", function(c) return string.format("%%%02x", c:byte()) end))
end
local function dec(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end
local function hash16(s)
  local a, b = 5381, 52711
  for i = 1, #s do
    local c = s:byte(i)
    a = (a * 33 + c) % 4294967296
    b = (b * 131 + c + i) % 4294967296
  end
  return string.format("%04x%04x%04x%04x", math.floor(a / 65536), math.floor(a % 65536), math.floor(b / 65536), math.floor(b % 65536))
end
local function normName(n)
  n = tostring(n or "")
  if #n > 400 then return nil end
  n = n:gsub("\\", "/"):gsub("/+", "/"):gsub("^/", "")
  return n
end
-- manifest file name; names containing "~" were shortened (the full name is inside the manifest)
local function mfileName(name)
  local e = enc(name)
  if #e <= 48 then return e end
  return e:sub(1, 30) .. "~" .. hash16(name)
end
pool.normName, pool.mfileName = normName, mfileName

-- Manifests are short "key=value" lines; the chunk list can be long, so plain finds only
-- (patterns on strings of 500+ bytes are very slow in OpenComputers).
local function serialize(m)
  return table.concat({ "POOL1", "name=" .. enc(m.name), "size=" .. string.format("%.0f", m.size),
    "chunk=" .. m.chunk, "id=" .. m.id, "at=" .. table.concat(m.at, ",") }, "\n")
end
local function parseManifest(s)
  if type(s) ~= "string" or s:sub(1, 5) ~= "POOL1" then return nil end
  local m = { at = {} }
  local i = 1
  while i <= #s do
    local j = s:find("\n", i, true) or #s + 1
    local line = s:sub(i, j - 1)
    i = j + 1
    local eq = line:find("=", 1, true)
    if eq then
      local k, v = line:sub(1, eq - 1), line:sub(eq + 1)
      if k == "name" then m.name = dec(v)
      elseif k == "size" then m.size = tonumber(v)
      elseif k == "chunk" then m.chunk = tonumber(v)
      elseif k == "id" then m.id = v
      elseif k == "at" then
        local p = 1
        while p <= #v do
          local q = v:find(",", p, true) or #v + 1
          if q > p then m.at[#m.at + 1] = v:sub(p, q - 1) end
          p = q + 1
        end
      end
    end
  end
  if not (m.name and m.size and m.chunk and m.id) then return nil end
  return m
end

------------------------------------------------------------------ membership config
function pool.config()
  local c
  local s = kfs().read(CONFIG)
  if s then local ok, v = pcall(json.decode, s); if ok and type(v) == "table" then c = v end end
  c = c or {}
  for _, k in ipairs({ "disk", "tape" }) do
    c[k] = type(c[k]) == "table" and c[k] or {}
    c[k].add = type(c[k].add) == "table" and c[k].add or {}
    c[k].exclude = type(c[k].exclude) == "table" and c[k].exclude or {}
  end
  return c
end
local function saveConfig(c)
  local function obj(t) local o = json.object({}); for k in pairs(t) do o[k] = true end; return o end
  local out = json.object({})
  for _, k in ipairs({ "disk", "tape" }) do out[k] = json.object({ add = obj(c[k].add), exclude = obj(c[k].exclude) }) end
  return kfs().write(CONFIG, json.encode(out))
end
-- state: "add" (drives only: join though not labeled raid), "exclude", or nil (default rule)
function pool.setMember(kind, id, state)
  local c = pool.config()
  c[kind].add[id], c[kind].exclude[id] = nil, nil
  if state == "add" then c[kind].add[id] = true elseif state == "exclude" then c[kind].exclude[id] = true end
  return saveConfig(c)
end

------------------------------------------------------------------ drive member
local Disk = {}
Disk.__index = Disk

function Disk:c(method, ...)
  local ok, a, b = pcall(component.invoke, self.addr, method, ...)
  if not ok then return nil, a end
  return a, b
end
function Disk:total() return self:c("spaceTotal") or 0 end
function Disk:free() return self:total() - (self:c("spaceUsed") or 0) end
function Disk:waste() return 0 end

function Disk:put(rel, data)
  local path = "/pool/" .. rel
  if not self.made then self:c("makeDirectory", "/pool/m"); self:c("makeDirectory", "/pool/c"); self.made = true end
  local h, err = self:c("open", path, "wb")
  if not h then return nil, err or "cannot open " .. path end
  local i = 1
  while i <= #data do
    local ok, e = self:c("write", h, data:sub(i, i + 65535))
    if not ok then
      self:c("close", h); self:c("remove", path)
      return nil, e or "write failed (drive full?)"
    end
    i = i + 65536
  end
  self:c("close", h)
  return true
end

-- reads at most 2 KB per call (an OpenComputers limit), so a long range takes many calls
function Disk:get(rel, off, len)
  local h, err = self:c("open", "/pool/" .. rel, "rb")
  if not h then return nil, err or "cannot open " .. rel end
  if off and off > 0 then self:c("seek", h, "set", off) end
  local buf, got = {}, 0
  while not len or got < len do
    local s = self:c("read", h, len and math.min(len - got, 2048) or 2048)
    if not s then break end
    buf[#buf + 1] = s
    got = got + #s
  end
  self:c("close", h)
  return table.concat(buf)
end

function Disk:list(rel) return self:c("list", "/pool/" .. rel) or {} end
function Disk:remove(rel) return self:c("remove", "/pool/" .. rel) end
function Disk:size(rel) return self:c("size", "/pool/" .. rel) or 0 end
function Disk:exists(rel) return self:c("exists", "/pool/" .. rel) and true or false end
function Disk:wipe() -- removes everything the pool stored here
  for _, d in ipairs({ "m", "c" }) do
    for _, n in ipairs(self:list(d)) do self:remove(d .. "/" .. n) end
    self:remove(d)
  end
  self:c("remove", "/pool")
end

------------------------------------------------------------------ tape member (through Claude OS tapefs)
local Tape = {}
Tape.__index = Tape

local function tclean(p)
  local out = {}
  for seg in tostring(p):gmatch("[^/]+") do if seg ~= "." then out[#out + 1] = seg end end
  return table.concat(out, "/")
end
function Tape:info()
  local ok, i = pcall(self.tape.info, self.tape)
  if ok and i and i.formatted then return i end
  return { size = 0, free = 0, waste = 0, used = 0 }
end
function Tape:total()
  local i = self:info()
  local d = self.tape.dir
  return i.size - (d and d.data or 0)
end
function Tape:free() return self:info().free end
function Tape:waste() return self:info().waste end

function Tape:put(rel, data)
  local ok, res, err = pcall(self.tape.writeAll, self.tape, "pool/" .. rel, data)
  if not ok then self.tape.dir = nil; return nil, res end
  return res, err
end

function Tape:get(rel, off, len)
  local d, err = self.tape:load()
  if not d then return nil, err end
  local f = d.files[tclean("pool/" .. rel)]
  if not f then return nil, "missing " .. rel end
  off = off or 0
  local n = len and math.min(len, f[2] - off) or (f[2] - off)
  if n <= 0 then return "" end
  local out, pos = {}, f[1] + off
  while n > 0 do -- one tick per call, up to 4 MB each
    local take = math.min(n, 4 * 1024 * 1024)
    out[#out + 1] = self.tape:readAt(pos, take)
    pos, n = pos + take, n - take
  end
  return table.concat(out)
end

function Tape:list(rel) return self.tape:list("pool/" .. rel) or {} end
function Tape:remove(rel) return self.tape:remove("pool/" .. rel) end
function Tape:size(rel) return self.tape:size("pool/" .. rel) end
function Tape:exists(rel) return self.tape:exists("pool/" .. rel) end
function Tape:compact(wait)
  local ok, freed = pcall(self.tape.compact, self.tape, wait)
  return ok and freed or 0
end
function Tape:wipe() pcall(self.tape.remove, self.tape, "pool") end -- removes the whole folder

------------------------------------------------------------------ pool
local Pool, Writer, Reader = {}, {}, {}
Pool.__index, Writer.__index, Reader.__index = Pool, Writer, Reader

function Pool:refresh()
  self.where, self.mcache, self.dups = {}, {}, {}
  local ids = {}
  local function idOf(mem, mf)
    local key = mem.id .. "/" .. mf
    if not ids[key] then
      local m = parseManifest(mem:get("m/" .. mf))
      ids[key] = m and m.id or ""
    end
    return ids[key]
  end
  for _, mem in ipairs(self.members) do
    for _, mf in ipairs(mem:list("m")) do
      local prev = self.where[mf]
      if not prev then
        self.where[mf] = mem
      else -- the same file on two members (an interrupted overwrite or move): the newer one wins
        if idOf(mem, mf) > idOf(prev, mf) then
          self.dups[#self.dups + 1] = { mf = mf, mem = prev }
          self.where[mf] = mem
        else
          self.dups[#self.dups + 1] = { mf = mf, mem = mem }
        end
      end
    end
  end
  return true
end

function Pool:loadMF(mf)
  local c = self.mcache[mf]
  if c then return c end
  local mem = self.where[mf]
  if not mem then return nil, "not found" end
  local m = parseManifest(mem:get("m/" .. mf))
  if not m then return nil, "damaged manifest " .. mf end
  m.mfile, m.home = mf, mem
  self.mcache[mf] = m
  return m
end

function Pool:stat(name)
  name = normName(name)
  if not name or name == "" then return nil, "bad name" end
  local m, err = self:loadMF(mfileName(name))
  if not m then return nil, err end
  if m.name ~= name then return nil, "not found" end
  return m
end
function Pool:exists(name) return self:stat(name) ~= nil end
function Pool:size(name) local m, e = self:stat(name); if not m then return nil, e end; return m.size end

function Pool:list(prefix)
  local out = {}
  for mf in pairs(self.where) do
    local name
    if not mf:find("~", 1, true) then name = dec(mf)
    else local m = self:loadMF(mf); name = m and m.name end
    if name and (not prefix or name:sub(1, #prefix) == prefix) then out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

-- member for the next chunk: stay on the previous one while it has room, else the one with
-- the most free space (never a member that is being drained)
function Pool:pick(need, prefer)
  if prefer and prefer ~= self.leaving and prefer:free() >= need + MARGIN then return prefer end
  local best, bestFree
  for _, m in ipairs(self.members) do
    if m ~= self.leaving then
      local f = m:free()
      if f >= need + MARGIN and (not bestFree or f > bestFree) then best, bestFree = m, f end
    end
  end
  return best
end

function Pool:dropChunks(m)
  for i, id in ipairs(m.at) do
    local mem = self.byId[id]
    if mem then mem:remove("c/" .. m.id .. "." .. i) end
  end
end

function Pool:readM(m, off, len)
  off = off or 0
  if off >= m.size then return "" end
  local stop = len and math.min(m.size, off + len) or m.size
  local out, pos = {}, off
  while pos < stop do
    local ci = math.floor(pos / m.chunk) + 1
    local co = pos - (ci - 1) * m.chunk
    local take = math.min(stop - pos, m.chunk - co)
    local mem = self.byId[m.at[ci]]
    if not mem then return nil, "pool member " .. tostring(m.at[ci]) .. " is missing" end
    local s, e = mem:get("c/" .. m.id .. "." .. ci, co, take)
    if not s or #s ~= take then return nil, e or ("chunk " .. ci .. " of " .. m.name .. " is damaged") end
    out[#out + 1] = s
    pos = pos + take
  end
  return table.concat(out)
end

function Pool:read(name, off, len)
  local m, err = self:stat(name)
  if not m then return nil, err end
  return self:readM(m, off, len)
end

function Pool:remove(name)
  local m, err = self:stat(name)
  if not m then return nil, err end
  m.home:remove("m/" .. m.mfile)
  self.where[m.mfile], self.mcache[m.mfile] = nil, nil
  self:dropChunks(m)
  return true
end

function Pool:write(name, data)
  local w, err = self:writer(name)
  if not w then return nil, err end
  local ok, e = w:write(data)
  if not ok then return nil, e end
  return w:close()
end

function Pool:compact(wait)
  local freed = 0
  for _, m in ipairs(self.members) do
    if m.compact then freed = freed + (m:compact(wait) or 0) end
  end
  return freed
end

function Pool:usage()
  local r = { kind = self.kind, members = {}, total = 0, free = 0, waste = 0, files = 0 }
  for _, m in ipairs(self.members) do
    local t, f, w = m:total(), m:free(), m:waste()
    r.members[#r.members + 1] = { id = m.id, addr = m.addr, label = m.label, path = m.path, total = t, free = f, waste = w }
    r.total, r.free, r.waste = r.total + t, r.free + f, r.waste + w
  end
  for _ in pairs(self.where) do r.files = r.files + 1 end
  return r
end

-- Bytes each member holds for the pool (chunk sizes from the manifests).
function Pool:usedBy()
  local used = {}
  for mf in pairs(self.where) do
    local m = self:loadMF(mf)
    if m then
      for i, id in ipairs(m.at) do
        used[id] = (used[id] or 0) + math.min(m.chunk, m.size - (i - 1) * m.chunk)
      end
    end
  end
  return used
end

-- Looks for files with missing/short chunks and for orphan chunks. Returns { bad = {...}, orphans = {{member, rel}...} }
function Pool:verify()
  local res, used = { bad = {}, orphans = {} }, {}
  for mf in pairs(self.where) do
    local m, err = self:loadMF(mf)
    if not m then
      res.bad[#res.bad + 1] = mf .. ": " .. tostring(err)
    else
      for i, id in ipairs(m.at) do
        used[m.id .. "." .. i] = true
        local mem = self.byId[id]
        local want = math.min(m.chunk, m.size - (i - 1) * m.chunk)
        if not mem then res.bad[#res.bad + 1] = m.name .. ": member " .. id .. " missing"
        elseif mem:size("c/" .. m.id .. "." .. i) ~= want then res.bad[#res.bad + 1] = m.name .. ": chunk " .. i .. " damaged" end
      end
    end
    self.yield()
  end
  for _, mem in ipairs(self.members) do
    for _, c in ipairs(mem:list("c")) do
      if not used[c] then res.orphans[#res.orphans + 1] = { mem, c } end
    end
  end
  return res
end

-- Deletes orphan chunks and stale duplicate manifests (left by an interrupted write). Not while writing.
function Pool:clean()
  if self.writing > 0 then return nil, "a writer is open" end
  local n = 0
  for _, d in ipairs(self.dups) do d.mem:remove("m/" .. d.mf); n = n + 1 end
  self.dups = {}
  local v = self:verify()
  for _, o in ipairs(v.orphans) do o[1]:remove("c/" .. o[2]); n = n + 1 end
  return n
end

-- Moves everything member `id` holds onto the other members, then wipes its pool/ folder and
-- takes it out of this pool object. (/pool remove also excludes it in pool.json.) Safe to rerun
-- after an interruption: a file's manifest is rewritten only once its chunks are copied, and the
-- old copies are deleted after that. progress(done, total, name) is called per file.
-- Returns bytes moved, files touched; or nil, reason (nothing is lost then).
function Pool:drain(id, progress)
  local target = self.byId[id]
  if not target then return nil, "no pool member " .. tostring(id) end
  if self.writing > 0 then return nil, "a writer is open" end
  local files, need = {}, 0
  for mf in pairs(self.where) do
    local m, err = self:loadMF(mf)
    if not m then return nil, err end
    local here = m.home == target
    for i, at in ipairs(m.at) do
      if at == id then here = true; need = need + math.min(m.chunk, m.size - (i - 1) * m.chunk) + MARGIN end
    end
    if here then files[#files + 1] = m end
  end
  local room = 0
  for _, mem in ipairs(self.members) do if mem ~= target then room = room + mem:free() + mem:waste() end end
  if need > room then
    return nil, string.format("not enough room: %.1f MB to move, %.1f MB free on the other members", need / 1048576, room / 1048576)
  end
  self.leaving = target
  local moved = 0
  local function fail(msg) self.leaving = nil; return nil, msg end
  for k, m in ipairs(files) do
    local old = {}
    for i, at in ipairs(m.at) do
      if at == id then
        local rel = "c/" .. m.id .. "." .. i
        local want = math.min(m.chunk, m.size - (i - 1) * m.chunk)
        local data, err = target:get(rel)
        if not data or #data ~= want then return fail("cannot read " .. m.name .. " (chunk " .. i .. "): " .. tostring(err or "short")) end
        local dest = self:pick(#data, self.byId[m.at[i - 1] or ""])
        if not dest and self.kind == "tape" then self:compact(); dest = self:pick(#data) end
        if not dest then return fail("the other members are full") end
        local ok, e = dest:put(rel, data)
        if not ok then return fail("cannot write " .. m.name .. " to " .. dest.id .. ": " .. tostring(e)) end
        m.at[i] = dest.id
        old[#old + 1] = rel
        moved = moved + #data
        self.yield()
      end
    end
    local home = self.byId[m.at[1] or ""]
    if not home or home == target then home = self:pick(0) end
    if not home then return fail("the other members are full") end
    local ok, e = home:put("m/" .. m.mfile, serialize(m))
    if not ok then return fail("cannot write the manifest of " .. m.name .. ": " .. tostring(e)) end
    if m.home ~= home then m.home:remove("m/" .. m.mfile) end
    m.home = home
    self.where[m.mfile] = home
    for _, rel in ipairs(old) do target:remove(rel) end
    if progress then progress(k, #files, m.name) end
  end
  target:wipe()
  self.leaving = nil
  for i, mem in ipairs(self.members) do if mem == target then table.remove(self.members, i); break end end
  self.byId[id] = nil
  return moved, #files
end

------------------------------------------------------------------ writer
function Pool:writer(name)
  name = normName(name)
  if not name or name == "" then return nil, "bad name" end
  if #self.members == 0 then return nil, "the " .. self.kind .. " pool has no members" end
  self.seq = (self.seq + 1) % 65536
  local mf = mfileName(name)
  local old
  if self.where[mf] then
    old = self:loadMF(mf)
    if old and old.name ~= name then return nil, "name collision with " .. old.name end
  end
  local t = math.floor((os.time() or 0) % 4294967296)
  local id = string.format("%04x%04x%05x%04x", math.floor(t / 65536), math.floor(t % 65536),
    math.floor(computer.uptime() * 1000) % 1048576, math.floor(self.seq))
  self.writing = self.writing + 1
  return setmetatable({ pool = self, name = name, mfile = mf, id = id, old = old, chunkSize = self.chunk,
    buf = {}, buffered = 0, at = {}, size = 0, done = false }, Writer)
end

function Writer:flush(data)
  local p = self.pool
  local m = p:pick(#data, self.cur)
  if not m and p.kind == "tape" then p:compact(); m = p:pick(#data, self.cur) end
  if not m then return nil, "the " .. p.kind .. " pool is full" end
  self.cur = m
  local n = #self.at + 1
  local ok, err = m:put("c/" .. self.id .. "." .. n, data)
  if not ok then return nil, err or "write failed" end
  self.at[n] = m.id
  self.size = self.size + #data
  p.yield()
  return true
end

function Writer:write(data)
  if self.done then return nil, "writer is closed" end
  data = tostring(data)
  if #data == 0 then return true end
  self.buf[#self.buf + 1] = data
  self.buffered = self.buffered + #data
  if self.buffered >= self.chunkSize then
    local s, pos = table.concat(self.buf), 1
    while #s - pos + 1 >= self.chunkSize do
      local ok, err = self:flush(s:sub(pos, pos + self.chunkSize - 1))
      if not ok then self:abort(); return nil, err end
      pos = pos + self.chunkSize
    end
    s = s:sub(pos)
    self.buf, self.buffered = { s }, #s
  end
  return true
end

function Writer:abort()
  if self.done then return end
  for i, id in ipairs(self.at) do
    local mem = self.pool.byId[id]
    if mem then mem:remove("c/" .. self.id .. "." .. i) end
  end
  self.done = true
  self.pool.writing = self.pool.writing - 1
end

function Writer:close()
  if self.done then return nil, "writer is closed" end
  local p = self.pool
  local rest = table.concat(self.buf)
  if #rest > 0 then
    local ok, err = self:flush(rest)
    if not ok then self:abort(); return nil, err end
  end
  self.buf, self.buffered = {}, 0
  local man = { name = self.name, size = self.size, chunk = self.chunkSize, id = self.id, at = self.at }
  local home = p.byId[self.at[1] or ""] or p:pick(0)
  if not home then self:abort(); return nil, "the " .. p.kind .. " pool is full" end
  local ok, err = home:put("m/" .. self.mfile, serialize(man))
  if not ok then self:abort(); return nil, err end
  man.mfile, man.home = self.mfile, home
  p.where[self.mfile], p.mcache[self.mfile] = home, man
  local old = self.old
  if old then -- the old version goes only after the new one is complete
    if old.home ~= home then old.home:remove("m/" .. self.mfile) end
    p:dropChunks(old)
  end
  self.done = true
  p.writing = p.writing - 1
  return true
end

------------------------------------------------------------------ reader (block cache)
function Pool:reader(name, opts)
  local m, err = self:stat(name)
  if not m then return nil, err end
  opts = opts or {}
  return setmetatable({ pool = self, m = m, block = opts.block or self.block, max = opts.cache or self.cache,
    cache = {}, order = {} }, Reader)
end

function Reader:size() return self.m.size end
function Reader:flush() self.cache, self.order = {}, {} end

function Reader:getBlock(b)
  local c = self.cache[b]
  if c then
    for i, k in ipairs(self.order) do if k == b then table.remove(self.order, i); break end end
    self.order[#self.order + 1] = b
    return c
  end
  local start = b * self.block
  local s, err = self.pool:readM(self.m, start, math.min(self.block, self.m.size - start))
  if not s then return nil, err end
  self.cache[b] = s
  self.order[#self.order + 1] = b
  while #self.order > self.max do self.cache[table.remove(self.order, 1)] = nil end
  return s
end

function Reader:read(off, len)
  off = off or 0
  local stop = math.min(self.m.size, off + (len or self.m.size))
  if off >= stop then return "" end
  local out = {}
  for b = math.floor(off / self.block), math.floor((stop - 1) / self.block) do
    local s, err = self:getBlock(b)
    if not s then return nil, err end
    local from = math.max(off, b * self.block) - b * self.block
    local to = math.min(stop, (b + 1) * self.block) - b * self.block
    out[#out + 1] = s:sub(from + 1, to)
  end
  return table.concat(out)
end

------------------------------------------------------------------ discovery
local function newPool(kind, members, opts)
  local d = DEFAULTS[kind]
  table.sort(members, function(a, b) return a.id < b.id end)
  local p = setmetatable({ kind = kind, members = members, byId = {}, seq = 0, writing = 0,
    chunk = opts.chunk or d.chunk, block = opts.block or d.block, cache = opts.cache or d.cache,
    yield = opts.yield or function() end }, Pool)
  for _, m in ipairs(members) do p.byId[m.id] = m end
  p:refresh()
  return p
end

-- Every drive and tape that could be in a pool, with its state:
-- { kind, id, addr, label, path, member = true/false, why = "labeled raid" | "added" | "excluded" | ... }
function pool.candidates()
  local c = pool.config()
  local out = {}
  local boot, tmp
  for _, m in ipairs(kfs().mounts()) do if m.path == "/" then boot = m.addr end end
  pcall(function() tmp = computer.tmpAddress() end)
  for addr in component.list("filesystem") do
    if addr ~= boot and addr ~= tmp then
      local id = addr:sub(1, 8)
      local ok, lab = pcall(component.invoke, addr, "getLabel")
      lab = ok and lab or nil
      local ro = select(2, pcall(component.invoke, addr, "isReadOnly"))
      local e = { kind = "disk", id = id, addr = addr, label = lab }
      for _, m in ipairs(kfs().mounts()) do if m.addr == addr then e.path = m.path end end
      if ro then e.member, e.why = false, "read-only"
      elseif c.disk.exclude[id] then e.member, e.why = false, "removed (/pool add " .. id .. " to bring it back)"
      elseif c.disk.add[id] then e.member, e.why = true, "added"
      elseif lab == "raid" then e.member, e.why = true, "labeled raid"
      else e.member, e.why = false, "not labeled raid (/pool add " .. id .. " to use it)" end
      out[#out + 1] = e
    end
  end
  for _, m in ipairs(kfs().mounts()) do
    if m.tape then
      local e = { kind = "tape", addr = m.addr, path = m.path, tape = m.tape }
      local d, err = m.tape:load()
      if not d then e.member, e.why, e.id = false, tostring(err), m.addr:sub(1, 8)
      else
        e.id = d.id
        e.label = select(2, pcall(component.invoke, m.addr, "getLabel"))
        if c.tape.exclude[d.id] then e.member, e.why = false, "removed (/pool add " .. d.id .. " to bring it back)"
        else e.member, e.why = true, "formatted tape" end
      end
      out[#out + 1] = e
    end
  end
  return out
end

-- opts: chunk, block, cache, yield
function pool.disks(opts)
  opts = opts or {}
  local members = {}
  for _, e in ipairs(pool.candidates()) do
    if e.kind == "disk" and e.member then
      members[#members + 1] = setmetatable({ addr = e.addr, id = e.id, kind = "disk", label = e.label, path = e.path }, Disk)
    end
  end
  return newPool("disk", members, opts)
end

function pool.tapes(opts)
  opts = opts or {}
  local members = {}
  for _, e in ipairs(pool.candidates()) do
    if e.kind == "tape" and e.member then
      members[#members + 1] = setmetatable({ addr = e.addr, id = e.id, kind = "tape", path = e.path, tape = e.tape,
        label = e.label }, Tape)
    end
  end
  return newPool("tape", members, opts)
end

function pool.open(kind, opts)
  if kind == "disk" or kind == "disks" then return pool.disks(opts) end
  if kind == "tape" or kind == "tapes" then return pool.tapes(opts) end
  error("pool.open: kind must be \"disk\" or \"tape\"", 2)
end

-- Finds a drive or tape by an id prefix (3+ characters). Returns the candidate or nil, reason.
function pool.find(prefix)
  prefix = tostring(prefix or ""):lower()
  if #prefix < 3 then return nil, "give at least 3 characters of the id (see /pool)" end
  local hit
  for _, e in ipairs(pool.candidates()) do
    if e.id and e.id:sub(1, #prefix) == prefix then
      if hit then return nil, "\"" .. prefix .. "\" matches more than one drive or tape; give more characters" end
      hit = e
    end
  end
  if not hit then return nil, "no drive or tape with id " .. prefix .. " (see /pool)" end
  return hit
end

return pool
