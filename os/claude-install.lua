-- Claude OS installer. Runs ONCE under OpenOS (a borrowed OpenOS floppy is enough); after it
-- the computer runs only our BIOS and OS.
--   claude-install            copy the Claude OS files that sit next to this installer
--                             (dropped on the screen or pasted), or download them from GitHub
--   claude-install --net      always download from GitHub
--   claude-install --no-bios  install files only, keep the current EEPROM
-- Download source: raw.githubusercontent.com (see BASE); needs an internet card.
local component = require("component")
local computer = require("computer")
local shell = require("shell")
local fs = require("filesystem")

local BASE = "https://raw.githubusercontent.com/northbyteprojects/claude-os-oc/main/os/"
local args, opts = shell.parse(...)

local function say(...) io.write(table.concat({ ... }, ""), "\n") end
local function die(msg) io.stderr:write("claude-install: " .. msg .. "\n"); os.exit(1) end

-------------------------------------------------------------------- sources
local here = fs.path(shell.resolve(debug.getinfo(1, "S").short_src)) or shell.getWorkingDirectory()

local function readLocal(name)
  local p = fs.concat(here, name)
  if not fs.exists(p) then return nil end
  local f = io.open(p, "rb")
  local d = f:read("*a")
  f:close()
  return d
end

local function download(url)
  if not component.isAvailable("internet") then return nil, "no internet card" end
  local net = component.internet
  local ok, req = pcall(net.request, url)
  if not ok or not req then return nil, tostring(req) end
  local deadline = computer.uptime() + 30
  while true do
    local ok2, done = pcall(req.finishConnect)
    if not ok2 then req.close(); return nil, tostring(done) end
    if done then break end
    if computer.uptime() > deadline then req.close(); return nil, "timeout" end
    os.sleep(0.05)
  end
  local code = req.response()
  local buf = {}
  while true do
    local data, err = req.read(2048)
    if not data then
      req.close()
      if err then return nil, err end
      break
    end
    if data == "" then os.sleep(0.05) else buf[#buf + 1] = data end
  end
  if code and code ~= 200 then return nil, "HTTP " .. tostring(code) end
  return table.concat(buf)
end

local function manifest(text)
  local files = {}
  for line in text:gmatch("[^\r\n]+") do
    local name, size = line:match("^(%S+)%s+(%d+)")
    if name then files[#files + 1] = { name = name, size = tonumber(size) } end
  end
  return files
end

local useNet = opts.net
local list
if not useNet then
  local m = readLocal("manifest.txt")
  if m then list = manifest(m) else useNet = true end
end
if useNet then
  say("Downloading the file list from GitHub…")
  local m, err = download(BASE .. "manifest.txt")
  if not m then die("cannot download " .. BASE .. "manifest.txt: " .. tostring(err)) end
  list = manifest(m)
end
if not list or #list == 0 then die("empty manifest") end

-- With a Tier 3 Data Card, refuse a download whose manifest is not signed by the release key.
local PUBKEY = "3059301306072a8648ce3d020106082a8648ce3d0301070342000456ee202db0256db8dbfc5592b21111c9d2ae5605b84f73cdd148c26d07da6526b8cf857fbc37ffc769fcf004fe0e4875b7344e114777f62a1160ac39c32d89dc"
if useNet and component.isAvailable("data") and component.data.ecdsa then
  local sig = download(BASE .. "manifest.sig")
  local manText = download(BASE .. "manifest.txt")
  local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end
  local key = component.data.deserializeKey(unhex(PUBKEY), "ec-public")
  if not (sig and manText and key and component.data.ecdsa(manText, key, unhex(sig:match("%x+") or ""))) then
    die("the release signature does not match; nothing was installed")
  end
  say("Release signature verified (Tier 3 Data Card).")
end

-------------------------------------------------------------------- target drive
local candidates = {}
for addr in component.list("filesystem") do
  local p = component.proxy(addr)
  if addr ~= computer.tmpAddress() and not p.isReadOnly() and p.spaceTotal() > 300 * 1024 then
    candidates[#candidates + 1] = p
  end
end
if #candidates == 0 then die("no writable drive with 300 KB free space (put a hard drive in the computer)") end
local target = candidates[1]
if args[1] then
  for _, p in ipairs(candidates) do if p.address:sub(1, #args[1]) == args[1] then target = p end end
elseif #candidates > 1 then
  say("Install on which drive?")
  for i, p in ipairs(candidates) do
    say(string.format("  %d) %s  %s  %d KB free", i, p.address:sub(1, 8), p.getLabel() or "", math.floor((p.spaceTotal() - p.spaceUsed()) / 1024)))
  end
  io.write("Number: ")
  local n = tonumber(io.read())
  target = candidates[n or 0] or die("no such drive")
end
say("Installing Claude OS on " .. target.address:sub(1, 8) .. " (" .. tostring(target.getLabel() or "no label") .. ")")

local function writeTo(path, data)
  local dir = path:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then target.makeDirectory(dir) end
  local h = assert(target.open(path, "wb"))
  for i = 1, #data, 8192 do target.write(h, data:sub(i, i + 8191)) end
  target.close(h)
end

-------------------------------------------------------------------- copy
local bios
for _, f in ipairs(list) do
  local data, err
  if useNet then
    io.write("  " .. f.name .. " … ")
    data, err = download(BASE .. f.name)
  else
    data = readLocal(f.name)
    err = "missing next to the installer"
  end
  if not data then die(f.name .. ": " .. tostring(err)) end
  if f.size and #data ~= f.size then die(f.name .. ": expected " .. f.size .. " bytes, got " .. #data .. " (incomplete paste or download?)") end
  if f.name:match("%.lua$") and not load(data, "=" .. f.name) then die(f.name .. " has a syntax error") end
  if f.name == "init.lua" then writeTo("/init.lua", data)
  elseif f.name ~= "claude-install.lua" and f.name ~= "manifest.txt" then writeTo("/claude/" .. f.name, data) end
  if f.name == "bios.lua" then bios = data end
  if useNet then say(#data .. " B") end
end
target.setLabel("Claude OS")

-------------------------------------------------------------------- EEPROM
if not opts["no-bios"] and bios then
  local eeprom = component.isAvailable("eeprom") and component.eeprom
  if not eeprom then die("no EEPROM to write") end
  io.write("Write the Claude BIOS to the EEPROM now? This replaces the Lua BIOS on it. [Y/n] ")
  local a = io.read()
  if a == nil or a == "" or a:lower():sub(1, 1) == "y" then
    if #bios > eeprom.getSize() then die("bios.lua is too large for the EEPROM") end
    eeprom.set(bios)
    eeprom.setLabel("Claude BIOS")
    eeprom.setData(target.address)
    say("EEPROM written.")
  else
    say("EEPROM left as it is. The Lua BIOS can boot Claude OS too; Claude OS offers to write its BIOS at first start.")
    pcall(computer.setBootAddress, target.address)
  end
end
say("")
say("Done. Remove the OpenOS floppy (it is not needed again) and reboot.")
