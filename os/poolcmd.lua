-- /pool: storage pools (pool.lua) from the chat line. Loaded on first use.
local gfx = require("gfx")
local agent = require("agent")
-- Storage pools (pool.lua): many drives, or many tapes, used as one store by programs.
--   /pool                 both pools, their members and the drives/tapes that are not in them
--   /pool files           the files in each pool
--   /pool add <id>        a drive (any label) or a tape joins its pool
--   /pool remove <id>     moves its data onto the other members, then takes it out
--   /pool verify | clean | compact
local function fmtB(n)
  if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
  return string.format("%d KB", math.floor(n / 1024))
end
return function(S, arg)
  local pool = require("pool")
  local sub, id = arg:match("^(%S*)%s*(%S*)")
  local function long(status, fn) -- runs fn(p.yield) as a task; one at a time
    if S.busy then return S.flashMsg("Claude is still working") end
    S.busy, S.cancel, S.t0, S.status = true, false, computer.uptime(), status
    S.spawn(function()
      local ok, msg, kind = pcall(fn, function() S.wait(0) end)
      S.busy, S.status = false, nil
      if not ok then kernel.log("W", "pool: " .. tostring(msg)) end
      agent.note(S, S.conv, ok and msg or ("Pool error: " .. tostring(msg)), ok and kind or "error")
      S.dirty = true
    end)
  end
  if sub == "" or sub == "list" or sub == "status" then
    long("reading the pools", function(y)
      local lines = {}
      for _, kind in ipairs({ "disk", "tape" }) do
        local p = pool.open(kind, { yield = y })
        local u, used = p:usage(), p:usedBy()
        lines[#lines + 1] = string.format("%s pool: %d member(s), %s total, %s free, %d file(s)%s", kind == "disk" and "Disk" or "Tape",
          #p.members, fmtB(u.total), fmtB(u.free), u.files, u.waste > 0 and (", " .. fmtB(u.waste) .. " reclaimable (/pool compact)") or "")
        for _, m in ipairs(u.members) do
          lines[#lines + 1] = string.format("  %-8s %-18s %s  holds %s, %s free", m.id, tostring(m.label or ""), tostring(m.path or ""),
            fmtB(used[m.id] or 0), fmtB(m.free))
        end
      end
      local out = {}
      for _, e in ipairs(pool.candidates()) do
        if not e.member then out[#out + 1] = string.format("  %-4s %-8s %-18s %s", e.kind, tostring(e.id), tostring(e.label or ""), e.why) end
      end
      if #out > 0 then lines[#lines + 1] = "Not in a pool:"; for _, l in ipairs(out) do lines[#lines + 1] = l end end
      lines[#lines + 1] = "Programs use them with require(\"pool\"); /pool add <id>, /pool remove <id>, /pool files, /pool verify."
      return table.concat(lines, "\n")
    end)
  elseif sub == "files" then
    long("listing pool files", function(y)
      local lines = {}
      for _, kind in ipairs({ "disk", "tape" }) do
        local p = pool.open(kind, { yield = y })
        local names = p:list()
        lines[#lines + 1] = (kind == "disk" and "Disk" or "Tape") .. " pool: " .. #names .. " file(s)"
        for i, n in ipairs(names) do
          if i > 200 then lines[#lines + 1] = "  ... " .. (#names - 200) .. " more"; break end
          lines[#lines + 1] = string.format("  %-60s %s", n, fmtB(p:size(n) or 0))
        end
      end
      return table.concat(lines, "\n")
    end)
  elseif sub == "add" then
    local e, err = pool.find(id)
    if not e then return S.flashMsg(err, gfx.c.red) end
    if e.member then return S.flashMsg(e.id .. " is already in the " .. e.kind .. " pool") end
    if e.why == "read-only" then return S.flashMsg("That drive is read-only", gfx.c.red) end
    if e.kind == "tape" and not e.tape:load() then return S.flashMsg("Format the tape first: /tape format " .. e.addr:sub(1, 3), gfx.c.red) end
    pool.setMember(e.kind, e.id, e.kind == "disk" and e.label ~= "raid" and "add" or nil)
    kernel.log("I", "pool add " .. e.kind .. " " .. e.id)
    S.flashMsg(e.id .. " joined the " .. e.kind .. " pool", gfx.c.green)
  elseif sub == "remove" then
    local e, err = pool.find(id)
    if not e then return S.flashMsg(err, gfx.c.red) end
    if not e.member then return S.flashMsg(e.id .. " is not in a pool") end
    S.confirm("Move all pool data off " .. e.kind .. " " .. e.id .. " onto the other members of the " .. e.kind ..
      " pool, then take it out of the pool? Other files on it are not touched.", function()
      long("moving pool data off " .. e.id, function(y)
        local p = pool.open(e.kind, { yield = y })
        local moved, n = p:drain(e.id, function(done, total, name)
          S.status = string.format("moving pool data off %s: %d/%d files (%s)", e.id, done, total, name)
          S.dirty = true
        end)
        if not moved then return "Nothing was removed: " .. tostring(n), "error" end
        pool.setMember(e.kind, e.id, "exclude")
        kernel.log("I", "pool remove " .. e.kind .. " " .. e.id .. " moved=" .. moved .. " files=" .. n)
        return string.format("%s %s left the %s pool: %s in %d file(s) moved to the other members. It is safe to take it out now.",
          e.kind == "disk" and "Drive" or "Tape", e.id, e.kind, fmtB(moved), n)
      end)
    end, { title = "Remove from pool", col = gfx.c.red })
  elseif sub == "verify" or sub == "clean" then
    long(sub == "verify" and "checking the pools" or "cleaning the pools", function(y)
      local lines = {}
      for _, kind in ipairs({ "disk", "tape" }) do
        local p = pool.open(kind, { yield = y })
        if sub == "clean" then
          local n, err = p:clean()
          lines[#lines + 1] = kind .. " pool: " .. (n and (n .. " leftover piece(s) removed") or tostring(err))
        else
          local v = p:verify()
          lines[#lines + 1] = string.format("%s pool: %d damaged file(s), %d leftover piece(s)%s", kind, #v.bad, #v.orphans,
            #v.orphans > 0 and " (/pool clean removes them)" or "")
          for i, b in ipairs(v.bad) do if i <= 30 then lines[#lines + 1] = "  " .. b end end
        end
      end
      return table.concat(lines, "\n")
    end)
  elseif sub == "compact" then
    long("compacting the tape pool", function(y)
      local freed = pool.open("tape", { yield = y }):compact(y)
      return "Tape pool compacted: " .. fmtB(freed) .. " freed."
    end)
  else
    S.flashMsg("Usage: /pool, /pool files, /pool add <id>, /pool remove <id>, /pool verify, /pool clean, /pool compact", gfx.c.red)
  end
  S.dirty = true
end

