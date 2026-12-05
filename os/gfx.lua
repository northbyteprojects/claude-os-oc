-- Drawing layer. Everything is drawn into a GPU video-RAM buffer, which costs no call
-- budget and no power in this OpenComputers build (GraphicsCard.resolveInvokeCosts only
-- charges index 0, the screen), then copied to the screen in one bitblt. That gives
-- flicker-free frames. Without VRAM it falls back to drawing on the screen directly.
-- The copy to the screen costs energy per cell (gpuCopy / 15 each, ~130 for a full 160x50
-- frame, while a tier 3 case takes in only 20 per tick), so each row's drawing calls are
-- recorded and only rows that differ from the last frame are copied.
local gfx = {}
local inv = component.invoke
local gpu, buf
local W, H = 80, 25
local cfg, cbg
local sig, prev = {}, {} -- this frame's drawing calls per row, last frame's per row
local function rec(y, s)
  local r = sig[y]
  if not r then r = {}; sig[y] = r end
  r[#r + 1] = s
end

-- Theme. The 16 palette slots are set to these colours on the screen and the buffer, so
-- the 8-bit screen shows them exactly instead of the nearest fixed colour.
gfx.c = {
  bg = 0x262624, side = 0x1E1D1B, panel = 0x302F2C, text = 0xECEAE3, dim = 0x9A978F,
  accent = 0xD97757, user = 0x3A3936, code = 0x161615, green = 0x7FB77E, red = 0xE06C5A,
  yellow = 0xE5C07B, blue = 0x7AA2F7, head = 0xF0C3A0, sel = 0x4A4844, icode = 0xE8A57F,
  white = 0xFFFFFF,
}
local order = { "bg", "side", "panel", "text", "dim", "accent", "user", "code", "green", "red",
  "yellow", "blue", "head", "sel", "icode", "white" }

local function palette()
  for i, k in ipairs(order) do pcall(inv, gpu, "setPaletteColor", i - 1, gfx.c[k]) end
end

function gfx.init()
  gpu = kernel.gpu
  if not gpu then error("no graphics card found", 0) end
  W, H = inv(gpu, "getResolution")
  gfx.W, gfx.H = W, H
  local depth = inv(gpu, "getDepth")
  gfx.depth = depth
  if depth > 1 then palette() end
  if buf then pcall(inv, gpu, "freeBuffer", buf) end
  buf = nil
  local ok, idx = pcall(inv, gpu, "allocateBuffer", W, H)
  if ok and type(idx) == "number" then
    buf = idx
    inv(gpu, "setActiveBuffer", buf)
    if depth > 1 then palette() end
  end
  gfx.buffered = buf ~= nil
  cfg, cbg = nil, nil
  sig, prev = {}, {}
  gfx.cells = 0
end

function gfx.fg(c) if c ~= cfg then inv(gpu, "setForeground", c); cfg = c end end
function gfx.bg(c) if c ~= cbg then inv(gpu, "setBackground", c); cbg = c end end

local function ascii(s) return not s:find("[\128-\255]") end

-- Display width of s (fast path for ASCII).
function gfx.width(s)
  if #s < 500 and ascii(s) then return #s end
  return unicode.wlen(s)
end

-- Longest prefix of s that fits in w cells.
function gfx.clip(s, w)
  if w <= 0 then return "" end
  if #s <= w then return s end
  if #s < 500 and ascii(s) then return s:sub(1, w) end
  if unicode.wlen(s) <= w then return s end
  return unicode.wtrunc(s, w + 1)
end

function gfx.fill(x, y, w, h, bg, ch)
  if w <= 0 or h <= 0 then return end
  if bg then gfx.bg(bg) end
  ch = ch or " "
  inv(gpu, "fill", x, y, w, h, ch)
  local r = "F" .. x .. "," .. w .. "," .. tostring(cfg) .. "," .. tostring(cbg) .. "," .. ch
  for yy = math.max(1, y), math.min(H, y + h - 1) do rec(yy, r) end
end

-- Draws s at x,y clipped to maxw cells (default: to the screen edge). Returns cells used.
function gfx.text(x, y, s, fg, bg, maxw)
  if y < 1 or y > H or s == "" then return 0 end
  maxw = math.min(maxw or (W - x + 1), W - x + 1)
  if maxw <= 0 then return 0 end
  s = gfx.clip(s, maxw)
  if fg then gfx.fg(fg) end
  if bg then gfx.bg(bg) end
  inv(gpu, "set", x, y, s)
  rec(y, x .. "," .. tostring(cfg) .. "," .. tostring(cbg) .. "," .. s)
  return gfx.width(s)
end

-- Pads/clips s to exactly w cells.
function gfx.pad(s, w)
  s = gfx.clip(s, w)
  local n = w - gfx.width(s)
  if n > 0 then s = s .. string.rep(" ", n) end
  return s
end

function gfx.clear(bg) gfx.fill(1, 1, W, H, bg or gfx.c.bg) end

-- Copies the rows that changed since the last frame to the screen (nearby runs merged, so
-- a frame is at most a few bitblt calls). gfx.full() forces a full copy next time.
function gfx.present(partial)
  local cur = sig
  sig = {}
  if not buf then return end
  local runs, y1 = {}, nil
  for y = 1, H do
    if partial and not cur[y] then goto skip end
    local r = cur[y] and table.concat(cur[y], "\1") or ""
    if r ~= prev[y] then
      prev[y] = r
      if y1 and y - runs[#runs][2] <= 3 then runs[#runs][2] = y
      else runs[#runs + 1] = { y, y }; y1 = y end
    end
    ::skip::
  end
  for _, run in ipairs(runs) do
    local h = run[2] - run[1] + 1
    local ok, err = pcall(inv, gpu, "bitblt", 0, 1, run[1], W, h, buf, 1, run[1])
    if not ok then kernel.log("W", "bitblt failed: " .. tostring(err)); prev = {} end
    gfx.cells = (gfx.cells or 0) + W * h
  end
end
function gfx.full() prev = {} end

-- After code Claude OS does not control has used the GPU (Claude's run_lua or call_component):
-- free the video buffers it left behind, make ours active again, put the palette back and
-- forget cached colours, so drawing reaches the screen again. (A run_lua that failed after
-- setActiveBuffer left the screen frozen on the last frame.) Returns "resized" when the
-- resolution changed: the caller re-fits the screen and calls gfx.init().
function gfx.repair()
  if not gpu then return end
  local ok, list = pcall(inv, gpu, "buffers")
  local have = false
  if ok and type(list) == "table" then
    for _, b in ipairs(list) do
      if b == buf then have = true elseif b ~= 0 then pcall(inv, gpu, "freeBuffer", b) end
    end
  end
  local w, h = inv(gpu, "getResolution")
  if w ~= W or h ~= H or (buf and ok and not have) then return "resized" end
  if gfx.depth and gfx.depth > 1 then
    pcall(inv, gpu, "setActiveBuffer", 0); palette()
  end
  if buf then pcall(inv, gpu, "setActiveBuffer", buf); if gfx.depth and gfx.depth > 1 then palette() end end
  cfg, cbg = nil, nil
  sig, prev = {}, {}
end

-- Draw straight on the screen (used before the app owns the screen, e.g. crash/setup).
function gfx.direct(on)
  if buf then inv(gpu, "setActiveBuffer", on and 0 or buf); cfg, cbg = nil, nil end
end

return gfx
