-- Text editing for the input box, the key prompt and settings fields.
-- Cursor positions count code points; layout() wraps by display cells.
local edit = {}
local E = {}
E.__index = E

local ulen, usub, uchar = unicode.len, unicode.sub, unicode.char

local function isAscii(s) return #s < 500 and not s:find("[\128-\255]") end
local function len(s) if isAscii(s) then return #s end return ulen(s) end
local function sub(s, i, j)
  if isAscii(s) then return s:sub(i, j) end
  return j and usub(s, i, j) or usub(s, i)
end
local function cw(c)
  if #c == 1 then return 1 end
  return unicode.wlen(c)
end

-- o.multi: Enter+Shift / Ctrl+J insert newlines. o.mask: show bullets. o.hist: history list.
function edit.new(o)
  o = o or {}
  return setmetatable({ lines = { "" }, row = 1, col = 0, multi = o.multi, mask = o.mask,
    hist = o.hist, hpos = nil, draft = nil }, E)
end

function E:text() return table.concat(self.lines, "\n") end
function E:empty() return #self.lines == 1 and self.lines[1] == "" end

function E:set(t)
  self.lines = {}
  local i = 1
  t = tostring(t or "")
  repeat
    local j = t:find("\n", i, true) or #t + 1
    self.lines[#self.lines + 1] = t:sub(i, j - 1)
    i = j + 1
  until i > #t + 1
  if #self.lines == 0 then self.lines = { "" } end
  self.row = #self.lines
  self.col = len(self.lines[self.row])
end

function E:clear() self:set(""); self.hpos = nil end

function E:insert(t)
  t = tostring(t)
  local parts, i = {}, 1
  repeat -- split on \n, dropping \r
    local j = t:find("\n", i, true) or #t + 1
    local p = t:sub(i, j - 1)
    if p:sub(-1) == "\r" then p = p:sub(1, -2) end
    parts[#parts + 1] = p
    i = j + 1
  until i > #t + 1
  if not self.multi then parts = { table.concat(parts, " ") } end
  local line = self.lines[self.row]
  local before, after = sub(line, 1, self.col), sub(line, self.col + 1)
  if #parts == 1 then
    self.lines[self.row] = before .. parts[1] .. after
    self.col = self.col + len(parts[1])
  else
    self.lines[self.row] = before .. parts[1]
    for k = 2, #parts do
      table.insert(self.lines, self.row + k - 1, parts[k])
    end
    self.row = self.row + #parts - 1
    self.col = len(parts[#parts])
    self.lines[self.row] = self.lines[self.row] .. after
  end
end

local function wordLeft(line, col)
  while col > 0 and sub(line, col, col) == " " do col = col - 1 end
  while col > 0 and sub(line, col, col) ~= " " do col = col - 1 end
  return col
end
local function wordRight(line, col)
  local n = len(line)
  while col < n and sub(line, col + 1, col + 1) == " " do col = col + 1 end
  while col < n and sub(line, col + 1, col + 1) ~= " " do col = col + 1 end
  return col
end

function E:history(dir)
  local h = self.hist
  if not h or #h == 0 then return end
  if not self.hpos then
    if dir > 0 then return end
    self.draft = self:text()
    self.hpos = #h + 1
  end
  self.hpos = self.hpos + dir
  if self.hpos < 1 then self.hpos = 1 end
  if self.hpos > #h then
    self.hpos = nil
    self:set(self.draft or "")
    return
  end
  self:set(h[self.hpos])
end

-- Handles a key_down. Returns "submit" (Enter), "changed", or nil (not handled).
function E:key(ch, code, mods)
  local line = self.lines[self.row]
  local n = len(line)
  if code == 28 then -- Enter
    if self.multi and (mods.shift or mods.ctrl or mods.alt) then self:insert("\n"); return "changed" end
    return "submit"
  elseif ch == 10 and self.multi then self:insert("\n"); return "changed" -- Ctrl+J
  elseif code == 14 then -- Backspace
    if mods.ctrl then
      local c = wordLeft(line, self.col)
      self.lines[self.row] = sub(line, 1, c) .. sub(line, self.col + 1)
      self.col = c
    elseif self.col > 0 then
      self.lines[self.row] = sub(line, 1, self.col - 1) .. sub(line, self.col + 1)
      self.col = self.col - 1
    elseif self.row > 1 then
      local prev = self.lines[self.row - 1]
      self.col = len(prev)
      self.lines[self.row - 1] = prev .. line
      table.remove(self.lines, self.row)
      self.row = self.row - 1
    end
    return "changed"
  elseif code == 211 then -- Delete
    if self.col < n then
      self.lines[self.row] = sub(line, 1, self.col) .. sub(line, self.col + 2)
    elseif self.row < #self.lines then
      self.lines[self.row] = line .. self.lines[self.row + 1]
      table.remove(self.lines, self.row + 1)
    end
    return "changed"
  elseif code == 203 then -- Left
    if mods.ctrl then self.col = wordLeft(line, self.col)
    elseif self.col > 0 then self.col = self.col - 1
    elseif self.row > 1 then self.row = self.row - 1; self.col = len(self.lines[self.row]) end
    return "changed"
  elseif code == 205 then -- Right
    if mods.ctrl then self.col = wordRight(line, self.col)
    elseif self.col < n then self.col = self.col + 1
    elseif self.row < #self.lines then self.row = self.row + 1; self.col = 0 end
    return "changed"
  elseif code == 200 then -- Up
    if self.row > 1 and not self.hpos then
      self.row = self.row - 1
      self.col = math.min(self.col, len(self.lines[self.row]))
    else self:history(-1) end
    return "changed"
  elseif code == 208 then -- Down
    if self.row < #self.lines and not self.hpos then
      self.row = self.row + 1
      self.col = math.min(self.col, len(self.lines[self.row]))
    else self:history(1) end
    return "changed"
  elseif code == 199 or (mods.ctrl and ch == 1) then self.col = 0; return "changed" -- Home / Ctrl+A
  elseif code == 207 or (mods.ctrl and ch == 5) then self.col = n; return "changed" -- End / Ctrl+E
  elseif mods.ctrl and ch == 21 then -- Ctrl+U: to line start
    self.lines[self.row] = sub(line, self.col + 1); self.col = 0; return "changed"
  elseif mods.ctrl and ch == 11 then -- Ctrl+K: to line end
    self.lines[self.row] = sub(line, 1, self.col); return "changed"
  elseif mods.ctrl and ch == 23 then -- Ctrl+W: word back
    local c = wordLeft(line, self.col)
    self.lines[self.row] = sub(line, 1, c) .. sub(line, self.col + 1); self.col = c; return "changed"
  elseif ch and ch >= 32 and ch ~= 127 and not mods.ctrl then
    self:insert(uchar(ch)); self.hpos = nil
    return "changed"
  end
  return nil
end

-- Wraps for display at w cells. Returns rows (strings), cursor row (1-based), cursor x (0-based).
function E:layout(w)
  local rows, crow, cx = {}, 1, 0
  for r, line in ipairs(self.lines) do
    local shown = line
    if self.mask then
      local l = len(line)
      shown = string.rep("•", math.max(0, l - 4)) .. sub(line, math.max(1, l - 3))
    end
    local chars, nch = {}, len(shown)
    if isAscii(shown) then
      for k = 1, nch do chars[k] = shown:sub(k, k) end
    else
      for k = 1, nch do chars[k] = usub(shown, k, k) end
    end
    local cur, curw, start = {}, 0, #rows + 1
    local pos = 0 -- code points placed
    rows[start] = ""
    for k = 1, nch do
      local c = chars[k]
      local wc = cw(c)
      if curw + wc > w then
        rows[#rows] = table.concat(cur)
        rows[#rows + 1] = ""
        cur, curw = {}, 0
      end
      if r == self.row and pos == self.col then crow, cx = #rows, curw end
      cur[#cur + 1] = c
      curw = curw + wc
      pos = pos + 1
    end
    rows[#rows] = table.concat(cur)
    if r == self.row and pos <= self.col then
      if curw >= w then rows[#rows + 1] = ""; crow, cx = #rows, 0 else crow, cx = #rows, curw end
    end
  end
  return rows, crow, cx
end

return edit
