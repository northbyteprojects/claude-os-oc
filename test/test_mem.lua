-- Rough RAM cost of the loaded modules (compiled code + module tables).
-- OC's 64-bit scaling (ramScaleFor64Bit = 1.8) means the game reports real bytes / 1.8.
assert(load(host.read("test/strict.lua"), "=strict"))()
assert(load(host.read("test/ocsim.lua"), "=ocsim"))()
sim.setup({ root = "test/.sim-mem", eeprom = "" })
collectgarbage(); collectgarbage()
local base = collectgarbage("count")
local cache = {}
kernel = { fs = {}, log = function() end, yield = function() end, gpu = sim.gpuAddr, loadLogConfig = function() end }
function require(n) if not cache[n] then cache[n] = T.load(n) end return cache[n] end
for _, m in ipairs({ "json", "http", "api", "gfx", "md", "edit", "store", "tools", "agent", "ui", "setup", "app" }) do require(m) end
collectgarbage(); collectgarbage()
local kb = collectgarbage("count") - base
print(string.format("modules loaded: %.0f KB real, about %.0f KB as OC reports it (of 2048 KB with 2x tier 3.5 RAM)", kb, kb / 1.8))
