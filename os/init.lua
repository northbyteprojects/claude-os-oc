-- Claude OS kernel. Loaded by our BIOS (bios.lua) or, for the very first boot, by the
-- stock Lua BIOS: both load /init.lua from the boot drive into the machine's sandbox.
-- It provides what OpenOS would otherwise provide, and nothing more:
--   kernel.fs       path-based file access over the boot drive (/), the computer's tmpfs
--                   (/tmp) and any other drive (/mnt/<first 3 chars of its address>/)
--   require(name)   loads /claude/<name>.lua once
--   kernel.pull(t)  next signal (own queue, so yield() never loses one)
--   kernel.yield()  lets the machine breathe (OC kills code that runs 5 s without yielding)
--   kernel.log(...) ring buffer + /claude/data/log.txt
-- then runs /claude/app.lua and shows a crash screen if it dies.

local component, computer, unicode = component, computer, unicode
local invoke = component.invoke

kernel = { version = "1.0.0", started = computer.uptime() }
local K = kernel

-------------------------------------------------------------------- signals
local queue, qhead, qtail = {}, 1, 0
local function push(sig) qtail = qtail + 1; queue[qtail] = sig end

function K.yield()
  local sig = table.pack(computer.pullSignal(0))
  if sig.n > 0 then push(sig) end
end

-- Returns the next signal as a packed table, or nil after `timeout` seconds.
function K.pull(timeout)
  if qhead <= qtail then
    local sig = queue[qhead]
    queue[qhead] = nil
    qhead = qhead + 1
    if qhead > qtail then qhead, qtail = 1, 0 end
    return sig
  end
  local sig = table.pack(computer.pullSignal(timeout))
  if sig.n > 0 then return sig end
  return nil
end

function K.pending() return qtail - qhead + 1 end

-- Blocking sleep for code outside the app's scheduler (setup screens, the kernel).
function K.sleep(t)
  local deadline = computer.uptime() + t
  repeat
    local left = deadline - computer.uptime()
    local sig = table.pack(computer.pullSignal(math.max(0, left)))
    if sig.n > 0 then push(sig) end
  until computer.uptime() >= deadline
end

-------------------------------------------------------------------- filesystem
local fs = {}
K.fs = fs
-- The boot drive: the EEPROM's data (both our BIOS and the stock Lua BIOS keep it there; the
-- machine itself has no native computer.getBootAddress), else the drive holding Claude OS.
local function bootAddress()
  local ee = component.list("eeprom")()
  local ok, d = pcall(invoke, ee or "", "getData")
  if ok and type(d) == "string" and component.type(d) == "filesystem" then return d end
  for a in component.list("filesystem") do
    local ok2, has = pcall(invoke, a, "exists", "/claude/app.lua")
    if ok2 and has then return a end
  end
end
local boot = bootAddress()
K.boot = boot
local mounts = {} -- { {prefix="/mnt/abc/", addr=...}, ... }, longest prefix first

local function canonical(path)
  local parts = {}
  local i = 1
  path = tostring(path)
  while i <= #path do
    local j = path:find("/", i, true) or #path + 1
    local seg = path:sub(i, j - 1)
    if seg == ".." then
      if #parts > 0 then parts[#parts] = nil end
    elseif seg ~= "" and seg ~= "." then
      parts[#parts + 1] = seg
    end
    i = j + 1
  end
  return "/" .. table.concat(parts, "/")
end
fs.canonical = canonical

function fs.remount()
  mounts = {}
  local tmp = computer.tmpAddress()
  local addrs = {}
  for addr in component.list("filesystem") do
    if addr ~= boot then addrs[#addrs + 1] = { addr = addr } end
  end
  -- Computronics tape drives: files on cassette tapes (tapefs.lua), /mnt/<id>/ like a drive
  local okT, tapefs = pcall(require, "tapefs")
  if okT then
    for addr in component.list("tape_drive") do addrs[#addrs + 1] = { addr = addr, tape = tapefs.new(addr) } end
  end
  -- /mnt/<id>/: the first 3 characters of the address, more if another drive shares them
  for _, a in ipairs(addrs) do
    local n = 3
    for _, b in ipairs(addrs) do
      if b ~= a and a.addr ~= tmp and b.addr ~= tmp then
        while n < #a.addr and a.addr:sub(1, n) == b.addr:sub(1, n) do n = n + 1 end
      end
    end
    local prefix = (a.addr == tmp) and "/tmp/" or ("/mnt/" .. a.addr:sub(1, n) .. "/")
    mounts[#mounts + 1] = { prefix = prefix, addr = a.addr, tape = a.tape }
  end
  table.sort(mounts, function(a, b) return #a.prefix > #b.prefix end)
end

-- path -> address, path inside that drive
function fs.resolve(path)
  path = canonical(path)
  local dir = path .. "/"
  for _, m in ipairs(mounts) do
    if dir:sub(1, #m.prefix) == m.prefix then
      return m.addr, "/" .. path:sub(#m.prefix + 1), m
    end
  end
  if dir:sub(1, 5) == "/mnt/" then -- /mnt/<longer address prefix>/...
    local seg = dir:sub(6, (dir:find("/", 6, true) or 6) - 1)
    if #seg > 3 then
      local found
      for _, m in ipairs(mounts) do
        if m.addr:sub(1, #seg) == seg then
          if found then found = nil; break end
          found = m
        end
      end
      if found then return found.addr, "/" .. path:sub(6 + #seg + 1), found end
    end
  end
  return boot, path
end

function fs.mounts()
  local t = { { path = "/", addr = boot } }
  for _, m in ipairs(mounts) do t[#t + 1] = { path = m.prefix, addr = m.addr, tape = m.tape } end
  return t
end

local function call(path, method, ...)
  local addr, p, m = fs.resolve(path)
  local r
  if m and m.tape then
    local f = m.tape[method]
    if not f then return nil, method .. " is not supported on tapes" end
    r = table.pack(pcall(f, m.tape, p, ...))
  else
    r = table.pack(pcall(invoke, addr, method, p, ...))
  end
  if not r[1] then return nil, r[2] end
  return table.unpack(r, 2, r.n)
end

-- A folder that only exists because drives are mounted below it (e.g. /mnt).
local function virtualDir(p)
  local dir = canonical(p)
  if dir == "/" then return false end
  dir = dir .. "/"
  for _, m in ipairs(mounts) do
    if m.prefix ~= dir and m.prefix:sub(1, #dir) == dir then return true end
  end
  return false
end
function fs.exists(p) return virtualDir(p) or call(p, "exists") end
function fs.tape(p) local _, _, m = fs.resolve(p); return m and m.tape end
function fs.isDirectory(p) return virtualDir(p) or call(p, "isDirectory") end
function fs.size(p) return call(p, "size") end
function fs.lastModified(p) return call(p, "lastModified") end
function fs.makeDirectory(p) return call(p, "makeDirectory") end
function fs.remove(p) return call(p, "remove") end

function fs.list(p)
  local t, err = call(p, "list")
  if not t and virtualDir(p) then t = {} end
  if not t then return nil, err end
  local out = {}
  for _, name in ipairs(t) do out[#out + 1] = name end
  -- mount points show up in their parent directory
  local dir = canonical(p)
  if dir ~= "/" then dir = dir .. "/" end
  for _, m in ipairs(mounts) do
    if m.prefix:sub(1, #dir) == dir then
      local rest = m.prefix:sub(#dir + 1)
      local first = rest:sub(1, (rest:find("/", 1, true) or #rest + 1) - 1) .. "/"
      local seen = false
      for _, n in ipairs(out) do if n == first then seen = true end end
      if not seen and first ~= "/" then out[#out + 1] = first end
    end
  end
  table.sort(out)
  return out
end

function fs.rename(a, b)
  local aa, ap, am = fs.resolve(a)
  local ba, bp = fs.resolve(b)
  if aa == ba and am and am.tape then return am.tape:rename(ap, bp) end
  if aa == ba then
    local ok, err = pcall(invoke, aa, "rename", ap, bp)
    if ok then return err end
    return nil, err
  end
  local data, err = fs.read(a)
  if not data then return nil, err end
  local ok, err2 = fs.write(b, data)
  if not ok then return nil, err2 end
  return fs.remove(a)
end

function fs.read(path)
  local addr, p, m = fs.resolve(path)
  if m and m.tape then
    local ok, data, err = pcall(m.tape.readAll, m.tape, p)
    if not ok then return nil, data end
    return data, err
  end
  local ok, h = pcall(invoke, addr, "open", p, "rb")
  if not ok or not h then return nil, ok and "cannot open " .. path or h end
  local buf = {}
  while true do
    local ok2, data = pcall(invoke, addr, "read", h, math.maxinteger or math.huge)
    if not ok2 then pcall(invoke, addr, "close", h); return nil, data end
    if not data then break end
    buf[#buf + 1] = data
  end
  pcall(invoke, addr, "close", h)
  return table.concat(buf)
end

local function parent(p)
  local c = canonical(p)
  return c:match("^(.*)/[^/]*$") or "/"
end
fs.parent = parent

function fs.write(path, data, append)
  local addr, p, m = fs.resolve(path)
  if m and m.tape then
    local ok, res, err = pcall(m.tape.writeAll, m.tape, p, data, append)
    if not ok then return nil, res end
    return res, err
  end
  local dir = parent(p)
  if dir ~= "" and dir ~= "/" then pcall(invoke, addr, "makeDirectory", dir) end
  local ok, h = pcall(invoke, addr, "open", p, append and "ab" or "wb")
  if not ok or not h then return nil, ok and "cannot open " .. path or h end
  local i = 1
  while i <= #data do
    local ok2, err = pcall(invoke, addr, "write", h, data:sub(i, i + 16383))
    if not ok2 or not err then pcall(invoke, addr, "close", h); return nil, ok2 and "write failed" or err end
    i = i + 16384
  end
  pcall(invoke, addr, "close", h)
  return true
end

-- Writes to a temporary name first, so a crash mid-write never leaves half a file.
function fs.writeSafe(path, data)
  local ok, err = fs.write(path .. ".new", data)
  if not ok then return nil, err end
  fs.remove(path)
  return fs.rename(path .. ".new", path)
end

function fs.info(path)
  local addr, _, m = fs.resolve(path)
  if m and m.tape then
    local ok, i = pcall(m.tape.info, m.tape)
    if not ok then return { addr = addr, tape = true } end
    return { addr = addr, tape = true, label = i.label, used = i.used, total = i.size, readOnly = false, info = i }
  end
  local function q(m) local ok, v = pcall(invoke, addr, m); return ok and v or nil end
  return { addr = addr, label = q("getLabel"), used = q("spaceUsed"), total = q("spaceTotal"),
    readOnly = q("isReadOnly") }
end

-------------------------------------------------------------------- modules
local loaded = {}
K.loaded = loaded
function require(name)
  local m = loaded[name]
  if m ~= nil then return m end
  local path = "/claude/" .. name .. ".lua"
  local src, err = fs.read(path)
  if not src then error("module " .. name .. ": " .. tostring(err), 2) end
  local f, err2 = load(src, "=" .. name)
  src = nil
  if not f then error(err2, 0) end
  m = f(name)
  if m == nil then m = true end
  loaded[name] = m
  K.yield()
  return m
end

-------------------------------------------------------------------- log
-- Compact machine-readable lines, meant for Claude (the developer) more than for people:
--   <epoch>.<uptime*10 mod 1e4>|<lvl>|<msg>     lvl: D debug, I info, W warn, E error, X crash
-- Newlines inside msg become \n; anything that looks like an API key is redacted. Sinks:
--   file   /claude/data/log.txt (rotated to log.1.txt at 64 KB; lives in the server's world save)
--   chat   Computronics Chat Box say(): lands in the Minecraft client's logs/latest.log on the
--          PC as "[CHAT] ..." lines (tools/chatlog.py extracts them). settings.log_chat =
--          "off" | "errors" (W/E/X, default) | "all"
--   upload settings.log_upload = "url" | "gist" | "pastebin" (off when unset):
--          url       POST text batches to log_url (tools/logrecv.py on the PC -> logs/oc.log)
--          gist      POST each batch as a comment on secret gist log_gist (token log_token, gist
--                    scope only). Comments, because the card's HttpURLConnection has no PATCH.
--          pastebin  one unlisted paste per error/crash with the last 150 lines (log_token =
--                    Pastebin api_dev_key); the paste URL is logged and shown.
local logbuf, publog, upq, inflight, lastpost, wantpost = {}, {}, {}, nil, 0, false
local logcfg = { chat = "errors", chatrange = 8, debug = false, interval = 3 }
K.logcfg = logcfg
local lvlrank = { D = 0, I = 1, W = 2, E = 3, X = 4 }

local function stamp()
  return string.format("%.0f.%d", os.time() or 0, math.floor(computer.uptime() * 10) % 10000)
end

local function redact(msg)
  local i = 1
  while true do
    local a = msg:find("sk-ant-", i, true)
    if not a then return msg end
    local e = a + 7
    while e <= #msg and not (" \t\n\"'<>,;)"):find(msg:sub(e, e), 1, true) do e = e + 1 end
    msg = msg:sub(1, a - 1) .. "[key]" .. msg:sub(e)
    i = a + 5
  end
end
K.redact = redact

-- The copy of a line that may leave the server (uploads, chat box). Online copies must hold
-- nothing personal and nothing Anthropic could tie to the account: no key, no request /
-- message / tool ids, no UUIDs or long hex, no quoted strings (user text), no file paths
-- outside /claude, no player names, ASCII only, 300 chars max (crash and error lines: each
-- traceback part up to 300, 2000 in all). D lines never get here.
local scrub
local function public(line)
  line = redact(line)
  if line:find("|X|", 1, true) or line:find("|E|", 1, true) then
    local out, i, n = {}, 1, 0 -- scrub each "\n"-separated part on its own (short strings)
    while i <= #line and n < 2000 do
      local j = line:find("\\n", i, true) or #line + 1
      local part = scrub(line:sub(i, math.min(j - 1, i + 299)))
      out[#out + 1] = part
      n = n + #part + 2
      i = j + 2
    end
    return table.concat(out, "\\n")
  end
  return scrub(line:sub(1, 300))
end
function scrub(line)
  line = line:gsub("[^\32-\126]", "")
  line = line:gsub("%a+_01%w+", "#id") -- Anthropic ids: msg_01..., toolu_01..., req_011... (not tool names)
  line = line:gsub("%x%x%x%x%x%x%x%x[%x%-]*", "#")           -- UUIDs, addresses, hashes
  line = line:gsub("\"[^\"]*\"", "\"?\""):gsub("'[^']*'", function(q)
    return #q <= 26 and q:match("^'[%a_][%w_%.]*'$") and q or "'?'" -- keep code identifiers
  end)
  line = line:gsub("/[%a_%.][%w_%.%-/]*", function(pth) -- paths start with a letter ("1/2" is no path)
    if pth:sub(1, 8) == "/claude/" then return pth end
    return "/?"
  end)
  line = line:gsub("[Pp]layer%S*%s*%S+", "player ?"):gsub("user=%S+", "user=?")
  return line
end
K.public = public

local function chatsay(line)
  local cb = component.list("chat_box")()
  if not cb then return end
  for i = 1, #line, 200 do
    pcall(invoke, cb, "say", (i > 1 and "+" or "") .. line:sub(i, i + 199), logcfg.chatrange)
  end
end

function K.log(lvl, ...)
  if not lvlrank[lvl] then return K.log("I", lvl, ...) end
  if lvl == "D" and not logcfg.debug then return end
  local t = table.pack(...)
  for i = 1, t.n do t[i] = tostring(t[i]) end
  local msg = table.concat(t, " ")
  if #msg > 4000 then msg = msg:sub(1, 4000) .. "...[" .. #msg .. "B]" end
  local parts, i = {}, 1
  while i <= #msg do -- escape newlines without patterns on long strings
    local j = msg:find("\n", i, true) or #msg + 1
    parts[#parts + 1] = msg:sub(i, j - 1)
    i = j + 1
  end
  local line = stamp() .. "|" .. lvl .. "|" .. redact(table.concat(parts, "\\n"))
  logbuf[#logbuf + 1] = line
  if #logbuf > 300 then table.remove(logbuf, 1) end
  if K.fs and K.logfile ~= false then
    local f = "/claude/data/log.txt"
    if (K.fs.size(f) or 0) > 65536 then K.fs.remove("/claude/data/log.1.txt"); K.fs.rename(f, "/claude/data/log.1.txt") end
    K.fs.write(f, line .. "\n", true)
  end
  if lvl == "D" then return end -- debug lines stay on the drive
  local pub
  if logcfg.upload then
    pub = public(line)
    upq[#upq + 1] = pub
    publog[#publog + 1] = pub
    if #publog > 150 then table.remove(publog, 1) end
    if #upq > 400 then table.remove(upq, 1) end
    if lvlrank[lvl] >= 3 then wantpost = true end
  end
  local c = logcfg.chat
  if c == "all" or (c == "errors" and lvlrank[lvl] >= 2) then chatsay(pub or public(line)) end
end
function K.logLines() return logbuf end

local function urlenc(s)
  local out = {}
  for i = 1, #s, 300 do
    out[#out + 1] = (s:sub(i, i + 299):gsub("[^%w%-_%.~]", function(c)
      return string.format("%%%02X", c:byte())
    end))
  end
  return table.concat(out)
end

-- Builds the upload request for the configured target, or nil if there is nothing to send.
local function buildUpload(sync)
  local mode = logcfg.upload
  if mode == "pastebin" then
    if not (wantpost or sync) then upq = {}; return end
    local from = math.max(1, #logbuf - 149)
    local text = table.concat(logbuf, "\n", from, #logbuf)
    upq, wantpost = {}, false
    return "https://pastebin.com/api/api_post.php",
      "api_option=paste&api_paste_private=1&api_paste_expire_date=1M&api_paste_name=" ..
      urlenc("oc-log " .. stamp()) ..
      "&api_dev_key=" .. urlenc(logcfg.token or "") .. "&api_paste_code=" .. urlenc(text),
      { ["Content-Type"] = "application/x-www-form-urlencoded" }
  end
  if #upq == 0 then return end
  local text = table.concat(upq, "\n") .. "\n"
  upq, wantpost = {}, false
  if mode == "gist" then
    local json = require("json")
    return "https://api.github.com/gists/" .. tostring(logcfg.gist) .. "/comments",
      json.encode({ body = "```\n" .. text:sub(1, 60000) .. "```" }),
      { ["Content-Type"] = "application/json", ["Accept"] = "application/vnd.github+json",
        ["Authorization"] = "Bearer " .. tostring(logcfg.token), ["X-GitHub-Api-Version"] = "2022-11-28" }
  end
  return logcfg.url, text,
    { ["Content-Type"] = "text/plain", ["X-Log-Token"] = logcfg.token or "", ["X-Install"] = logcfg.tag or "?" }
end

local function finish(req)
  local okc, code = pcall(req.response)
  code = okc and tonumber(code) or nil
  K.logStatus = (code and code >= 300) and ("failed: HTTP " .. code) or ("ok " .. (os.date("%H:%M") or ""))
  if logcfg.upload == "pastebin" then
    local ok, data = pcall(req.read, 512)
    if ok and type(data) == "string" and data:sub(1, 4) == "http" then
      K.lastPaste = data
      K.log("I", "log paste " .. data)
    end
  end
  pcall(req.close)
end

-- Called by the app's main loop (and by the crash screen with sync=true): sends queued
-- lines, one request at a time, at most every log_interval seconds (errors go out sooner).
function K.logTick(sync)
  local net = component.list("internet")()
  if not logcfg.upload or not net then return end
  if inflight then
    local ok, done = pcall(inflight.finishConnect)
    if not ok then
      local code = tostring(done):match("response code: (%d+)")
      K.logStatus = "failed: " .. (code and ("HTTP " .. code) or tostring(done):sub(1, 60))
      pcall(inflight.close); inflight = nil
    elseif done then finish(inflight); inflight = nil end
    if inflight and not sync then return end
  end
  local since = computer.uptime() - lastpost
  if not sync and since < logcfg.interval and not (wantpost and since > 10) then return end
  local url, body, headers = buildUpload(sync)
  if not url then return end
  lastpost = computer.uptime()
  local ok, req = pcall(invoke, net, "request", url, body, headers, "POST")
  if ok and req then inflight = req end
  if sync and inflight then
    local deadline = computer.uptime() + 8
    while computer.uptime() < deadline do
      local ok2, done = pcall(inflight.finishConnect)
      if not ok2 then break end
      if done then finish(inflight); break end
      K.sleep(0.1)
    end
    pcall(inflight.close); inflight = nil
  end
end

function K.loadLogConfig(s)
  if type(s) ~= "table" then return end
  local mode = s.log_upload
  if mode ~= "url" and mode ~= "gist" and mode ~= "pastebin" then mode = nil end
  if mode == "url" and (s.log_url or "") == "" then mode = nil end
  if mode == "gist" and (s.log_gist or "") == "" then mode = nil end
  local was = logcfg.upload
  logcfg.upload = mode
  logcfg.url, logcfg.gist, logcfg.token = s.log_url, s.log_gist, s.log_token
  local iv = tonumber(s.log_interval)
  logcfg.interval = (iv and iv > 0) and iv or (mode == "url" and 3 or 300)
  if mode and mode ~= was then
    upq, publog = {}, {}
    for _, line in ipairs(logbuf) do
      if not line:find("|D|", 1, true) then
        local pub = public(line)
        upq[#upq + 1] = pub
        publog[#publog + 1] = pub
      end
    end
    while #publog > 150 do table.remove(publog, 1) end
    wantpost = true
    K.logStatus = "waiting"
  end
  logcfg.chat = s.log_chat or "errors"
  logcfg.chatrange = tonumber(s.log_chat_range) or 8
  logcfg.debug = s.log_debug and true or false
  logcfg.tag = s.log_tag -- random per install (app sets it), never the computer's address
end

-------------------------------------------------------------------- screen
local gpu = component.list("gpu")()
local screen = component.list("screen")()
K.gpu, K.screen = gpu, screen
-- Resolution that fills the screen blocks without black bars. From OpenComputers'
-- ScreenRenderer: the drawable area is (blocks - 0.28125) per axis and a character is 8x16
-- pixels, so columns / rows = 2 * (bw - 0.28125) / (bh - 0.28125). An 8x6 wall gives 135x50.
-- fit = false uses the GPU's full resolution (160x50 with tier 3), letterboxed.
function K.fitScreen(fit)
  if not (gpu and screen) then return end
  local mw, mh = invoke(gpu, "maxResolution")
  local w, h = mw, mh
  local ok, bw, bh = pcall(invoke, screen, "getAspectRatio")
  if fit ~= false and ok and bw and bh then
    local ratio = 2 * (bw - 0.28125) / (bh - 0.28125)
    w = math.floor(mh * ratio + 0.5)
    if w > mw then w, h = mw, math.floor(mw / ratio + 0.5) end
    w, h = math.max(40, math.min(w, mw)), math.max(12, math.min(h, mh))
  end
  local cw, ch = invoke(gpu, "getResolution")
  if cw ~= w or ch ~= h then pcall(invoke, gpu, "setResolution", w, h) end
end
if gpu and screen then
  pcall(invoke, gpu, "bind", screen)
  K.fitScreen(true)
end

local function crash(err)
  K.log("X", "crash mem=" .. computer.freeMemory() .. "/" .. computer.totalMemory() .. " " .. tostring(err))
  pcall(K.logTick, true)
  if not (gpu and screen) then error(err, 0) end
  pcall(invoke, gpu, "setActiveBuffer", 0)
  local w, h = invoke(gpu, "getResolution")
  invoke(gpu, "setBackground", 0x1B1B1F)
  invoke(gpu, "setForeground", 0xF0F0F0)
  invoke(gpu, "fill", 1, 1, w, h, " ")
  invoke(gpu, "setBackground", 0xC0392B)
  invoke(gpu, "fill", 1, 1, w, 1, " ")
  invoke(gpu, "set", 3, 1, "Claude OS stopped with an error (also written to /claude/data/log.txt)")
  invoke(gpu, "setBackground", 0x1B1B1F)
  local y, i = 3, 1
  err = tostring(err)
  while i <= #err and y < h - 2 do
    local j = err:find("\n", i, true) or #err + 1
    local line = err:sub(i, j - 1)
    if #line < 500 then line = line:gsub("\t", "  ") end
    i = j + 1
    repeat
      invoke(gpu, "set", 3, y, unicode.sub(line, 1, w - 4))
      line = unicode.sub(line, w - 3)
      y = y + 1
    until line == "" or y >= h - 2
  end
  invoke(gpu, "setForeground", 0xD97757)
  invoke(gpu, "set", 3, h - 1, "[R] restart Claude OS    [S] shut down")
  while true do
    local sig = table.pack(computer.pullSignal())
    if sig[1] == "key_down" then
      local ch = string.char(sig[3] % 256):lower()
      if ch == "r" then computer.shutdown(true) end
      if ch == "s" then computer.shutdown() end
    end
  end
end

-------------------------------------------------------------------- boot
fs.remount()
fs.makeDirectory("/claude/data")
pcall(function() -- log sinks come from the settings file, so a crash during app start is still sent
  local s = fs.read("/claude/data/settings.json")
  if s then
    local st = require("json").decode(s)
    K.loadLogConfig(st)
    if st.fit_screen == false then K.fitScreen(false) end
  end
end)
local comps = {}
for addr, t in component.list() do comps[#comps + 1] = t .. ":" .. addr:sub(1, 4) end
table.sort(comps)
K.log("I", "boot v" .. K.version .. " " .. _VERSION .. " drv=" .. tostring(boot):sub(1, 8) .. " mem=" ..
  computer.freeMemory() .. "/" .. computer.totalMemory() .. " c=" .. table.concat(comps, ","))

local ok, err = xpcall(function()
  local app = require("app")
  app.main()
end, debug.traceback)
crash(ok and "app.main returned" or err)
