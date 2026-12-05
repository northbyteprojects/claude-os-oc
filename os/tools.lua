-- Client tools Claude can call, with their permission rules.
-- kinds: read (runs without asking), edit (files), exec (run_lua), call (component methods),
-- meta (task list, wait). Modes: default, acceptEdits, plan (read-only), bypass.
local json = require("json")
local net = require("net")
local fs = kernel.fs
local tools = {}

local A, O = json.array, json.object
local function str(d) return O({ type = "string", description = d }) end
local function int(d) return O({ type = "integer", description = d }) end
local function schema(props, req) return O({ type = "object", properties = O(props), required = A(req or {}) }) end

tools.defs = {
  { name = "list_files", kind = "read",
    description = "List a directory on this OpenComputers computer. Paths are absolute; / is the boot drive, /tmp the RAM disk, /mnt/<first 3+ characters of the drive's address>/ other drives and cassette tapes in Tape Drives (list_components shows where each one is). /home is the working folder.",
    input_schema = schema({ path = str("Directory, default /home") }) },
  { name = "read_file", kind = "read",
    description = "Read a text file, returned with line numbers. Long files are cut; use offset/limit to page.",
    input_schema = schema({ path = str("File path"), offset = int("First line, 1-based (default 1)"),
      limit = int("Number of lines (default 300)") }, { "path" }) },
  { name = "write_file", kind = "edit",
    description = "Create or overwrite a file with the given content (parent folders are created).",
    input_schema = schema({ path = str("File path"), content = str("Full new file content") }, { "path", "content" }) },
  { name = "edit_file", kind = "edit",
    description = "Replace exact text in a file. old_text must occur exactly once unless replace_all is true.",
    input_schema = schema({ path = str("File path"), old_text = str("Exact text to find"),
      new_text = str("Replacement"), replace_all = O({ type = "boolean", description = "Replace every occurrence" }) },
      { "path", "old_text", "new_text" }) },
  { name = "delete_path", kind = "edit",
    description = "Delete a file or a folder (with its contents).",
    input_schema = schema({ path = str("Path to delete") }, { "path" }) },
  { name = "run_lua", kind = "exec",
    description = "Run Lua (5.2/5.3) on this computer and return what it prints and returns. Available: string, table, math, os.time/clock/date, unicode, json.encode/decode, component (list, invoke, proxy, methods, doc, type), remote.workers() / remote.list(workerId) / remote.invoke('<worker>/<address>', method, ...) for worker computers, computer.uptime/freeMemory/totalMemory/energy/maxEnergy, fs.read/list/exists/isDirectory/size (read-only), sleep(seconds). Use it for loops over many machines or to compute things. Code that runs about 5 s without calling sleep() or a component is stopped by the machine. The internet card, EEPROM writes, raw calls on the boot drive and the API key/settings files are not available.",
    input_schema = schema({ code = str("Lua source; `return` values are shown") }, { "code" }) },
  { name = "list_components", kind = "read",
    description = "List the components attached to this computer (cards, screens, Adapters with the machines next to them, e.g. GregTech machines as gt_machine), including those of worker computers on the network (addresses like 3fa29c01/<address>). Returns type and full address.",
    input_schema = schema({ filter = str("Only types containing this text") }) },
  { name = "component_info", kind = "read",
    description = "Show the methods of one component with their documentation.",
    input_schema = schema({ address = str("Full address or a unique prefix (3+ characters)") }, { "address" }) },
  { name = "call_component", kind = "call",
    description = "Call a method of a component, e.g. read a GregTech machine through an Adapter (getSensorInformation, getEUStored, isMachineActive ...). Returns the results. The internet card, EEPROM writes and raw calls on the boot drive are refused.",
    input_schema = schema({ address = str("Full address or unique prefix"), method = str("Method name"),
      args = O({ type = "array", description = "Arguments in order", items = O({}) }) }, { "address", "method" }) },
  { name = "update_tasks", kind = "meta",
    description = "Replace the task list shown beside the chat. Use it for multi-step work: list the steps, keep exactly one in_progress, mark them completed as you go.",
    input_schema = schema({ tasks = O({ type = "array", items = schema({ content = str("Short imperative step"),
      status = O({ type = "string", enum = A({ "pending", "in_progress", "completed" }) }) }, { "content", "status" }) }) }, { "tasks" }) },
  { name = "wait", kind = "meta",
    description = "Wait some seconds (max 300), e.g. between readings when watching a machine.",
    input_schema = schema({ seconds = O({ type = "number", description = "Seconds to wait" }) }, { "seconds" }) },
}
local byName = {}
for _, d in ipairs(tools.defs) do byName[d.name] = d end
tools.byName = byName

-- Encoded once: the tools array must stay byte-identical for the prompt cache.
local encoded
function tools.json()
  if not encoded then
    local arr = A({})
    for i, d in ipairs(tools.defs) do
      arr[i] = O({ name = d.name, description = d.description, input_schema = d.input_schema,
        eager_input_streaming = true })
    end
    encoded = json.encode(arr)
  end
  return encoded
end

-------------------------------------------------------------------- helpers
local function abs(p)
  p = tostring(p or "/home")
  if p:sub(1, 1) ~= "/" then p = "/home/" .. p end
  return fs.canonical(p)
end

local function secret(p)
  p = abs(p):lower()
  return p:sub(1, 13) == "/claude/data/" and (p:find("key", 14, true) or p:find("settings", 14, true))
end
local function osFile(p)
  p = abs(p):lower()
  return p == "/init.lua" or (p:sub(1, 8) == "/claude/" and p:sub(1, 13) ~= "/claude/data/")
end

-- Components the tools may never use, in any permission mode (Bypass too):
--   internet card: it could send the key or anything else off the computer
--   EEPROM writes: could make the computer unbootable (/flash is the user's command)
--   raw calls on the boot drive: they would bypass the key and OS-file rules of the file tools
local EEPROM_WRITES = { set = true, setData = true, setLabel = true, makeReadonly = true }
local BOOT_INFO = { getLabel = true, spaceUsed = true, spaceTotal = true, isReadOnly = true, exists = true,
  isDirectory = true, list = true, size = true, lastModified = true }
function tools.guard(addr, method)
  local ok, t = pcall(component.type, addr)
  t = ok and t or nil
  if t == "internet" then return "the internet card is reserved for Claude OS itself" end
  if t == "eeprom" and EEPROM_WRITES[method] then return "writing the EEPROM is reserved for the user (/flash)" end
  if t == "filesystem" and addr == fs.resolve("/") and not BOOT_INFO[method] then
    return "raw file access to the boot drive (/) is not allowed; use the file tools (or fs.read in Lua)"
  end
end

-- Worker components: the worker refuses these too; checked here first.
local REMOTE_DENY = { internet = true, modem = true, tunnel = true, computer = true }
function tools.remoteGuard(ctype, method)
  if REMOTE_DENY[ctype] then return "a worker's " .. ctype .. " is not available to the tools" end
  if ctype == "eeprom" and EEPROM_WRITES[method] then return "writing a worker's EEPROM is not allowed" end
end

-- Type of a remote component from the cache (no network traffic), or nil.
local function remoteType(addr)
  local wp, cp = tostring(addr):match("^(%x+)/(.*)$")
  if not wp then return nil end
  local w = net.worker(wp)
  if not (w and w.comps) then return nil end
  local found
  for _, c in ipairs(w.comps) do
    if c.addr:sub(1, #cp) == cp then
      if found then return nil end
      found = c
    end
  end
  return found and found.type
end
local function isRemote(addr) return tostring(addr):find("/", 1, true) ~= nil end

local function guardedInvoke(addr, method, ...)
  local why = tools.guard(addr, method)
  if why then error(why, 2) end
  return component.invoke(addr, method, ...)
end

local function guardedProxy(addr)
  local t = component.type(addr)
  if not t then return nil, "no such component" end
  local p = { address = addr, type = t, slot = component.slot(addr) }
  for name in pairs(component.methods(addr)) do
    p[name] = function(...) return guardedInvoke(addr, name, ...) end
  end
  return p
end

local function guardedRead(path)
  if secret(path) then return nil, "the API key and settings are off limits" end
  return fs.read(path)
end

-- Compact, bounded rendering of Lua values.
function tools.dump(v, maxlen)
  maxlen = maxlen or 8000
  local out, n = {}, 0
  local function put(s)
    if n > maxlen then return end
    out[#out + 1] = s; n = n + #s
  end
  local function rec(x, depth, ind)
    local t = type(x)
    if t == "string" then put(string.format("%q", x))
    elseif t ~= "table" then put(tostring(x))
    elseif depth > 6 then put("{...}")
    else
      local keys, arr = {}, #x
      for k in pairs(x) do
        if not (type(k) == "number" and k >= 1 and k <= arr and k % 1 == 0) then keys[#keys + 1] = k end
      end
      table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
      local simple = #keys == 0 and arr <= 12
      put("{")
      for i = 1, arr do
        put(simple and "" or "\n" .. ind .. "  ")
        rec(x[i], depth + 1, ind .. "  ")
        put(",")
        if n > maxlen then break end
      end
      for _, k in ipairs(keys) do
        put("\n" .. ind .. "  ")
        if type(k) == "string" and k:match("^[%a_][%w_]*$") then put(k) else put("["); rec(k, 7, ""); put("]") end
        put(" = ")
        rec(x[k], depth + 1, ind .. "  ")
        put(",")
        if n > maxlen then break end
      end
      put(simple and "}" or "\n" .. ind .. "}")
    end
  end
  rec(v, 1, "")
  local s = table.concat(out)
  if #s > maxlen then s = s:sub(1, maxlen) .. "\n...(cut)" end
  return s
end

function tools.resolve(addr)
  addr = tostring(addr or "")
  if #addr < 3 then return nil, "address too short" end
  local found
  for a in component.list() do
    if a:sub(1, #addr) == addr then
      if found then return nil, "address prefix " .. addr .. " is not unique" end
      found = a
    end
  end
  if not found then return nil, "no component with address " .. addr end
  return found
end

local function readLike(method)
  return method:match("^get") or method:match("^is") or method:match("^has") or method:match("^list")
    or method:match("^count") or method:match("^can")
end

-- Checks inputs against the schema (eager input streaming means the API does not).
function tools.validate(name, input)
  local d = byName[name]
  if not d then return "unknown tool " .. tostring(name) end
  if type(input) ~= "table" then return "input is not an object" end
  local props, req = d.input_schema.properties, d.input_schema.required
  for _, k in ipairs(req) do if input[k] == nil or input[k] == json.null then return "missing " .. k end end
  for k, v in pairs(input) do
    local p = props[k]
    if p and v ~= json.null then
      local t = p.type
      local ok = (t == "string" and type(v) == "string") or (t == "boolean" and type(v) == "boolean")
        or ((t == "integer" or t == "number") and type(v) == "number")
        or (t == "array" and type(v) == "table") or (t == "object" and type(v) == "table")
      if not ok then return k .. " should be " .. t end
    end
  end
end

-- "allow", "ask" or "deny", plus a reason for deny/ask.
function tools.permission(name, input, mode, conv, settings)
  local d = byName[name]
  if not d then return "deny", "unknown tool" end
  local kind = d.kind
  if (name == "read_file" or name == "list_files") and secret(input.path) then
    return "deny", "the API key and settings are off limits"
  end
  if kind == "read" or kind == "meta" then return "allow" end
  if name == "call_component" and isRemote(input.address) then
    local t = remoteType(input.address)
    local why = t and tools.remoteGuard(t, tostring(input.method))
    if why then return "deny", why end
  elseif name == "call_component" then
    local addr, rerr = tools.resolve(input.address)
    if not addr then return "deny", rerr end
    local why = tools.guard(addr, tostring(input.method))
    if why then return "deny", why end
  end
  if name == "call_component" and settings.auto_read_calls and readLike(tostring(input.method)) and mode ~= "plan" then
    return "allow"
  end
  if mode == "plan" then return "deny", "plan mode is read-only; describe the change instead" end
  local path = input.path
  if kind == "edit" and secret(path) then return "deny", "the API key and settings are off limits" end
  if mode == "bypass" then return "allow" end
  if kind == "edit" and osFile(path) then return "ask", "this is a Claude OS file" end
  if conv.allow[name] then return "allow" end
  if kind == "edit" and mode == "acceptEdits" then return "allow" end
  return "ask"
end

-- One-line description for the chat ("Read(/home/x.lua)").
function tools.summary(name, input)
  input = type(input) == "table" and input or {}
  local function s(v, n) v = tostring(v or ""); n = n or 60; if #v > n then v = v:sub(1, n - 1) .. "…" end; return v end
  if name == "list_files" then return "List(" .. s(input.path or "/home") .. ")"
  elseif name == "read_file" then return "Read(" .. s(input.path) .. (input.offset and (":" .. s(input.offset)) or "") .. ")"
  elseif name == "write_file" then return "Write(" .. s(input.path) .. ", " .. #tostring(input.content or "") .. " B)"
  elseif name == "edit_file" then return "Edit(" .. s(input.path) .. ")"
  elseif name == "delete_path" then return "Delete(" .. s(input.path) .. ")"
  elseif name == "run_lua" then
    local code = tostring(input.code or "")
    local first = code:sub(1, (code:find("\n", 1, true) or #code + 1) - 1)
    return "Lua(" .. s(first, 70) .. ")"
  elseif name == "list_components" then return "Components(" .. s(input.filter or "") .. ")"
  elseif name == "component_info" then return "Info(" .. s(input.address, 12) .. ")"
  elseif name == "call_component" then
    local ok, t
    if isRemote(input.address) then ok, t = true, remoteType(input.address) or s(input.address, 12)
    else ok, t = pcall(component.type, tools.resolve(input.address) or "") end
    return "Call(" .. (ok and t or s(input.address, 10)) .. "." .. s(input.method, 40) .. ")"
  elseif name == "update_tasks" then return "Tasks(" .. #(input.tasks or {}) .. ")"
  elseif name == "wait" then return "Wait(" .. s(input.seconds) .. " s)"
  end
  return name
end

-------------------------------------------------------------------- implementations
local impl = {}

function impl.list_files(input)
  local p = abs(input.path)
  if not fs.isDirectory(p) then return "not a directory: " .. p, true end
  local names = fs.list(p) or {}
  local out = { p .. ":" }
  for _, name in ipairs(names) do
    if name:sub(-1) == "/" then out[#out + 1] = "  " .. name
    else out[#out + 1] = string.format("  %-40s %d B", name, fs.size(p .. "/" .. name) or 0) end
  end
  if #names == 0 then out[#out + 1] = "  (empty)" end
  return table.concat(out, "\n")
end

function impl.read_file(input, ctx)
  local p = abs(input.path)
  if fs.isDirectory(p) then return p .. " is a directory", true end
  local data, err = fs.read(p)
  if not data then return "cannot read " .. p .. ": " .. tostring(err), true end
  local offset = math.max(1, math.floor(tonumber(input.offset) or 1))
  local limit = math.max(1, math.floor(tonumber(input.limit) or 300))
  local out, lineNo, i, budget = {}, 0, 1, ctx.max
  while i <= #data do
    local j = data:find("\n", i, true) or #data + 1
    lineNo = lineNo + 1
    if lineNo >= offset and lineNo < offset + limit and budget > 0 then
      local l = string.format("%5d  %s", lineNo, data:sub(i, j - 1))
      out[#out + 1] = l
      budget = budget - #l - 1
      if budget <= 0 then out[#out + 1] = "...(cut at the size limit; read on with offset=" .. (lineNo + 1) .. ")" end
    end
    i = j + 1
  end
  if #out == 0 then return string.format("%s has %d lines (%d B); nothing at offset %d", p, lineNo, #data, offset) end
  table.insert(out, 1, string.format("%s (%d lines, %d B)", p, lineNo, #data))
  return table.concat(out, "\n")
end

function impl.write_file(input)
  local p = abs(input.path)
  local ok, err = fs.write(p, input.content)
  if not ok then return "write failed: " .. tostring(err), true end
  return "wrote " .. #input.content .. " B to " .. p
end

function impl.edit_file(input)
  local p = abs(input.path)
  local data, err = fs.read(p)
  if not data then return "cannot read " .. p .. ": " .. tostring(err), true end
  local old, new = input.old_text, input.new_text
  if old == "" then return "old_text is empty", true end
  local parts, count, i = {}, 0, 1
  while true do
    local a = data:find(old, i, true)
    if not a then break end
    count = count + 1
    parts[#parts + 1] = data:sub(i, a - 1)
    parts[#parts + 1] = new
    i = a + #old
    if not input.replace_all then break end
  end
  if count == 0 then return "old_text not found in " .. p, true end
  if not input.replace_all and data:find(old, i, true) then
    return "old_text occurs more than once in " .. p .. "; add context or set replace_all", true
  end
  parts[#parts + 1] = data:sub(i)
  local ok, err2 = fs.write(p, table.concat(parts))
  if not ok then return "write failed: " .. tostring(err2), true end
  return "replaced " .. count .. " occurrence(s) in " .. p
end

function impl.delete_path(input)
  local p = abs(input.path)
  if p == "/" then return "refusing to delete /", true end
  if not fs.exists(p) then return "no such path: " .. p, true end
  local ok, err = fs.remove(p)
  if not ok then return "delete failed: " .. tostring(err), true end
  return "deleted " .. p
end

local SLEEP = {}
function impl.run_lua(input, ctx)
  local out, outn = {}, 0
  local function print_(...)
    local t = table.pack(...)
    for k = 1, t.n do t[k] = tostring(t[k]) end
    local l = table.concat(t, "\t")
    outn = outn + #l
    if outn < ctx.max then out[#out + 1] = l end
  end
  local function copy(t) local c = {}; for k, v in pairs(t) do c[k] = v end; return c end
  local env
  env = {
    print = print_, tostring = tostring, tonumber = tonumber, type = type, pairs = pairs, ipairs = ipairs,
    next = next, select = select, pcall = pcall, xpcall = xpcall, error = error, assert = assert,
    unpack = table.unpack, setmetatable = setmetatable, getmetatable = getmetatable, rawget = rawget,
    rawset = rawset, rawequal = rawequal, rawlen = rawlen, _VERSION = _VERSION,
    string = copy(string), table = copy(table), math = copy(math), unicode = copy(unicode),
    os = { time = os.time, clock = os.clock, date = os.date },
    json = { encode = json.encode, decode = json.decode, null = json.null },
    component = { list = component.list, invoke = guardedInvoke, proxy = guardedProxy,
      type = component.type, methods = component.methods, doc = component.doc, slot = component.slot,
      fields = component.fields },
    computer = { uptime = computer.uptime, freeMemory = computer.freeMemory, totalMemory = computer.totalMemory,
      energy = computer.energy, maxEnergy = computer.maxEnergy, address = computer.address },
    fs = { read = guardedRead, list = fs.list, exists = fs.exists, isDirectory = fs.isDirectory, size = fs.size },
    sleep = function(s) coroutine.yield(SLEEP, tonumber(s) or 0) end,
    remote = {
      workers = function()
        local out = {}
        for _, w in ipairs(net.ensure(ctx.wait) or {}) do out[#out + 1] = { id = w.id, name = w.name, components = w.n } end
        return out
      end,
      list = function(id)
        local w = net.worker(tostring(id or ""))
        if not w then return nil, "no such worker" end
        local list, err = net.components(w, ctx.wait)
        if not list then return nil, err end
        local out = {}
        for _, c in ipairs(list) do out[#out + 1] = { address = w.id .. "/" .. c.addr, type = c.type } end
        return out
      end,
      invoke = function(addr, method, ...)
        local w, caddr, ctype = net.resolve(tostring(addr), ctx.wait)
        if not w then error(caddr, 2) end
        local why = tools.remoteGuard(ctype, method)
        if why then error(why, 2) end
        local ok, v = net.invoke(w, caddr, method, table.pack(...), ctx.wait)
        if not ok then error(v, 2) end
        return table.unpack(v, 1, v.n or #v)
      end,
    },
    coroutine = copy(coroutine),
  }
  env._G = env
  env.load = function(src, name) return load(src, name or "=chunk", "t", env) end
  local fn, err = load(input.code, "=run_lua", "t", env)
  if not fn then return "syntax error: " .. tostring(err), true end
  local co = coroutine.create(fn)
  local t0 = computer.uptime()
  local res = table.pack(coroutine.resume(co))
  while true do
    if not res[1] then
      ctx.wait(0) -- the machine may have stopped the code for running too long: yield now
      out[#out + 1] = "error: " .. tostring(res[2])
      return table.concat(out, "\n"), true
    end
    if coroutine.status(co) == "dead" then break end
    if res[2] == SLEEP then
      ctx.wait(math.max(0, math.min(res[3] or 0, 300)))
      if ctx.cancelled() then return table.concat(out, "\n") .. "\n(cancelled)", true end
      if computer.uptime() - t0 > 600 then return table.concat(out, "\n") .. "\n(stopped after 600 s)", true end
    else
      ctx.wait(0)
    end
    res = table.pack(coroutine.resume(co))
  end
  ctx.wait(0)
  local text = table.concat(out, "\n")
  if res.n > 1 then
    local rv = {}
    for k = 2, res.n do rv[#rv + 1] = tools.dump(res[k], math.floor(ctx.max / 2)) end
    text = text .. (text ~= "" and "\n" or "") .. "returned: " .. table.concat(rv, ", ")
  end
  if text == "" then text = "(no output)" end
  return text
end

function impl.list_components(input, ctx)
  local filter = input.filter and tostring(input.filter):lower() or nil
  local rows = {}
  for addr, t in component.list() do
    if not filter or t:lower():find(filter, 1, true) then
      local slot = component.slot(addr)
      local where = ""
      if t == "tape_drive" then
        for _, m in ipairs(fs.mounts()) do
          if m.addr == addr then where = "  (cassette tape, files at " .. m.path .. "; raw bytes via its methods would damage the files)" end
        end
      end
      if t == "filesystem" then
        for _, m in ipairs(fs.mounts()) do
          if m.addr == addr then
            where = m.path == "/" and "  (boot drive, files at /)" or m.path == "/tmp/" and "  (RAM disk, files at /tmp/)"
              or ("  (files at " .. m.path .. ")")
          end
        end
      end
      rows[#rows + 1] = string.format("%-24s %s%s%s", t, addr, (slot and slot >= 0) and (" slot " .. slot) or "", where)
    end
  end
  table.sort(rows)
  if #rows == 0 then rows[1] = "(no local components" .. (filter and (" matching " .. filter) or "") .. ")" end
  if net.available() and ctx then
    local workers = net.ensure(ctx.wait) or {}
    for _, w in ipairs(workers) do
      local list, err = net.components(w, ctx.wait)
      rows[#rows + 1] = string.format("-- worker %s (%s): %s", w.name, w.id, list and (#list .. " components") or tostring(err))
      for _, c in ipairs(list or {}) do
        if not filter or c.type:lower():find(filter, 1, true) then
          rows[#rows + 1] = string.format("%-24s %s/%s", c.type, w.id, c.addr)
        end
      end
    end
    if #workers == 0 then rows[#rows + 1] = "-- no worker computers answered on the network" end
  end
  return table.concat(rows, "\n")
end

function impl.component_info(input, ctx)
  if isRemote(input.address) then
    local w, caddr, ctype = net.resolve(input.address, ctx.wait)
    if not w then return caddr, true end
    local ok, v = net.request(w.addr, "info", caddr, nil, nil, ctx.wait, 10)
    if not ok then return "error: " .. tostring(v), true end
    local ms = type(v) == "table" and v.methods or {}
    table.sort(ms, function(x, y) return tostring(x[1]) < tostring(y[1]) end)
    local out = { ctype .. " " .. w.id .. "/" .. caddr .. " on worker " .. w.name .. " (" .. #ms .. " methods)" }
    for _, m in ipairs(ms) do
      out[#out + 1] = "  " .. tostring(m[1]) .. ((m[3] and m[3] ~= "") and (": " .. tostring(m[3])) or "")
    end
    return table.concat(out, "\n")
  end
  local addr, err = tools.resolve(input.address)
  if not addr then return err, true end
  local methods = component.methods(addr)
  local names = {}
  for m in pairs(methods) do names[#names + 1] = m end
  table.sort(names)
  local out = { component.type(addr) .. " " .. addr .. " (" .. #names .. " methods)" }
  local size = 0
  for _, m in ipairs(names) do
    local ok, doc = pcall(component.doc, addr, m)
    doc = ok and doc or ""
    if #doc > 200 then doc = doc:sub(1, 199) .. "…" end
    local l = "  " .. m .. (doc ~= "" and (": " .. doc) or "")
    size = size + #l
    if size > ctx.max then out[#out + 1] = "  ...(" .. (#names - #out + 1) .. " more)"; break end
    out[#out + 1] = l
  end
  return table.concat(out, "\n")
end

function impl.call_component(input, ctx)
  if isRemote(input.address) then
    local w, caddr, ctype = net.resolve(input.address, ctx.wait)
    if not w then return caddr, true end
    local why = tools.remoteGuard(ctype, input.method)
    if why then return "not allowed: " .. why, true end
    local args = {}
    if type(input.args) == "table" then
      for k = 1, #input.args do
        local v = input.args[k]
        if v ~= json.null then args[k] = v end
      end
      args.n = #input.args
    end
    local ok, v = net.invoke(w, caddr, input.method, args, ctx.wait)
    if not ok then return "error: " .. tostring(v), true end
    if type(v) ~= "table" or (v.n or 0) == 0 then return "(no results)" end
    local out = {}
    for k = 1, v.n do out[#out + 1] = tools.dump(v[k], ctx.max) end
    return table.concat(out, "\n")
  end
  local addr, err = tools.resolve(input.address)
  if not addr then return err, true end
  local args = {}
  local n = 0
  if type(input.args) == "table" then
    n = #input.args
    for k = 1, n do
      local v = input.args[k]
      if v == json.null then v = nil end
      args[k] = v
    end
  end
  local why = tools.guard(addr, input.method)
  if why then return "not allowed: " .. why, true end
  local r = table.pack(pcall(component.invoke, addr, input.method, table.unpack(args, 1, n)))
  if not r[1] then return "error: " .. tostring(r[2]), true end
  if r.n == 1 then return "(no results)" end
  local out = {}
  for k = 2, r.n do out[#out + 1] = tools.dump(r[k], ctx.max) end
  return table.concat(out, "\n")
end

function impl.update_tasks(input, ctx)
  local list = {}
  for _, t in ipairs(input.tasks) do
    if type(t) == "table" and type(t.content) == "string" then
      local st = (t.status == "in_progress" or t.status == "completed") and t.status or "pending"
      list[#list + 1] = { content = t.content, status = st }
    end
  end
  ctx.conv.tasks = list
  local done = 0
  for _, t in ipairs(list) do if t.status == "completed" then done = done + 1 end end
  return string.format("task list updated: %d/%d completed", done, #list)
end

function impl.wait(input, ctx)
  local s = math.max(0, math.min(tonumber(input.seconds) or 0, 300))
  local t0 = computer.uptime()
  while computer.uptime() - t0 < s do
    ctx.wait(math.min(1, s - (computer.uptime() - t0)))
    if ctx.cancelled() then return "wait cancelled after " .. math.floor(computer.uptime() - t0) .. " s" end
  end
  return "waited " .. s .. " s"
end

-- Runs a tool. ctx = { conv, settings, wait(seconds), cancelled() }. Returns text, isError.
function tools.run(name, input, ctx)
  local f = impl[name]
  if not f then return "unknown tool " .. tostring(name), true end
  ctx.max = math.floor((ctx.settings.tool_result_kb or 8) * 1024)
  local ok, text, isErr = pcall(f, input, ctx)
  if name == "run_lua" or name == "call_component" then
    -- the code may have changed the GPU's active buffer, colours, palette or resolution
    local gfx = require("gfx")
    if gfx.repair() == "resized" then kernel.fitScreen(ctx.settings.fit_screen); gfx.init() end
  end
  if not ok then return "tool failed: " .. tostring(text), true end
  text = tostring(text)
  if #text > ctx.max + 200 then text = text:sub(1, ctx.max) .. "\n...(cut to " .. ctx.max .. " B)" end
  return text, isErr and true or false
end

return tools
