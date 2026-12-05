-- md.lua: Markdown -> styled, word-wrapped display lines (OpenComputers, Lua 5.2 and 5.3).
--   local lines = md.render(text, width [, opts])
-- Line: { kind = "p"|"h1"|"h2"|"h3"|"code"|"quote"|"li"|"hr"|"blank"|"table", indent = n, {t=,s=}, ... }
-- Styles: n b i bi c h k m a u s (see the client's renderer).
-- opts.lang_label (default true), opts.code_wrap (default true; false truncates with "...").
--
-- Choices where the spec left room:
--  * Indented (4-space) code blocks are NOT supported: such lines are paragraph or list text.
--  * Tables: wide tables shrink the widest columns and WRAP cell text inside its column; column
--    alignment (:---:) is ignored; in extreme narrowness trailing columns are dropped.
--  * Blockquotes recurse (lists, headings, code inside them work); every line inside a quote has
--    kind "quote" and indent 2, except code lines (kind "code", indent 2) and blank separators.
--  * Loose lists (blank lines between items) render tight. A paragraph indented under a list
--    renders as kind "li" aligned to the list nesting.
--  * Inline: *, _ and ~~ only open when a matching closer exists later in the text; link text is
--    not parsed for nested formatting; bare URLs end at whitespace, < or > (trailing .,;:!?)*'" trimmed).
-- Only plain string finds and byte scans are used on long strings (OC's slow pattern engine);
-- patterns are used only on short substrings.

local sfind, ssub, sbyte, srep, schar, tconcat = string.find, string.sub, string.byte, string.rep, string.char, table.concat
local M = {}

-- ---------------------------------------------------------------- width helpers
local function isascii(s)
  local n = #s
  if n < 400 then return not sfind(s, "[\128-\255]") end
  for i = 1, n do if sbyte(s, i) >= 128 then return false end end
  return true
end
local function wl(s)
  if isascii(s) then return #s end
  return unicode.wlen(s)
end
-- longest prefix of t with display width <= n, and the rest; only called when wl(t) > n
local function fit(t, n)
  if isascii(t) then return ssub(t, 1, n), ssub(t, n + 1) end
  local p = unicode.wtrunc(t, n + 1)
  return p, ssub(t, #p + 1)
end
local function trim(s)
  local a, b = 1, #s
  while a <= b and sbyte(s, a) <= 32 do a = a + 1 end
  while b >= a and sbyte(s, b) <= 32 do b = b - 1 end
  return ssub(s, a, b)
end
local function isws(b) return b == 32 or b == 10 or b == 9 end
local function isal(b) return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b >= 128 end
local function ispunct(b) return b and ((b >= 33 and b <= 47) or (b >= 58 and b <= 64) or (b >= 91 and b <= 96) or (b >= 123 and b <= 126)) end

-- ---------------------------------------------------------------- inline parsing
local SPECIAL = {}
for _, b in ipairs({10, 42, 60, 91, 92, 95, 96, 104, 126}) do SPECIAL[b] = true end

-- index of a run of byte b of length k (exact, or at least k) starting the search at pos
local function find_run(s, b, k, pos, exact, closer)
  local ch = schar(b)
  while true do
    local j = sfind(s, ch, pos, true)
    if not j then return nil end
    local r = 1
    while sbyte(s, j + r) == b do r = r + 1 end
    if (r == k or (not exact and r > k)) and (not closer or (not isws(sbyte(s, j - 1) or 65)
        and not (b == 95 and isal(sbyte(s, j + r) or 32)))) then return j, r end
    pos = j + r
  end
end

local function inline(s, base)
  local segs, n, buf = {}, #s, {}
  local bold, ital, strike = false, false, false
  local function style()
    if base == "h" or base == "b" then return base end
    if strike then return "s" end
    if bold and ital then return "bi" elseif bold then return "b" elseif ital then return "i" end
    return base
  end
  local function flush()
    if #buf > 0 then segs[#segs + 1] = { t = tconcat(buf), s = style() }; buf = {} end
  end
  local function lit(t) buf[#buf + 1] = t end
  local function add(t, st, nb) flush(); segs[#segs + 1] = { t = t, s = st, nb = nb } end
  local i = 1
  while i <= n do
    local c = sbyte(s, i)
    if not SPECIAL[c] then
      local j = i + 1
      while j <= n and not SPECIAL[sbyte(s, j)] do j = j + 1 end
      lit(ssub(s, i, j - 1)); i = j
    elseif c == 10 then
      flush(); segs[#segs + 1] = { t = "\n", s = "n", br = true }; i = i + 1
    elseif c == 92 then
      local nx = sbyte(s, i + 1)
      if ispunct(nx) then lit(schar(nx)); i = i + 2 else lit("\\"); i = i + 1 end
    elseif c == 96 then
      local k = 1
      while sbyte(s, i + k) == 96 do k = k + 1 end
      local j = find_run(s, 96, k, i + k, true)
      if j then
        local body = ssub(s, i + k, j - 1)
        if sbyte(body, 1) == 32 and sbyte(body, #body) == 32 and #body > 2 then body = ssub(body, 2, #body - 1) end
        add(body, "c", true); i = j + k
      else
        lit(srep("`", k)); i = i + k
      end
    elseif c == 42 or c == 95 or c == 126 then
      local k = 1
      while sbyte(s, i + k) == c do k = k + 1 end
      local prev = i > 1 and sbyte(s, i - 1) or 32
      local nxt = sbyte(s, i + k) or 32
      local co, cc = not isws(nxt), not isws(prev)
      if c == 95 then co = co and not isal(prev); cc = cc and not isal(nxt) end
      local acted = false
      if c == 126 then
        if k == 2 then
          if strike and cc then flush(); strike = false; acted = true
          elseif not strike and co and find_run(s, 126, 2, i + 2, false, true) then flush(); strike = true; acted = true end
        end
      elseif k <= 3 then
        if cc and ((k == 1 and ital) or (k == 2 and bold) or (k == 3 and (bold or ital))) then
          flush()
          if k == 1 then ital = false elseif k == 2 then bold = false else bold, ital = false, false end
          acted = true
        elseif co and ((k == 1 and not ital) or (k == 2 and not bold) or (k == 3 and not bold and not ital))
            and find_run(s, c, k, i + k, k == 1, true) then
          flush()
          if k == 1 then ital = true elseif k == 2 then bold = true else bold, ital = true, true end
          acted = true
        end
      end
      if not acted then lit(ssub(s, i, i + k - 1)) end
      i = i + k
    elseif c == 91 then
      local j = sfind(s, "]", i + 1, true)
      local k = j and sbyte(s, j + 1) == 40 and sfind(s, ")", j + 2, true)
      if k and j > i + 1 then
        local text, url = ssub(s, i + 1, j - 1), trim(ssub(s, j + 2, k - 1))
        add(text, "a")
        if url ~= text and url ~= "" then segs[#segs + 1] = { t = " (" .. url .. ")", s = "u" } end
        i = k + 1
      else
        lit("["); i = i + 1
      end
    elseif c == 60 then
      local j = sbyte(s, i + 1) == 104 and sfind(s, ">", i + 1, true)
      local body = j and ssub(s, i + 1, j - 1)
      if body and not sfind(body, " ", 1, true) and (ssub(body, 1, 7) == "http://" or ssub(body, 1, 8) == "https://") then
        add(body, "a"); i = j + 1
      else
        lit("<"); i = i + 1
      end
    else -- 104 'h': bare URL
      local url
      if (i == 1 or not isal(sbyte(s, i - 1))) and (ssub(s, i, i + 6) == "http://" or ssub(s, i, i + 7) == "https://") then
        local e = i
        while e < n do
          local b = sbyte(s, e + 1)
          if b <= 32 or b == 60 or b == 62 then break end
          e = e + 1
        end
        while e > i and sfind(".,;:!?)*'\"", schar(sbyte(s, e)), 1, true) do e = e - 1 end
        url = ssub(s, i, e)
        if #url > 8 then add(url, "a"); i = e + 1 else url = nil end
      end
      if not url then lit("h"); i = i + 1 end
    end
  end
  flush()
  return segs
end

-- ---------------------------------------------------------------- word wrap
-- Wraps segs into `out` as lines {kind=, indent=}; the first line starts with `prefix` (a seg whose
-- width is already part of ind2 - ind1), later lines use ind2. avail = cells for text on every line.
local function wrap(segs, avail, out, kind, ind1, ind2, prefix)
  local words, cur = {}, nil
  local function endword() if cur then words[#words + 1] = cur; cur = nil end end
  local function piece(t, s)
    cur = cur or { w = 0 }
    local w = wl(t)
    cur[#cur + 1] = { t = t, s = s, w = w }
    cur.w = cur.w + w
  end
  for _, sg in ipairs(segs) do
    if sg.br then endword(); words[#words + 1] = { br = true }
    elseif sg.nb then piece(sg.t, sg.s)
    else
      local t, i = sg.t, 1
      while true do
        local j = sfind(t, " ", i, true)
        if j ~= i then piece(ssub(t, i, (j or #t + 1) - 1), sg.s) end
        if not j then break end
        endword(); i = j + 1
      end
    end
  end
  endword()

  local line, lw, count = nil, 0, 0
  local function newline()
    count = count + 1
    line = { kind = kind, indent = count == 1 and ind1 or ind2 }
    if count == 1 and prefix then line[1] = { t = prefix.t, s = prefix.s } end
    lw = 0
    out[#out + 1] = line
  end
  local function put(t, s, w)
    if t == "" then return end
    local last = line[#line]
    if last and last.s == s and not (prefix and count == 1 and #line == 1) then last.t = last.t .. t
    else line[#line + 1] = { t = t, s = s } end
    lw = lw + w
  end
  newline()
  for _, word in ipairs(words) do
    if word.br then newline()
    elseif lw + word.w + (lw > 0 and 1 or 0) <= avail then
      if lw > 0 then
        local ls, fs = line[#line].s, word[1].s
        local sp = "n"
        if ls == fs then sp = ls ~= "c" and ls or "n"
        elseif ls == "bi" and (fs == "b" or fs == "i") then sp = fs
        elseif fs == "bi" and (ls == "b" or ls == "i") then sp = ls end
        put(" ", sp, 1)
      end
      for _, p in ipairs(word) do put(p.t, p.s, p.w) end
    elseif word.w <= avail then
      newline()
      for _, p in ipairs(word) do put(p.t, p.s, p.w) end
    else
      if lw > 0 then newline() end
      for _, p in ipairs(word) do
        local t, w = p.t, p.w
        while true do
          local room = avail - lw
          if w <= room then put(t, p.s, w); break end
          local pre, rest = fit(t, room)
          if pre == "" and lw > 0 then newline()
          else
            if pre == "" then pre = unicode.sub(t, 1, 1); rest = ssub(t, #pre + 1) end
            put(pre, p.s, wl(pre)); newline()
            t = rest; w = wl(rest)
          end
        end
      end
    end
  end
end

-- ---------------------------------------------------------------- block recognisers
local function split_lines(text)
  local lines, i, n = {}, 1, #text
  while true do
    local j = sfind(text, "\n", i, true)
    local l = ssub(text, i, (j or n + 1) - 1)
    if sbyte(l, #l) == 13 then l = ssub(l, 1, #l - 1) end
    lines[#lines + 1] = l
    if not j then break end
    i = j + 1
  end
  return lines
end
local function lead(l)
  local k = 0
  while sbyte(l, k + 1) == 32 do k = k + 1 end
  return k
end
local function tabs(t)
  if not sfind(t, "\t", 1, true) then return t end
  local p, i = {}, 1
  while true do
    local j = sfind(t, "\t", i, true)
    if not j then p[#p + 1] = ssub(t, i); break end
    p[#p + 1] = ssub(t, i, j - 1); p[#p + 1] = "    "; i = j + 1
  end
  return tconcat(p)
end
-- opening fence: returns char byte, run length, language
local function fence(l, ind)
  if ind > 8 then return nil end
  local c = sbyte(l, ind + 1)
  if c ~= 96 and c ~= 126 then return nil end
  local k = 1
  while sbyte(l, ind + 1 + k) == c do k = k + 1 end
  if k < 3 then return nil end
  local info = trim(ssub(l, ind + k + 1))
  if c == 96 and sfind(info, "`", 1, true) then return nil end
  local sp = sfind(info, " ", 1, true)
  return c, k, sp and ssub(info, 1, sp - 1) or info
end
local function closes(l, c, k)
  local ind = lead(l)
  if ind > 8 or sbyte(l, ind + 1) ~= c then return false end
  local r = 0
  while sbyte(l, ind + 1 + r) == c do r = r + 1 end
  return r >= k and lead(ssub(l, ind + r + 1)) == #l - ind - r
end
local function heading(l, ind)
  if ind > 3 then return nil end
  local k = 0
  while sbyte(l, ind + 1 + k) == 35 do k = k + 1 end
  if k < 1 or k > 6 then return nil end
  local nx = sbyte(l, ind + k + 1)
  if nx and nx ~= 32 then return nil end
  local t = trim(ssub(l, ind + k + 1))
  local e = #t
  while e > 0 and sbyte(t, e) == 35 do e = e - 1 end
  if e < #t and (e == 0 or sbyte(t, e) == 32) then t = trim(ssub(t, 1, e)) end
  return k, t
end
local function ishr(l, ind)
  if ind > 3 then return false end
  local c = sbyte(l, ind + 1)
  if c ~= 45 and c ~= 42 and c ~= 95 then return false end
  local cnt = 0
  for i = ind + 1, #l do
    local b = sbyte(l, i)
    if b == c then cnt = cnt + 1 elseif b ~= 32 then return false end
  end
  return cnt >= 3
end
local function isquote(l, ind) return ind <= 3 and sbyte(l, ind + 1) == 62 end
local function listitem(l, ind)
  local c = sbyte(l, ind + 1)
  if (c == 45 or c == 42 or c == 43) and sbyte(l, ind + 2) == 32 then
    return { ind = ind, text = ssub(l, ind + 3) }
  end
  if c and c >= 48 and c <= 57 then
    local k = ind + 1
    while k <= ind + 9 and (sbyte(l, k) or 0) >= 48 and (sbyte(l, k) or 0) <= 57 do k = k + 1 end
    local d = sbyte(l, k)
    if (d == 46 or d == 41) and sbyte(l, k + 1) == 32 then
      return { ind = ind, num = ssub(l, ind + 1, k - 1), delim = schar(d), text = ssub(l, k + 2) }
    end
  end
  return nil
end
local function splitcells(l)
  local t = trim(l)
  local cells, st = {}, 1
  if sbyte(t, 1) == 124 then st = 2 end
  while true do
    local j = sfind(t, "|", st, true)
    while j and sbyte(t, j - 1) == 92 do j = sfind(t, "|", j + 1, true) end
    if not j then
      local last = trim(ssub(t, st))
      if last ~= "" then cells[#cells + 1] = last end
      break
    end
    cells[#cells + 1] = trim(ssub(t, st, j - 1)); st = j + 1
  end
  return cells
end
local function issep(l)
  if not sfind(l, "|", 1, true) or #l > 400 then return nil end
  local cells = splitcells(l)
  if #cells == 0 then return nil end
  for _, c in ipairs(cells) do
    local a, b = 1, #c
    if sbyte(c, a) == 58 then a = a + 1 end
    if b >= a and sbyte(c, b) == 58 then b = b - 1 end
    if b < a then return nil end
    for k = a, b do if sbyte(c, k) ~= 45 then return nil end end
  end
  return #cells
end
local function tablestart(lines, i)
  local nx = lines[i + 1]
  if not nx or not sfind(lines[i], "|", 1, true) then return false end
  local n = issep(nx)
  return n ~= nil and n == #splitcells(lines[i])
end
local function isblank(l) return lead(l) == #l end

-- joins paragraph lines with soft breaks (" ") or hard breaks ("\n")
local function join(ls)
  local parts = {}
  for k, raw in ipairs(ls) do
    local hard = sbyte(raw, #raw) == 32 and sbyte(raw, #raw - 1) == 32
    local t = trim(raw)
    if k < #ls and sbyte(t, #t) == 92 then t = ssub(t, 1, #t - 1); hard = true end
    parts[#parts + 1] = t
    if k < #ls then parts[#parts + 1] = hard and "\n" or " " end
  end
  return tconcat(parts)
end

local BULLETS = { "\226\128\162", "\226\151\166", "\226\150\170" } -- bullet, white bullet, small square

local function blocks(lines, ctx, out, opts)
  local i, n = 1, #lines
  local stack, prev = {}, nil
  local W = ctx.w
  local function begin(kind)
    if not (kind == "li" and prev == "li") and #out > 0 and out[#out].kind ~= "blank" then
      out[#out + 1] = { kind = "blank", indent = 0 }
    end
    prev = kind
  end
  local function interrupts(j)
    local l = lines[j]
    local ind = lead(l)
    return fence(l, ind) or heading(l, ind) or ishr(l, ind) or isquote(l, ind) or listitem(l, ind) or tablestart(lines, j)
  end
  local function codeline(t)
    t = tabs(t)
    local w = wl(t)
    if w <= W then
      local ln = { kind = "code", indent = ctx.indent }
      if t ~= "" then ln[1] = { t = t, s = "k" } end
      out[#out + 1] = ln
    elseif opts.code_wrap == false then
      out[#out + 1] = { kind = "code", indent = ctx.indent, { t = (fit(t, W - 1)) .. "\226\128\166", s = "k" } }
    else
      while w > W do
        local pre, rest = fit(t, W)
        if pre == "" then pre = unicode.sub(t, 1, 1); rest = ssub(t, #pre + 1) end
        out[#out + 1] = { kind = "code", indent = ctx.indent, { t = pre, s = "k" } }
        t = rest; w = wl(t)
      end
      out[#out + 1] = { kind = "code", indent = ctx.indent, { t = t, s = "k" } }
    end
  end

  local function rendertable(head, rows)
    local nc = #head
    local sepw, minw = 3, 3
    if nc * 3 + 3 * (nc - 1) > W then sepw, minw = 1, 1 end
    while nc > 1 and nc + sepw * (nc - 1) > W do nc = nc - 1 end
    local data, wd = {}, {}
    local function addrow(cells, base)
      local r = {}
      for c = 1, nc do
        local segs = inline(cells[c] or "", base)
        local w = 0
        for _, sg in ipairs(segs) do w = w + wl(sg.t) end
        r[c] = segs
        if w > (wd[c] or 1) then wd[c] = w end
      end
      data[#data + 1] = r
    end
    addrow(head, "b")
    for _, r in ipairs(rows) do addrow(r, "n") end
    local total = sepw * (nc - 1)
    for c = 1, nc do wd[c] = wd[c] or 1; total = total + wd[c] end
    while total > W do
      local m = 1
      for c = 2, nc do if wd[c] > wd[m] then m = c end end
      if wd[m] <= minw then break end
      wd[m] = wd[m] - 1; total = total - 1
    end
    local sepstr = sepw == 3 and " \226\148\130 " or "\226\148\130"
    local kind = ctx.kind or "table"
    for ri, r in ipairs(data) do
      local cl, h = {}, 1
      for c = 1, nc do
        cl[c] = {}
        wrap(r[c], wd[c], cl[c], nil, 0, 0, nil)
        if #cl[c] > h then h = #cl[c] end
      end
      for k = 1, h do
        local line = { kind = kind, indent = ctx.indent }
        for c = 1, nc do
          local ln, cw = cl[c][k], 0
          if ln then
            for _, sg in ipairs(ln) do line[#line + 1] = sg; cw = cw + wl(sg.t) end
          end
          if c < nc then
            if wd[c] > cw then line[#line + 1] = { t = srep(" ", wd[c] - cw), s = "n" } end
            line[#line + 1] = { t = sepstr, s = "m" }
          end
        end
        out[#out + 1] = line
      end
      if ri == 1 then
        local parts = {}
        for c = 1, nc do
          local len = wd[c] + (sepw == 3 and ((c > 1 and 1 or 0) + (c < nc and 1 or 0)) or 0)
          parts[#parts + 1] = srep("\226\148\128", len)
        end
        out[#out + 1] = { kind = kind, indent = ctx.indent, { t = tconcat(parts, "\226\148\188"), s = "m" } }
      end
    end
  end

  while i <= n do
    local l = lines[i]
    if isblank(l) then
      i = i + 1
    else
      local ind = lead(l)
      local fc, fk, lang = fence(l, ind)
      local hk, htext = heading(l, ind)
      if fc then
        begin("code")
        i = i + 1
        if lang ~= "" and opts.lang_label ~= false then
          out[#out + 1] = { kind = "code", indent = ctx.indent, { t = lang, s = "m" } }
        end
        while i <= n and not closes(lines[i], fc, fk) do
          local cl = lines[i]
          local ci = lead(cl)
          codeline(ssub(cl, (ci < ind and ci or ind) + 1))
          i = i + 1
        end
        i = i + 1
      elseif hk then
        begin("h")
        wrap(inline(htext, "h"), W, out, ctx.kind or (hk > 3 and "h3" or "h" .. hk), ctx.indent, ctx.indent, nil)
        stack = {}
        i = i + 1
      elseif ishr(l, ind) then
        begin("hr")
        out[#out + 1] = { kind = "hr", indent = ctx.indent }
        stack = {}
        i = i + 1
      elseif isquote(l, ind) then
        local q = {}
        while i <= n and isquote(lines[i], lead(lines[i])) do
          local rest = ssub(lines[i], lead(lines[i]) + 2)
          if sbyte(rest, 1) == 32 then rest = ssub(rest, 2) end
          q[#q + 1] = rest
          i = i + 1
        end
        begin("quote")
        blocks(q, ctx.kind and ctx or { indent = ctx.indent + 2, kind = "quote", w = W - 2 }, out, opts)
        stack = {}
      elseif tablestart(lines, i) then
        local head, rows = splitcells(l), {}
        i = i + 2
        while i <= n and not isblank(lines[i]) and sfind(lines[i], "|", 1, true) do
          rows[#rows + 1] = splitcells(lines[i]); i = i + 1
        end
        begin("table")
        rendertable(head, rows)
        stack = {}
      else
        local item = listitem(l, ind)
        if item then
          local ls = { item.text }
          i = i + 1
          while i <= n and not isblank(lines[i]) and not interrupts(i) do ls[#ls + 1] = lines[i]; i = i + 1 end
          while #stack > 0 and ind < stack[#stack].ind do stack[#stack] = nil end
          if #stack == 0 or ind >= stack[#stack].ind + 2 then stack[#stack + 1] = { ind = ind } end
          local level, ent = #stack, stack[#stack]
          local rel = level > 1 and stack[level - 1].off or 0
          local text, marker = ls[1], nil
          local h4 = ssub(text, 1, 4)
          if h4 == "[ ] " then marker = "\226\152\144"; ls[1] = ssub(text, 5)
          elseif h4 == "[x] " or h4 == "[X] " then marker = "\226\152\145"; ls[1] = ssub(text, 5) end
          marker = marker or (item.num and (item.num .. item.delim)) or BULLETS[level > 3 and 3 or level]
          local pw = wl(marker) + 1
          if rel + pw + 8 > W then rel = W - pw - 8 > 0 and W - pw - 8 or 0 end
          ent.off = rel + pw
          begin("li")
          wrap(inline(join(ls), "n"), W - rel - pw, out, ctx.kind or "li", ctx.indent + rel, ctx.indent + rel + pw,
            { t = marker .. " ", s = "m" })
        else
          local ls = { l }
          i = i + 1
          while i <= n and not isblank(lines[i]) and not interrupts(i) do ls[#ls + 1] = lines[i]; i = i + 1 end
          local pind = 0
          if #stack > 0 and ind >= 2 then pind = #stack * 2 else stack = {} end
          if pind + 8 > W then pind = 0 end
          begin(pind > 0 and "pli" or "p")
          wrap(inline(join(ls), "n"), W - pind, out, ctx.kind or (pind > 0 and "li" or "p"), ctx.indent + pind, ctx.indent + pind, nil)
        end
      end
    end
  end
end

function M.render(text, width, opts)
  opts = opts or {}
  width = tonumber(width) or 80
  if width < 10 then width = 10 end
  local out = {}
  blocks(split_lines(tostring(text or "")), { indent = 0, w = width }, out, opts)
  while #out > 0 and out[#out].kind == "blank" do out[#out] = nil end
  return out
end

return M
