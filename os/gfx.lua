-- Drawing layer. Everything is drawn into a GPU video-RAM buffer, which costs no call
-- budget and no power in this OpenComputers build (GraphicsCard.resolveInvokeCosts only
-- charges index 0, the screen), then copied to the screen in one bitblt. That gives
-- flicker-free frames. Without VRAM it falls back to drawing on the screen directly.
local gfx = {}
local inv = component.invoke
local gpu, buf
local W, H = 80, 25
local cfg, cbg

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
  buf = nil
  local ok, idx = pcall(inv, gpu, "allocateBuffer", W, H)
  if ok and type(idx) == "number" then
    buf = idx
    inv(gpu, "setActiveBuffer", buf)
    if depth > 1 then palette() end
  end
  gfx.buffered = buf ~= nil
  cfg, cbg = nil, nil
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
  inv(gpu, "fill", x, y, w, h, ch or " ")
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

function gfx.present()
  if buf then
    local ok, err = pcall(inv, gpu, "bitblt", 0, 1, 1, W, H, buf, 1, 1)
    if not ok then kernel.log("bitblt failed:", err) end
  end
end

-- Draw straight on the screen (used before the app owns the screen, e.g. crash/setup).
function gfx.direct(on)
  if buf then inv(gpu, "setActiveBuffer", on and 0 or buf); cfg, cbg = nil, nil end
end

return gfx
