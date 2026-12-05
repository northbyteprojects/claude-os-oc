-- First-run setup, API key entry/check, key encryption, and writing our BIOS.
-- These screens run their own small loops (the app's loop is paused while they show).
local gfx = require("gfx")
local edit = require("edit")
local store = require("store")
local http = require("http")
local api = require("api")
local fs = kernel.fs
local setup = {}
local c = gfx.c

local MOD = { [42] = "shift", [54] = "shift", [29] = "ctrl", [157] = "ctrl", [56] = "alt", [184] = "alt" }

local function wrap(text, w)
  local ui = require("ui")
  return ui.wrap(text, w)
end

-- Draws a full-screen page. body: array of strings or {text, colour}.
local function page(title, body, field, footer)
  local W, H = gfx.W, gfx.H
  gfx.clear(c.bg)
  gfx.fill(1, 1, W, 1, c.side)
  gfx.text(3, 1, "✻ Claude OS setup", c.accent, c.side)
  local w = math.min(W - 8, 110)
  local x = math.floor((W - w) / 2) + 1
  local y = 4
  gfx.text(x, y, title, c.white, c.bg)
  y = y + 2
  for _, b in ipairs(body) do
    local text, col = b, c.text
    if type(b) == "table" then text, col = b[1], b[2] end
    for _, l in ipairs(wrap(text, w)) do
      if y < H - 6 then gfx.text(x, y, l, col, c.bg) end
      y = y + 1
    end
  end
  if field then
    y = math.min(y + 1, H - 5)
    gfx.text(x, y, field.label, c.dim, c.bg)
    gfx.fill(x, y + 1, w, 1, c.panel)
    local rows, _, cx = field.ed:layout(w - 2)
    local r = rows[#rows] or ""
    gfx.text(x + 1, y + 1, r, c.white, c.panel, w - 2)
    gfx.text(x + 1 + math.min(cx, w - 3), y + 1, " ", c.bg, c.white)
  end
  gfx.text(x, H - 2, footer or "Enter: continue    Ctrl+C: cancel    Shift+Insert: paste", c.dim, c.bg)
  gfx.present()
end

-- Text prompt. Returns the text, or nil on Ctrl+C (OpenComputers never sends Esc).
function setup.ask(title, body, label, mask, initial)
  local ed = edit.new({ mask = mask })
  if initial then ed:set(initial) end
  local mods = {}
  while true do
    page(title, body, { label = label, ed = ed })
    local sig = kernel.pull(1)
    if sig then
      local ev = sig[1]
      if ev == "key_down" then
        local ch, code = sig[3] or 0, sig[4] or 0
        if MOD[code] then mods[MOD[code]] = true
        elseif code == 1 or ch == 3 then return nil
        elseif ed:key(ch, code, mods) == "submit" then return ed:text() end
      elseif ev == "key_up" then
        if MOD[sig[4] or 0] then mods[MOD[sig[4]]] = nil end
      elseif ev == "clipboard" then
        ed:insert(sig[3])
      end
    end
  end
end

function setup.yesno(title, body)
  while true do
    page(title, body, nil, "Y: yes    N / Ctrl+C: no")
    local sig = kernel.pull(1)
    if sig and sig[1] == "key_down" then
      local k = string.char((sig[3] or 0) % 256):lower()
      if k == "y" then return true end
      if k == "n" or sig[4] == 1 or sig[3] == 3 then return false end
    elseif sig and sig[1] == "touch" then
      -- a click anywhere counts as no; keyboard needed for yes
    end
  end
end

local function info(title, body)
  page(title, body, nil, "Press any key")
  while true do
    local sig = kernel.pull(1)
    if sig and (sig[1] == "key_down" or sig[1] == "touch") then return end
  end
end

-------------------------------------------------------------------- checks
local function checks()
  local out = {}
  local function row(ok, text) out[#out + 1] = { (ok and "  ✔ " or "  ✖ ") .. text, ok and c.green or c.yellow } end
  local net = component.list("internet")()
  local httpOk = false
  if net then httpOk = component.invoke(net, "isHttpEnabled") end
  row(net ~= nil, "Internet card" .. (net and (httpOk and " (HTTP enabled)" or " (HTTP is disabled in the server config!)") or " missing: Claude needs one"))
  local mw, mh = component.invoke(kernel.gpu, "maxResolution")
  row(mw >= 160, string.format("Screen %dx%d%s", gfx.W, gfx.H, mw >= 160 and "" or " (tier 3 GPU and screen give 160x50)"))
  row(gfx.buffered, "GPU video memory (flicker-free drawing)" .. (gfx.buffered and "" or ": not available, drawing directly"))
  local mem = computer.totalMemory()
  row(mem >= 1024 * 1024, string.format("Memory %d KB%s", math.floor(mem / 1024), mem >= 1536 * 1024 and "" or " (2 x tier 3.5 RAM recommended)"))
  row(component.list("keyboard")() ~= nil, "Keyboard" .. (component.list("keyboard")() and "" or " missing"))
  local card, why = store.dataCard()
  row(card ~= nil, "Data card" .. (card and (card.ecdsa and " tier 3 (key encryption and signed updates)" or " (key encryption available; tier 3 also checks update signatures)")
    or (why and " is tier 1: encryption needs tier 2+" or " not installed (optional, for key encryption)")))
  row(setup.biosState() == "Claude BIOS (current)", "EEPROM: " .. setup.biosState())
  return out, net ~= nil and httpOk
end

-------------------------------------------------------------------- key
local function checkKey(key)
  page("Checking the key…", { "Asking api.anthropic.com/v1/models with it." }, nil, "")
  local code, _, err = http.fetch("https://api.anthropic.com/v1/models?limit=1", nil,
    { ["x-api-key"] = key, ["anthropic-version"] = api.VERSION }, "GET", kernel.sleep, 40)
  kernel.log("I", "keycheck status=" .. tostring(code))
  if code == 200 then return true end
  if code == 401 then return false, "The API rejected this key (401)." end
  if code == 403 then return false, "This key is not allowed to list models (403). It may still work for messages." end
  return nil, "Could not check the key: " .. tostring(code or err)
end

function setup.keyScreen(S)
  local body = {
    "Paste your Anthropic API key (Shift+Insert, or middle-click) or type it. It starts with sk-ant-.",
    "",
    { "Use a dedicated key for this computer in its own workspace with a monthly spend limit (platform.claude.com: Spending > Spend limits > Workspace limits). The key is stored on this computer's drive, which lives in the server's world save, and requests leave from the server.", c.yellow },
  }
  while true do
    local key = setup.ask("API key", body, "Key", true)
    if not key then return false end
    key = key:gsub("%s+", "")
    if key:sub(1, 7) ~= "sk-ant-" then
      info("That does not look like a key", { "Anthropic API keys start with sk-ant-." })
    else
      local ok, why = checkKey(key)
      if ok == false then
        info("Key rejected", { why, "", "Check the key and try again." })
      else
        if ok == nil and not setup.yesno("Save anyway?", { why, "", "Save the key without checking it?" }) then
          return false
        end
        local pass
        if store.dataCard() then
          pass = setup.ask("Encrypt the key? (optional)", {
            "A tier 2+ Data Card is installed, so the key can be stored encrypted (AES-128, key from SHA-256 of a passphrase).",
            "Enter a passphrase to encrypt, or leave it empty to store the key in plain text. The passphrase is asked at every boot.",
          }, "Passphrase (empty = no encryption)", true) or ""
        end
        local saved, err = store.saveKey(key, pass)
        if not saved then info("Could not save the key", { tostring(err) }); return false end
        S.key = key
        kernel.log("I", "key saved kind=" .. tostring(store.keyKind()))
        S.dirty = true
        return true
      end
    end
  end
end

function setup.encryptScreen(S)
  if not S.key then return setup.keyScreen(S) end
  if not store.dataCard() then
    info("No tier 2+ Data Card", { "Encryption needs a tier 2 or 3 Data Card in this computer." })
    S.dirty = true
    return
  end
  local pass = setup.ask("Encrypt the key", { "Enter a passphrase. Leave empty to store the key in plain text again." },
    "Passphrase", true)
  if pass then
    local ok, err = store.saveKey(S.key, pass)
    if not ok then info("Failed", { tostring(err) }) end
  end
  S.dirty = true
end

-------------------------------------------------------------------- BIOS
local function eeprom() return component.list("eeprom")() end

function setup.biosState()
  local e = eeprom()
  if not e then return "no EEPROM" end
  local ok, code = pcall(component.invoke, e, "get")
  if not ok or not code or code == "" then return "empty" end
  local mine = fs.read("/claude/bios.lua")
  if mine and code == mine then return "Claude BIOS (current)" end
  if code:find("Claude OS BIOS", 1, true) then return "Claude BIOS (older)" end
  return "other BIOS (e.g. Lua BIOS)"
end

function setup.writeBios()
  local e = eeprom()
  if not e then return nil, "no EEPROM" end
  local data = fs.read("/claude/bios.lua")
  if not data then return nil, "/claude/bios.lua is missing" end
  local size = component.invoke(e, "getSize")
  if #data > size then return nil, "bios.lua is " .. #data .. " bytes, the EEPROM holds " .. size end
  local ok, err = pcall(component.invoke, e, "set", data)
  if not ok then return nil, tostring(err) end
  pcall(component.invoke, e, "setLabel", "Claude BIOS")
  pcall(component.invoke, e, "setData", kernel.boot) -- the boot address lives in the EEPROM's data
  kernel.log("I", "bios written " .. #data .. "B")
  return true
end

function setup.flash(S)
  local state = setup.biosState()
  local ok = setup.yesno("Write the Claude BIOS to the EEPROM?", {
    "Current EEPROM: " .. state .. ".",
    "",
    "This replaces the EEPROM's contents with /claude/bios.lua (" .. (fs.size("/claude/bios.lua") or 0) .. " bytes). After that this computer boots Claude OS directly; the stock Lua BIOS and OpenOS are no longer used.",
    "",
    { "To undo it later, swap in another EEPROM (e.g. a crafted Lua BIOS). The BIOS can also boot any other /init.lua with O on its error screen.", c.dim },
  })
  if ok then
    local done, err = setup.writeBios()
    info(done and "BIOS written" or "Could not write the BIOS", { done and "The EEPROM now holds the Claude BIOS." or tostring(err) })
  end
  if S then S.dirty = true end
end

-------------------------------------------------------------------- spare EEPROMs
-- Writes code to a second EEPROM swapped into this computer while it runs (the running OS
-- does not need its EEPROM): the worker firmware (/worker-flash) or the Claude BIOS for a
-- new computer (/flash-spare).
local function swapAndWrite(S, code, label, what)
  local ours = component.list("eeprom")()
  local target
  while not target do
    page("Swap the EEPROM", {
      "1. Take the Claude BIOS EEPROM out of this computer. Claude OS keeps running without it.",
      "2. Put in the EEPROM that should become " .. what .. " (any EEPROM; its contents are replaced).",
      "",
      { "Waiting for the second EEPROM ...", c.yellow },
    }, nil, "Ctrl+C: cancel")
    local sig = kernel.pull(0.5)
    if sig and sig[1] == "key_down" and (sig[4] == 1 or sig[3] == 3) then return false end
    for e in component.list("eeprom") do if e ~= ours then target = e end end
  end
  local size = component.invoke(target, "getSize")
  if #code > size then info("Too big", { #code .. " bytes; the EEPROM holds " .. size .. "." }); return false end
  local ok, err = pcall(component.invoke, target, "set", code)
  if ok then pcall(component.invoke, target, "setLabel", label) end
  kernel.log("I", "spare eeprom written (" .. what .. ") ok=" .. tostring(ok))
  if not ok then info("Could not write the EEPROM", { tostring(err) }); return false end
  while true do
    page("EEPROM written", {
      "\"" .. label .. "\" now holds " .. what .. ".",
      "",
      "1. Take it out and put it in the other computer.",
      "2. Put the Claude BIOS EEPROM back into this computer.",
      "",
      { "Waiting for the Claude BIOS EEPROM ... (any key to finish now)", c.yellow },
    }, nil, "")
    local sig = kernel.pull(0.5)
    if sig and sig[1] == "key_down" then break end
    if component.list("eeprom")() == ours then break end
  end
  return true
end

function setup.workerFlash(S)
  local code = fs.read("/claude/worker.lua")
  if not code then info("Missing file", { "/claude/worker.lua is missing; run /update." }); S.dirty = true; return end
  local a = code:find("@TOKEN@", 1, true)
  if not a then info("Unexpected file", { "worker.lua has no token placeholder." }); S.dirty = true; return end
  code = code:sub(1, a - 1) .. S.settings.worker_token .. code:sub(a + 7)
  fs.write("/home/worker-firmware.lua", code)
  local n = 1
  for _ in ipairs(require("net").workers) do n = n + 1 end
  local label = setup.ask("Name the worker", { "A name shown in /workers and on the worker's screen (if it has one).",
    "(If your computer refuses EEPROM swaps while running, the firmware is also in /home/worker-firmware.lua for OpenOS's flash command.)" },
    "Name", false, "Worker " .. n)
  if label then swapAndWrite(S, code, label, "the worker firmware") end
  S.dirty = true
end

function setup.spareBios(S)
  local code = fs.read("/claude/bios.lua")
  if not code then info("Missing file", { "/claude/bios.lua is missing; run /update." }); S.dirty = true; return end
  swapAndWrite(S, code, "Claude BIOS", "the Claude BIOS")
  S.dirty = true
end

-------------------------------------------------------------------- startup
function setup.ensure(S)
  local kind = store.keyKind()
  if kind == "plain" then
    S.key = store.readKey()
    return
  end
  if kind == "aes" then
    for _ = 1, 5 do
      local pass = setup.ask("Unlock", { "The API key is encrypted. Enter the passphrase." }, "Passphrase", true)
      if not pass then break end
      local key, err = store.readKey(pass)
      if key then S.key = key; kernel.log("I", "key unlocked"); return end
      info("Could not unlock", { tostring(err) })
    end
    info("Continuing without a key", { "Use /key to enter a key, or settings (F2)." })
    return
  end
  -- first run
  local rows, netOk = checks()
  local body = {
    "Welcome. Claude OS is a chat client for Claude with tools for this computer. It needs an Anthropic API key (console.anthropic.com).",
    "",
    "This computer:",
  }
  for _, r in ipairs(rows) do body[#body + 1] = r end
  if not netOk then
    body[#body + 1] = ""
    body[#body + 1] = { "Without a working internet card Claude cannot be reached. You can still enter the key now.", c.yellow }
  end
  info("Welcome to Claude OS " .. kernel.version, body)
  setup.keyScreen(S)
  if setup.biosState() ~= "Claude BIOS (current)" then setup.flash(S) end
end

return setup
