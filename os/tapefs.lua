-- Files on a Computronics cassette tape, so a tape works like a drive (/mnt/<id>/).
--
-- A tape is one strip of raw bytes (Tape Drive: seek(relative), read(n), write(s),
-- getPosition, getSize; each call takes a tick, any length). Layout:
--   0..31     header "CLAUDETAPE1 " + directory length (10 digits) + padding
--   32..D-1   directory: JSON {"files":{"path":[offset,length,time]}, "dirs":{...}, "end":n}
--   D..       file data, appended; D = 32 + max(16 KB, min(256 KB, size / 16))
-- Writing a file appends a new copy and updates the directory; the old copy's space comes
-- back with compact(). Folders are implied by "/" in file names (empty ones are kept in "dirs").
-- Each formatted tape has an id (directory "id", and in its label "Claude tape <id>"): the
-- cached directory is only reused while the drive holds a tape with the same size and label,
-- so swapping one Claude tape for another is noticed. Programs can key data by tape:id().
local json = require("json")
local tapefs = {}
local T = {}
T.__index = T
local MAGIC = "CLAUDETAPE1 "

function tapefs.new(addr)
  return setmetatable({ addr = addr }, T)
end

local function inv(self, m, ...) return component.invoke(self.addr, m, ...) end

function T:dirSize(size) return 32 + math.max(16384, math.min(262144, math.floor(size / 16))) end

function T:seekTo(pos)
  local cur = inv(self, "getPosition")
  if cur ~= pos then inv(self, "seek", pos - cur) end
end

function T:readAt(pos, n)
  self:seekTo(pos)
  if n <= 0 then return "" end
  return inv(self, "read", n) or ""
end

function T:writeAt(pos, s)
  self:seekTo(pos)
  if #s > 0 then inv(self, "write", s) end
end

local LABEL = "Claude tape"
-- 6 hex digits from the drive address, the clock and math.random (unseeded random alone
-- repeats after every boot)
local function newId(self)
  local n = (tonumber(self.addr:sub(1, 6), 16) or 0) + math.floor(computer.uptime() * 1000) +
    math.floor((os.time() or 0) % 16777216) + math.random(0, 16777215)
  return string.format("%06x", math.floor(n % 16777216))
end

-- Loads the directory (cached until the tape changes). Returns the directory or nil, err.
-- (The capacity is kept in self.cap: a field named "size" would hide the T:size method.)
function T:load()
  if not inv(self, "isReady") then self.dir = nil; return nil, "no tape in the tape drive" end
  local size = inv(self, "getSize")
  local stamp = tostring(size) .. ":" .. tostring(inv(self, "getLabel"))
  if self.dir and self.stamp == stamp then return self.dir end
  self.dir, self.stamp, self.cap = nil, stamp, size
  local head = self:readAt(0, 32)
  if head:sub(1, #MAGIC) ~= MAGIC then return nil, "this tape is not formatted for Claude OS (/tape format)" end
  local n = tonumber(head:sub(#MAGIC + 1, #MAGIC + 10))
  local ok, d = pcall(json.decode, self:readAt(32, n or 0))
  if not ok or type(d) ~= "table" then return nil, "the tape's directory is damaged" end
  d.files, d.dirs = d.files or {}, d.dirs or {}
  self.dir = d
  if type(d.id) ~= "string" then -- formatted before tapes had ids: give it one now
    d.id = newId(self)
    self:save()
    local label = inv(self, "getLabel")
    if label == nil or label == "" or label == LABEL then pcall(inv, self, "setLabel", LABEL .. " " .. d.id) end
    self.stamp = tostring(size) .. ":" .. tostring(inv(self, "getLabel"))
  end
  return d
end

-- The tape's id (stays with the tape when it moves to another drive), or nil, err.
function T:id()
  local d, err = self:load()
  if not d then return nil, err end
  return d.id
end

function T:save()
  local d = self.dir
  local files = json.object({})
  for k, v in pairs(d.files) do files[k] = json.array({ v[1], v[2], v[3] }) end
  local dirs = json.object({})
  for k in pairs(d.dirs) do dirs[k] = true end
  local s = json.encode(json.object({ files = files, dirs = dirs, ["end"] = d["end"], data = d.data, id = d.id }))
  if 32 + #s > d.data then error("the tape's directory is full (too many files)", 0) end
  self:writeAt(32, s)
  self:writeAt(0, MAGIC .. string.format("%010d", #s) .. string.rep(" ", 32 - #MAGIC - 10))
end

-- Wipes the directory (the bytes stay until overwritten) and gives the tape a new id.
function T:format(label)
  if not inv(self, "isReady") then return nil, "no tape in the tape drive" end
  local size = inv(self, "getSize")
  local data = self:dirSize(size)
  self.dir = { files = {}, dirs = {}, ["end"] = data, data = data, id = newId(self) }
  self.cap = size
  self:save()
  if label == LABEL then label = LABEL .. " " .. self.dir.id end
  if label then pcall(inv, self, "setLabel", label) end
  self.stamp = tostring(size) .. ":" .. tostring(inv(self, "getLabel"))
  return true
end

local function clean(p)
  p = tostring(p or "/")
  local out = {}
  for seg in p:gmatch("[^/]+") do if seg ~= "." then out[#out + 1] = seg end end
  return table.concat(out, "/")
end

-- filesystem-like methods (paths are inside the tape, "/" = its root)
function T:exists(p)
  local d = self:load()
  if not d then return false end
  p = clean(p)
  return p == "" or d.files[p] ~= nil or self:isDirectory(p)
end

function T:isDirectory(p)
  local d = self:load()
  if not d then return false end
  p = clean(p)
  if p == "" or d.dirs[p] then return true end
  local pre = p .. "/"
  for k in pairs(d.files) do if k:sub(1, #pre) == pre then return true end end
  for k in pairs(d.dirs) do if k:sub(1, #pre) == pre then return true end end
  return false
end

function T:list(p)
  local d, err = self:load()
  if not d then return nil, err end
  p = clean(p)
  local pre = p == "" and "" or (p .. "/")
  local seen, out = {}, {}
  local function add(k, isFile)
    if k:sub(1, #pre) ~= pre or k == p then return end
    local rest = k:sub(#pre + 1)
    local slash = rest:find("/", 1, true)
    local name = slash and (rest:sub(1, slash - 1) .. "/") or (isFile and rest or (rest .. "/"))
    if not seen[name] then seen[name] = true; out[#out + 1] = name end
  end
  for k in pairs(d.files) do add(k, true) end
  for k in pairs(d.dirs) do add(k, false) end
  table.sort(out)
  return out
end

function T:size(p)
  local d = self:load()
  local f = d and d.files[clean(p)]
  return f and f[2] or 0
end

function T:lastModified(p)
  local d = self:load()
  local f = d and d.files[clean(p)]
  return f and f[3] or 0
end

function T:makeDirectory(p)
  local d, err = self:load()
  if not d then return nil, err end
  d.dirs[clean(p)] = true
  self:save()
  return true
end

function T:remove(p)
  local d, err = self:load()
  if not d then return nil, err end
  p = clean(p)
  local pre, any = p .. "/", false
  for k in pairs(d.files) do if k == p or k:sub(1, #pre) == pre then d.files[k] = nil; any = true end end
  for k in pairs(d.dirs) do if k == p or k:sub(1, #pre) == pre then d.dirs[k] = nil; any = true end end
  if any then self:save() end
  return any
end

function T:rename(a, b)
  local d, err = self:load()
  if not d then return nil, err end
  a, b = clean(a), clean(b)
  if not d.files[a] then return nil, "no such file" end
  d.files[b], d.files[a] = d.files[a], nil
  self:save()
  return true
end

function T:readAll(p)
  local d, err = self:load()
  if not d then return nil, err end
  local f = d.files[clean(p)]
  if not f then return nil, "no such file: " .. tostring(p) end
  return self:readAt(f[1], f[2])
end

function T:writeAll(p, data, append)
  local d, err = self:load()
  if not d then return nil, err end
  p = clean(p)
  local old = d.files[p]
  if append and old then
    if old[1] + old[2] == d["end"] then -- the last file on the tape grows in place
      if d["end"] + #data > self.cap then return nil, "the tape is full (/tape compact may free space)" end
      self:writeAt(d["end"], data)
      old[2], old[3] = old[2] + #data, os.time()
      d["end"] = d["end"] + #data
      self:save()
      return true
    end
    data = self:readAt(old[1], old[2]) .. data
  end
  if d["end"] + #data > self.cap then return nil, "the tape is full (/tape compact may free space)" end
  self:writeAt(d["end"], data)
  d.files[p] = { d["end"], #data, os.time() }
  d["end"] = d["end"] + #data
  self:save()
  return true
end

-- Moves every file to the front so the space of deleted and replaced files can be reused.
function T:compact(wait)
  local d, err = self:load()
  if not d then return nil, err end
  local list = {}
  for k, v in pairs(d.files) do list[#list + 1] = { k, v } end
  table.sort(list, function(x, y) return x[2][1] < y[2][1] end)
  local pos, freed = d.data, d["end"] - d.data
  for _, e in ipairs(list) do
    local f = e[2]
    if f[1] ~= pos then self:writeAt(pos, self:readAt(f[1], f[2])); f[1] = pos end
    pos = pos + f[2]
    if wait then wait() end
  end
  d["end"] = pos
  self:save()
  return freed - (pos - d.data)
end

function T:info()
  local d = self:load()
  local used, n = 0, 0
  if d then for _, f in pairs(d.files) do used = used + f[2]; n = n + 1 end end
  return { formatted = d ~= nil, size = self.cap or inv(self, "getSize"), used = used, files = n,
    free = d and (self.cap - d["end"]) or 0, waste = d and (d["end"] - d.data - used) or 0,
    label = inv(self, "getLabel"), id = d and d.id or nil }
end

return tapefs
