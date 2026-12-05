-- Claude OS BIOS (EEPROM, must stay under 4096 bytes; test/check_sizes.py checks it).
-- Boots /init.lua from the drive that holds Claude OS (/claude/app.lua), the EEPROM's
-- saved boot drive first. Any error ends on a readable screen: R reboots, O boots
-- another /init.lua found on any drive (e.g. an OpenOS floppy, for repairs).
local C, P = component, computer
local function I(a, m, ...)
  local r = table.pack(pcall(C.invoke, a, m, ...))
  if r[1] then return table.unpack(r, 2, r.n) end
  return nil, r[2]
end
-- The machine has no native boot address: it lives in the EEPROM's data (as in the stock BIOS).
local ee = C.list("eeprom")()
P.getBootAddress = function() local d = I(ee, "getData"); return d ~= "" and d or nil end
P.setBootAddress = function(a) return I(ee, "setData", a or "") end
local gpu, scr = C.list("gpu")(), C.list("screen")()
local W, H = 0, 0
if gpu and scr then
  I(gpu, "bind", scr)
  W, H = I(gpu, "maxResolution")
  I(gpu, "setResolution", W, H)
end

local function read(a, p)
  local h, e = I(a, "open", p)
  if not h then return nil, e end
  local b = {}
  repeat
    local d, e2 = I(a, "read", h, math.maxinteger or math.huge)
    if not d and e2 then I(a, "close", h); return nil, e2 end
    b[#b + 1] = d
  until not d
  I(a, "close", h)
  return table.concat(b)
end

local function has(a, p) return I(a, "exists", p) end
local function ours(a) return has(a, "/init.lua") and has(a, "/claude/app.lua") end

local function run(a)
  local s, e = read(a, "/init.lua")
  if not s then return "cannot read /init.lua: " .. tostring(e) end
  local f, e2 = load(s, "=init")
  if not f then return e2 end
  s = nil
  P.setBootAddress(a)
  local ok, err = xpcall(f, debug.traceback)
  return ok and "the OS returned" or tostring(err)
end

local function screen(title, msg)
  if W == 0 then error(title .. ": " .. msg, 0) end
  I(gpu, "setBackground", 0x1B1B1F)
  I(gpu, "fill", 1, 1, W, H, " ")
  I(gpu, "setBackground", 0xD97757)
  I(gpu, "setForeground", 0x000000)
  I(gpu, "fill", 1, 1, W, 1, " ")
  I(gpu, "set", 3, 1, "Claude OS BIOS - " .. title)
  I(gpu, "setBackground", 0x1B1B1F)
  I(gpu, "setForeground", 0xF0F0F0)
  local y = 3
  local i = 1
  while i <= #msg and y <= H - 3 do -- plain finds only: OC's patterns are slow on long strings
    local j = msg:find("\n", i, true) or #msg + 1
    local line = msg:sub(i, j - 1)
    i = j + 1
    repeat
      I(gpu, "set", 3, y, line:sub(1, W - 4))
      line = line:sub(W - 3)
      y = y + 1
    until #line == 0 or y > H - 3
  end
  I(gpu, "setForeground", 0xD97757)
  I(gpu, "set", 3, H - 1, "[R] reboot   [O] boot another /init.lua (e.g. OpenOS floppy)   [S] shut down")
end

local function drives()
  local t = {}
  for a in C.list("filesystem") do
    t[#t + 1] = a:sub(1, 8) .. " " .. tostring(I(a, "getLabel") or "") ..
      (has(a, "/init.lua") and "  has /init.lua" or "") .. (ours(a) and " (Claude OS)" or "")
  end
  return table.concat(t, "\n")
end

local err
local boot = P.getBootAddress()
if boot and C.type(boot) == "filesystem" and ours(boot) then
  err = run(boot)
else
  for a in C.list("filesystem") do
    if ours(a) then err = run(a); break end
  end
end
err = err or "Claude OS not found: no drive has /init.lua and /claude/app.lua.\n" ..
  "Install it (see README.md), or press O to boot another OS."

P.beep(440, 0.3)
while true do
  screen("boot error", err .. "\n\nDrives:\n" .. drives())
  local ev, _, ch = P.pullSignal()
  if ev == "key_down" then
    ch = string.char(ch % 256):lower()
    if ch == "r" then P.shutdown(true)
    elseif ch == "s" then P.shutdown()
    elseif ch == "o" then
      err = "no other drive has /init.lua"
      for a in C.list("filesystem") do
        if has(a, "/init.lua") and not ours(a) then err = run(a); break end
      end
    end
  end
end
