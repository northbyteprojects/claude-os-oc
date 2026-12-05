-- Every file in os/ must compile on this Lua version.
local bad = 0
for _, n in ipairs(host.list("os")) do
  if n:match("%.lua$") then
    local f, err = load(host.read("os/" .. n), "=" .. n, "t")
    if not f then bad = bad + 1; host.out("SYNTAX " .. err .. "\n") end
  end
end
host.out("syntax: " .. bad .. " files with errors (" .. _VERSION .. ")\n")
if bad > 0 then error("syntax errors", 0) end
