-- Settings, conversations and the API key, under /claude/data/.
--
-- A conversation file (chats/<id>.chat) is line based so that loading is cheap and every
-- message comes back byte-identical (the prompt cache and preserved thinking need the
-- exact bytes that were sent before):
--   H <json header: id, title, created, updated, model, system, usage, cost, tasks, allow>
--   M <the message exactly as sent to the API>
--   V <json array: what the screen shows for that message>
-- JSON never contains a raw newline, so lines split cleanly.
local json = require("json")
local fs = kernel.fs
local store = {}
local DIR = "/claude/data/"
local CHATS = DIR .. "chats/"

store.defaults = {
  model = "claude-opus-5-5", effort = "high", max_tokens = 32000, show_thinking = false,
  fallbacks = true, mode = "default", auto_read_calls = true, history_kb = 0, auto_compact = true,
  tool_result_kb = 8, system_prompt = "", sidebar = true, tasks_panel = true, fit_screen = true,
  log_chat = "errors", log_chat_range = 8, log_upload = "off", log_url = "", log_gist = "",
  log_token = "", log_interval = 0, log_debug = false, credit_usd = 0, credit_spent = 0,
  update_url = "https://raw.githubusercontent.com/northbyteprojects/claude-os-oc/main/os/",
}

function store.loadSettings()
  local s = {}
  local data = fs.read(DIR .. "settings.json")
  if data then
    local ok, v = pcall(json.decode, data)
    if ok and type(v) == "table" then s = v end
  end
  if not s.settings_v then -- 1.0 saved its 128 KB default; now 0 = sized from the RAM
    if s.history_kb == 128 or s.history_kb == 96 then s.history_kb = 0 end
    s.settings_v = 2
  end
  for k, v in pairs(store.defaults) do if s[k] == nil then s[k] = v end end
  return s
end

function store.saveSettings(s)
  local t = json.object({})
  for k, v in pairs(s) do t[k] = v end
  fs.writeSafe(DIR .. "settings.json", json.encode(t))
  kernel.loadLogConfig(s)
end

-------------------------------------------------------------------- key
local function hex(s) return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end)) end
local function unhex(h) return (h:gsub("%x%x", function(x) return string.char(tonumber(x, 16)) end)) end

function store.dataCard()
  local a = component.list("data")()
  if not a then return nil end
  local p = component.proxy(a)
  if not p.encrypt then return nil, "tier 1" end
  return p
end

local function derive(card, pass, salt)
  local k = card.sha256(pass .. salt)
  for _ = 1, 200 do k = card.sha256(k .. pass .. salt) end
  return k:sub(1, 16)
end

-- "plain", "aes" or nil when no key is stored.
function store.keyKind()
  if fs.exists(DIR .. "key.aes") then return "aes" end
  if fs.exists(DIR .. "key.txt") then return "plain" end
  return nil
end

function store.saveKey(key, pass)
  if pass and pass ~= "" then
    local card, why = store.dataCard()
    if not card then return nil, "needs a tier 2 or 3 Data Card" .. (why and " (found " .. why .. ")" or "") end
    local salt, iv = card.random(16), card.random(16)
    local enc = card.encrypt(key, derive(card, pass, salt), iv)
    local ok, err = fs.writeSafe(DIR .. "key.aes", "CLAUDEKEY1\n" .. hex(salt) .. "\n" .. hex(iv) .. "\n" .. hex(enc) .. "\n")
    if not ok then return nil, err end
    fs.remove(DIR .. "key.txt")
    return true
  end
  local ok, err = fs.writeSafe(DIR .. "key.txt", key)
  if not ok then return nil, err end
  fs.remove(DIR .. "key.aes")
  return true
end

function store.readKey(pass)
  local plain = fs.read(DIR .. "key.txt")
  if plain then return (plain:gsub("%s+", "")) end
  local data = fs.read(DIR .. "key.aes")
  if not data then return nil, "no key" end
  local card = store.dataCard()
  if not card then return nil, "the key is encrypted and no tier 2+ Data Card is installed" end
  local tag, salt, iv, enc = data:match("^(%S+)\n(%x+)\n(%x+)\n(%x+)")
  if tag ~= "CLAUDEKEY1" then return nil, "key file damaged" end
  local ok, key = pcall(card.decrypt, unhex(enc), derive(card, pass or "", unhex(salt)), unhex(iv))
  if not ok or type(key) ~= "string" or key:sub(1, 7) ~= "sk-ant-" then return nil, "wrong passphrase" end
  return key
end

function store.forgetKey()
  fs.remove(DIR .. "key.txt"); fs.remove(DIR .. "key.aes")
end

-------------------------------------------------------------------- conversations
local function newId()
  return string.format("c%.0f%03d", os.time() or 0, math.floor(computer.uptime() * 1000) % 1000)
end

function store.newConv(settings, system)
  return {
    id = newId(), title = "New chat", created = os.time(), updated = os.time(),
    model = settings.model, system = system, usage = {}, cost = 0, tasks = {}, allow = {},
    msgs = {}, bytes = 0,
  }
end

-- Message entry: { role = "user"|"assistant"|"system", json = <encoded message>, view = {...} }
function store.addMsg(conv, role, msg, view)
  local enc = type(msg) == "string" and msg or json.encode(msg)
  local m = { role = role, json = enc, view = view or {} }
  conv.msgs[#conv.msgs + 1] = m
  conv.bytes = (conv.bytes or 0) + #enc
  return m
end

local function header(conv)
  return json.encode(json.object({
    id = conv.id, title = conv.title, created = conv.created, updated = conv.updated,
    model = conv.model, system = conv.system, usage = json.object(conv.usage),
    cost = conv.cost, tasks = json.array(conv.tasks), allow = json.object(conv.allow),
  }))
end

local function viewJson(view)
  local out = json.array({})
  for i, it in ipairs(view) do
    local c = json.object({})
    for k, v in pairs(it) do
      if type(k) == "string" and k:sub(1, 1) ~= "_" then c[k] = v end
    end
    out[i] = c
  end
  return json.encode(out)
end

function store.save(conv)
  conv.updated = os.time()
  local parts = { "H ", header(conv), "\n" }
  for _, m in ipairs(conv.msgs) do
    parts[#parts + 1] = "M "; parts[#parts + 1] = m.json; parts[#parts + 1] = "\n"
    parts[#parts + 1] = "V "; parts[#parts + 1] = viewJson(m.view); parts[#parts + 1] = "\n"
  end
  local ok, err = fs.writeSafe(CHATS .. conv.id .. ".chat", table.concat(parts))
  if not ok then kernel.log("E", "save " .. conv.id .. ": " .. tostring(err)) end
  store.touchIndex(conv)
  return ok, err
end

-- Appends messages first..last (what the screen showed for them) to chats/<id>.archive
-- before compaction or trimming removes them, so nothing is lost for good.
function store.archive(conv, msgs, first, last)
  local parts = {}
  for i = first, last do
    local m = msgs[i]
    if m and #m.view > 0 then parts[#parts + 1] = "V " .. viewJson(m.view) .. "\n" end
    if i % 50 == 0 then kernel.yield() end
  end
  if #parts > 0 then fs.write(CHATS .. conv.id .. ".archive", table.concat(parts), true) end
end

function store.load(id)
  local data, err = fs.read(CHATS .. id .. ".chat")
  if not data then return nil, err end
  local conv, i, last = nil, 1, nil
  while i <= #data do
    local j = data:find("\n", i, true) or #data + 1
    local kind, body = data:sub(i, i), data:sub(i + 2, j - 1)
    i = j + 1
    if kind == "H" then
      local h = json.decode(body)
      conv = { id = h.id, title = h.title, created = h.created, updated = h.updated, model = h.model,
        system = h.system, usage = {}, cost = h.cost or 0, tasks = {}, allow = {}, msgs = {}, bytes = 0 }
      for k, v in pairs(h.usage or {}) do conv.usage[k] = v end
      for _, t in ipairs(h.tasks or {}) do conv.tasks[#conv.tasks + 1] = { content = t.content, status = t.status } end
      for k, v in pairs(h.allow or {}) do conv.allow[k] = v end
    elseif kind == "M" and conv then
      -- keys are sorted, so the top-level "role" is the last one (inside strings quotes are escaped)
      local role, at = nil, 1
      while true do
        local a = body:find('"role":"', at, true)
        if not a then break end
        local e = body:find('"', a + 8, true)
        role, at = body:sub(a + 8, (e or a + 8) - 1), a + 8
      end
      role = role or "user"
      last = store.addMsg(conv, role, body, {})
    elseif kind == "V" and last then
      local ok, v = pcall(json.decode, body)
      if ok and type(v) == "table" then
        for _, it in ipairs(v) do
          local c = {}
          for k2, v2 in pairs(it) do c[k2] = v2 end
          last.view[#last.view + 1] = c
        end
      end
    end
    if i % 20000 < 200 then kernel.yield() end
  end
  if not conv then return nil, "bad chat file" end
  return conv
end

function store.list()
  local data = fs.read(CHATS .. "index.json")
  if data then
    local ok, v = pcall(json.decode, data)
    if ok and type(v) == "table" then
      local out = {}
      for _, e in ipairs(v) do out[#out + 1] = { id = e.id, title = e.title, updated = e.updated, cost = e.cost } end
      return out
    end
  end
  -- rebuild from the files
  local out = {}
  for _, name in ipairs(fs.list(CHATS) or {}) do
    local id = name:match("^(c%d+)%.chat$")
    if id then out[#out + 1] = { id = id, title = id, updated = 0, cost = 0 } end
  end
  return out
end

local function saveIndex(list)
  table.sort(list, function(a, b) return (a.updated or 0) > (b.updated or 0) end)
  local arr = json.array({})
  for i, e in ipairs(list) do
    arr[i] = json.object({ id = e.id, title = e.title, updated = e.updated, cost = e.cost })
  end
  fs.writeSafe(CHATS .. "index.json", json.encode(arr))
end

function store.touchIndex(conv)
  local list = store.list()
  local found
  for _, e in ipairs(list) do
    if e.id == conv.id then found = e end
  end
  if not found then found = { id = conv.id }; list[#list + 1] = found end
  found.title, found.updated, found.cost = conv.title, conv.updated, conv.cost
  saveIndex(list)
  return list
end

function store.delete(id)
  fs.remove(CHATS .. id .. ".chat")
  fs.remove(CHATS .. id .. ".archive")
  local list = store.list()
  for i = #list, 1, -1 do if list[i].id == id then table.remove(list, i) end end
  saveIndex(list)
  return list
end

return store
