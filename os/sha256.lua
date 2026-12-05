-- SHA-256 in plain Lua: no Data Card and no energy needed.
-- (The Data Card's sha256 returns nothing in game for inputs over its 8 KB soft limit, which
-- broke /update; this replaces it for checking downloaded files.)
--   sha256.hex(data [, yield]) -> 64 lowercase hex characters
-- yield() is called every 256 blocks (16 KB) so long inputs stay under the machine's 5 s limit.
-- Lua 5.3 uses integer bit operators (compiled from a string, so Lua 5.2 can still load this
-- file); Lua 5.2 uses bit32.
local M = {}

local K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
local H0 = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }

-- Message padding: 0x80, zeros, then the bit length as 8 big-endian bytes.
local function pad(data)
  local len = #data
  local bits = len * 8
  local tail = {}
  for i = 8, 1, -1 do tail[i] = string.char(math.floor(bits) % 256); bits = math.floor(bits / 256) end
  return data .. "\128" .. string.rep("\0", (55 - len) % 64) .. table.concat(tail)
end

local blocks -- blocks(msg, H, yield): runs the compression function over every 64-byte block

if math.type then -- Lua 5.3+ (integers and bit operators); _VERSION differs between builds
  blocks = assert(load([[
local K = ...
local unpack = string.unpack
return function(msg, H, yield)
  local W = {}
  local h1, h2, h3, h4, h5, h6, h7, h8 = H[1], H[2], H[3], H[4], H[5], H[6], H[7], H[8]
  local n = 0
  for blk = 1, #msg, 64 do
    for i = 1, 16 do W[i] = unpack(">I4", msg, blk + (i - 1) * 4) end
    for i = 17, 64 do
      local x, y = W[i - 15], W[i - 2]
      local s0 = ((x >> 7) | (x << 25)) ~ ((x >> 18) | (x << 14)) ~ (x >> 3)
      local s1 = ((y >> 17) | (y << 15)) ~ ((y >> 19) | (y << 13)) ~ (y >> 10)
      W[i] = (W[i - 16] + s0 + W[i - 7] + s1) & 0xffffffff
    end
    local a, b, c, d, e, f, g, h = h1, h2, h3, h4, h5, h6, h7, h8
    for i = 1, 64 do
      local S1 = (((e >> 6) | (e << 26)) ~ ((e >> 11) | (e << 21)) ~ ((e >> 25) | (e << 7))) & 0xffffffff
      local ch = (e & f) ~ (~e & g)
      local t1 = h + S1 + ch + K[i] + W[i]
      local S0 = (((a >> 2) | (a << 30)) ~ ((a >> 13) | (a << 19)) ~ ((a >> 22) | (a << 10))) & 0xffffffff
      local maj = (a & b) ~ (a & c) ~ (b & c)
      h, g, f = g, f, e
      e = (d + t1) & 0xffffffff
      d, c, b = c, b, a
      a = (t1 + S0 + maj) & 0xffffffff
    end
    h1 = (h1 + a) & 0xffffffff; h2 = (h2 + b) & 0xffffffff
    h3 = (h3 + c) & 0xffffffff; h4 = (h4 + d) & 0xffffffff
    h5 = (h5 + e) & 0xffffffff; h6 = (h6 + f) & 0xffffffff
    h7 = (h7 + g) & 0xffffffff; h8 = (h8 + h) & 0xffffffff
    n = n + 1
    if yield and n % 256 == 0 then yield() end
  end
  H[1], H[2], H[3], H[4], H[5], H[6], H[7], H[8] = h1, h2, h3, h4, h5, h6, h7, h8
end
]], "=sha256", "t"))(K)
else
  local band, bxor, bnot, rrot, rsh = bit32.band, bit32.bxor, bit32.bnot, bit32.rrotate, bit32.rshift
  local byte = string.byte
  blocks = function(msg, H, yield)
    local W = {}
    local n = 0
    for blk = 1, #msg, 64 do
      for i = 1, 16 do
        local p = blk + (i - 1) * 4
        local b1, b2, b3, b4 = byte(msg, p, p + 3)
        W[i] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
      end
      for i = 17, 64 do
        local x, y = W[i - 15], W[i - 2]
        local s0 = bxor(rrot(x, 7), rrot(x, 18), rsh(x, 3))
        local s1 = bxor(rrot(y, 17), rrot(y, 19), rsh(y, 10))
        W[i] = (W[i - 16] + s0 + W[i - 7] + s1) % 4294967296
      end
      local a, b, c, d, e, f, g, h = H[1], H[2], H[3], H[4], H[5], H[6], H[7], H[8]
      for i = 1, 64 do
        local S1 = bxor(rrot(e, 6), rrot(e, 11), rrot(e, 25))
        local ch = bxor(band(e, f), band(bnot(e), g))
        local t1 = h + S1 + ch + K[i] + W[i]
        local S0 = bxor(rrot(a, 2), rrot(a, 13), rrot(a, 22))
        local maj = bxor(band(a, b), band(a, c), band(b, c))
        h, g, f = g, f, e
        e = (d + t1) % 4294967296
        d, c, b = c, b, a
        a = (t1 + S0 + maj) % 4294967296
      end
      H[1] = (H[1] + a) % 4294967296; H[2] = (H[2] + b) % 4294967296
      H[3] = (H[3] + c) % 4294967296; H[4] = (H[4] + d) % 4294967296
      H[5] = (H[5] + e) % 4294967296; H[6] = (H[6] + f) % 4294967296
      H[7] = (H[7] + g) % 4294967296; H[8] = (H[8] + h) % 4294967296
      n = n + 1
      if yield and n % 256 == 0 then yield() end
    end
  end
end

function M.hex(data, yield)
  local H = { table.unpack(H0) }
  blocks(pad(data), H, yield)
  local out = {}
  -- two 16-bit halves: Lua 5.2 cannot format numbers over 2^31 with %x
  for i = 1, 8 do out[i] = string.format("%04x%04x", math.floor(H[i] / 65536), H[i] % 65536) end
  return table.concat(out)
end

return M
