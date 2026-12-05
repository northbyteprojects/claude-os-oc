assert(load(host.read("test/strict.lua"), "=strict"))()
local md = T.load("md")

-- ---------------------------------------------------------------- helpers
local function flat(line)
  local p = {}
  for _, sg in ipairs(line) do p[#p + 1] = sg.t end
  return table.concat(p)
end
local function lw(line)
  local w = line.indent or 0
  for _, sg in ipairs(line) do w = w + unicode.wlen(sg.t) end
  return w
end
local KINDS = { p = 1, h1 = 1, h2 = 1, h3 = 1, code = 1, quote = 1, li = 1, hr = 1, blank = 1, table = 1 }
local STYLES = { n = 1, b = 1, i = 1, bi = 1, c = 1, h = 1, k = 1, m = 1, a = 1, u = 1, s = 1 }
-- renders, checks the invariants every output must keep, returns the lines
local function R(text, width, opts)
  local lines = md.render(text, width, opts)
  T.ok(#lines == 0 or lines[1].kind ~= "blank", "no leading blank: " .. text:sub(1, 30))
  T.ok(#lines == 0 or lines[#lines].kind ~= "blank", "no trailing blank: " .. text:sub(1, 30))
  for k, l in ipairs(lines) do
    T.ok(KINDS[l.kind], "kind " .. tostring(l.kind))
    T.ok(type(l.indent) == "number", "indent number")
    T.ok(lw(l) <= width, "width " .. lw(l) .. " > " .. width .. ": " .. flat(l))
    if k > 1 then T.ok(not (l.kind == "blank" and lines[k - 1].kind == "blank"), "double blank") end
    local prev
    for _, sg in ipairs(l) do
      T.ok(STYLES[sg.s], "style " .. tostring(sg.s))
      T.ok(sg.t ~= "", "empty segment")
      T.ok(not prev or prev.s ~= sg.s or l.kind == "table", "unmerged adjacent same style: " .. flat(l))
      prev = sg
    end
  end
  return lines
end
local function texts(lines)
  local t = {}
  for _, l in ipairs(lines) do t[#t + 1] = flat(l) end
  return t
end
local function joined(lines) return table.concat(texts(lines), "|") end
local function styles(line)
  local t = {}
  for _, sg in ipairs(line) do t[#t + 1] = sg.s .. ":" .. sg.t end
  return table.concat(t, "|")
end

-- ---------------------------------------------------------------- paragraphs and wrapping
do
  local l = R("hello world", 80)
  T.eq(#l, 1, "one line"); T.eq(l[1].kind, "p"); T.eq(flat(l[1]), "hello world"); T.eq(l[1].indent, 0)
  T.eq(#R("", 80), 0, "empty text")
  T.eq(#R("\n\n  \n", 80), 0, "blank text")
  T.eq(joined(R("one\ntwo\nthree", 80)), "one two three", "soft breaks join")
  T.eq(joined(R("one  \ntwo\\\nthree", 80)), "one|two|three", "hard breaks")
  T.eq(joined(R("a\n\n\n\nb", 80)), "a||b", "blank collapse")
  local text = "the quick brown fox jumps over the lazy dog and keeps running far away"
  for _, w in ipairs({ 10, 37, 80, 158 }) do
    local ls = R(text, w)
    local back = {}
    for _, x in ipairs(ls) do back[#back + 1] = flat(x) end
    T.eq(table.concat(back, " "), text, "wrap roundtrip at " .. w)
    if w == 10 then T.ok(#ls >= 7, "narrow wrap makes many lines") end
  end
  T.eq(joined(R("aaa bbb cc", 10)), "aaa bbb cc", "exact fit")
  T.eq(joined(R("aaaa bbbb cccc", 10)), "aaaa bbbb|cccc", "break at space, space dropped")
  -- word made of several styles stays together
  local ls = R("xxxx xxxx **foo**bar baz", 14)
  T.eq(joined(ls), "xxxx xxxx|foobar baz", "mixed-style word not split")
  T.eq(ls[2][1].s, "b"); T.eq(ls[2][2].s, "n"); T.eq(ls[2][2].t, "bar baz", "adjacent same style merged")
  -- long words
  ls = R("short " .. string.rep("x", 25) .. " tail", 10)
  T.eq(joined(ls), "short|xxxxxxxxxx|xxxxxxxxxx|xxxxx tail", "long word hard split")
  ls = R(string.rep("w", 30), 10)
  T.eq(#ls, 3)
  -- style preserved across hard split
  ls = R("**" .. string.rep("b", 15) .. "**", 10)
  T.eq(#ls, 2); T.eq(ls[1][1].s, "b"); T.eq(ls[2][1].s, "b")
end

-- ---------------------------------------------------------------- unicode widths
do
  local cjk = "\228\184\173" -- U+4E2D, 2 cells
  local ls = R(string.rep(cjk, 12), 10)
  T.eq(#ls, 3, "cjk 24 cells at 10 -> 5 chars per line"); T.eq(unicode.wlen(flat(ls[1])), 10)
  T.eq(unicode.len(flat(ls[3])), 2)
  -- a 2-cell char that doesn't fit moves to the next line
  ls = R(string.rep("a", 9) .. cjk .. cjk, 10)
  T.eq(flat(ls[1]), string.rep("a", 9), "wide char moves to next line")
  T.eq(flat(ls[2]), cjk .. cjk)
  -- word boundary: cjk then spaces
  ls = R("aaaa " .. cjk .. cjk .. cjk .. " bb", 10)
  T.eq(joined(ls), "aaaa|" .. cjk .. cjk .. cjk .. " bb", "cjk at wrap boundary")
  local emoji = "\240\159\152\128" -- U+1F600, 2 cells
  ls = R(string.rep(emoji, 7), 10)
  T.eq(#ls, 2); T.eq(unicode.wlen(flat(ls[1])), 10)
  ls = R("see " .. emoji .. " now " .. emoji .. emoji .. emoji, 12)
  T.ok(#ls >= 2)
  -- accented (1 cell) text wraps by cells, not bytes
  ls = R(string.rep("\195\169", 25), 10)
  T.eq(#ls, 3); T.eq(unicode.len(flat(ls[1])), 10)
  for _, w in ipairs({ 10, 11, 37 }) do R(string.rep(cjk .. "ab ", 40), w) end
  -- no broken UTF-8 anywhere: re-encoding via unicode.len/sub never changes text
  for _, l in ipairs(R(string.rep(emoji .. cjk .. "e\195\169 ", 30), 13)) do
    local t = flat(l)
    T.eq(unicode.sub(t, 1, unicode.len(t)), t, "valid utf-8")
  end
end

-- ---------------------------------------------------------------- headings
do
  local l = R("# Title\n## Two ##\n### Three\n#### Four\n###### Six\n####### seven\n#hash", 40)
  T.eq(joined(l), "Title||Two||Three||Four||Six||####### seven #hash")
  T.eq(l[1].kind, "h1"); T.eq(l[3].kind, "h2"); T.eq(l[5].kind, "h3"); T.eq(l[7].kind, "h3"); T.eq(l[9].kind, "h3")
  T.eq(l[11].kind, "p"); T.eq(l[1][1].s, "h")
  l = R("## a very long heading that needs to wrap around the screen", 20)
  T.ok(#l >= 3); for _, x in ipairs(l) do T.eq(x.kind, "h2") end
  l = R("# Use `code` and **bold** here", 40)
  T.eq(flat(l[1]), "Use code and bold here")
  T.eq(l[1][2].s, "c"); T.eq(l[1][4].s, "h", "bold inside heading stays heading style")
  T.eq(joined(R("text\n# head\nmore", 40)), "text||head||more", "heading interrupts paragraph")
end

-- ---------------------------------------------------------------- inline
do
  local l = R("a **bold** b *it* c _it2_ d __bd__ e ***both*** f `co de` g ~~gone~~ h", 80)
  T.eq(flat(l[1]), "a bold b it c it2 d bd e both f co de g gone h")
  T.eq(styles(l[1]), "n:a |b:bold|n: b |i:it|n: c |i:it2|n: d |b:bd|n: e |bi:both|n: f |c:co de|n: g |s:gone|n: h")
  local want = { "bold:b", "it:i", "it2:i", "bd:b", "both:bi", "co de:c", "gone:s" }
  local got = {}
  for _, sg in ipairs(l[1]) do if sg.s ~= "n" then got[#got + 1] = sg.t .. ":" .. sg.s end end
  T.eq(table.concat(got, ","), table.concat(want, ","), "inline styles")
  -- markers removed, escapes
  T.eq(flat(R("\\*not italic\\* and \\_x\\_ and \\\\ and \\q", 80)[1]), "*not italic* and _x_ and \\ and \\q")
  -- snake_case and urls stay intact
  T.eq(flat(R("use snake_case_identifier and __init__.py or my_var_name_here ok", 80)[1]),
    "use snake_case_identifier and init.py or my_var_name_here ok", "snake_case literal (dunder becomes bold)")
  l = R("call some_function_name(arg_one, arg_two) now", 80)
  T.eq(flat(l[1]), "call some_function_name(arg_one, arg_two) now"); T.eq(#l[1], 1)
  l = R("go to https://example.com/a_b_c/d_e?x=1&y_z=2 now.", 80)
  T.eq(flat(l[1]), "go to https://example.com/a_b_c/d_e?x=1&y_z=2 now.")
  T.eq(l[1][2].s, "a"); T.eq(l[1][2].t, "https://example.com/a_b_c/d_e?x=1&y_z=2")
  l = R("(see https://example.com/x_y_z), ok", 80)
  T.eq(l[1][2].t, "https://example.com/x_y_z", "trailing ), trimmed"); T.eq(l[1][2].s, "a")
  l = R("<https://a.b/c_d_e> and <notaurl>", 80)
  T.eq(flat(l[1]), "https://a.b/c_d_e and <notaurl>"); T.eq(l[1][1].s, "a")
  -- links
  l = R("see [the docs](https://x.org/d_1) now and [same](same) end", 80)
  T.eq(flat(l[1]), "see the docs (https://x.org/d_1) now and same end")
  T.eq(styles(l[1]), "n:see |a:the docs|n: |u:(https://x.org/d_1)|n: now and |a:same|n: end")
  l = R("[https://x.org](https://x.org) end", 80)
  T.eq(styles(l[1]), "a:https://x.org|n: end", "no url shown when equal to text")
  l = R("[unclosed(text) and [x]", 80)
  T.eq(flat(l[1]), "[unclosed(text) and [x]")
  -- code spans
  l = R("run `a b  c` ok and ``x ` y`` and `unclosed", 80)
  T.eq(flat(l[1]), "run a b  c ok and x ` y and `unclosed")
  l = R("aaa `one two three` bbb", 14)
  T.eq(joined(l), "aaa|one two three|bbb", "code span not split")
  l = R("`" .. string.rep("z", 25) .. "`", 10)
  T.eq(#l, 3, "long code span hard split")
  -- unclosed markers render literally
  T.eq(flat(R("start **bold never closed", 80)[1]), "start **bold never closed")
  T.eq(flat(R("start *it never closed and 2 * 3 * 4", 80)[1]), "start *it never closed and 2 * 3 * 4")
  T.eq(flat(R("a ~~gone", 80)[1]), "a ~~gone")
  T.eq(flat(R("**", 80)[1]), "**")
  T.eq(flat(R("a * b", 80)[1]), "a * b")
  T.eq(flat(R("2*3*4", 80)[1]), "234", "intraword * is emphasis")
  l = R("**bold *both* bold**", 80)
  T.eq(styles(l[1]), "b:bold |bi:both|b: bold")
  T.eq(l[1][1].s, "b"); T.eq(l[1][2].s, "bi"); T.eq(l[1][3].s, "b")
  l = R("**Note:** text", 80)
  T.eq(styles(l[1]), "b:Note:|n: text")
end

-- ---------------------------------------------------------------- code blocks
do
  local l = R("before\n```lua\nlocal x = 1\n\n  if x then end\n```\nafter", 40)
  T.eq(joined(l), "before||lua|local x = 1||  if x then end||after", "fence with label")
  T.eq(l[3].kind, "code"); T.eq(l[3][1].s, "m"); T.eq(l[4].kind, "code"); T.eq(l[4][1].s, "k")
  T.eq(l[5].kind, "code"); T.eq(#l[5], 0, "empty code line has no segments")
  T.eq(l[7].kind, "blank"); T.eq(l[8].kind, "p")
  l = R("```lua\nx = *not* **markdown** `here`\n```", 40, { lang_label = false })
  T.eq(joined(l), "x = *not* **markdown** `here`", "verbatim, no label")
  l = R("~~~\nplain\n~~~", 40)
  T.eq(joined(l), "plain", "no language -> no label")
  l = R("```\none\n``````\nafter", 40)
  T.eq(joined(l), "one||after", "longer closing fence")
  -- unclosed (streaming)
  l = R("text\n```python\nprint(1)\nprint(", 40)
  T.eq(joined(l), "text||python|print(1)|print(", "unclosed fence renders rest as code")
  T.eq(joined(R("```py", 40)), "py", "fence just opened")
  T.eq(joined(R("```", 40)), "", "bare fence")
  -- tabs
  l = R("```\n\tindent\n\t\ttwo\na\tb\n```", 40)
  T.eq(joined(l), "    indent|        two|a    b", "tabs -> 4 spaces")
  -- long line wraps (hard) and truncates
  local long = string.rep("0123456789", 5)
  l = R("```\n" .. long .. "\n```", 20)
  T.eq(#l, 3); T.eq(l[1].indent, 0); T.eq(l[2].indent, 0); T.eq(flat(l[1]), long:sub(1, 20)); T.eq(flat(l[3]), long:sub(41))
  l = R("```\n" .. long .. "\n```", 20, { code_wrap = false })
  T.eq(#l, 1); T.eq(flat(l[1]), long:sub(1, 19) .. "\226\128\166"); T.eq(unicode.wlen(flat(l[1])), 20)
  l = R("```\n" .. string.rep("\228\184\173", 20) .. "\n```", 11)
  T.eq(#l, 4, "wide chars in code wrap by cells")
  -- fence inside a list keeps its content
  l = R("1. run:\n   ```sh\n   make all\n   ```\n2. done", 40)
  T.eq(joined(l), "1. run:||sh|make all||2. done")
end

-- ---------------------------------------------------------------- lists
do
  local l = R("- one\n- two\n  - nested a\n  - nested b\n    - deep\n- three", 40)
  T.eq(joined(l), "\226\128\162 one|\226\128\162 two|\226\151\166 nested a|\226\151\166 nested b|\226\150\170 deep|\226\128\162 three")
  for _, x in ipairs(l) do T.eq(x.kind, "li") end
  T.eq(l[1].indent, 0); T.eq(l[3].indent, 2); T.eq(l[5].indent, 4)
  T.eq(l[1][1].s, "m"); T.eq(l[1][1].t, "\226\128\162 ")
  l = R("* a\n+ b\n- c", 40)
  T.eq(#l, 3)
  l = R("1. first\n2. second\n10) tenth\n   - sub", 40)
  T.eq(joined(l), "1. first|2. second|10) tenth|\226\151\166 sub")
  T.eq(flat(l[1]), "1. first"); T.eq(flat(l[3]), "10) tenth"); T.eq(l[4].indent, 4, "nested under ordered text")
  -- wrapped continuation lines align under the text
  l = R("- alpha beta gamma delta epsilon zeta eta theta", 20)
  T.ok(#l >= 3)
  T.eq(l[1].indent, 0); T.eq(l[2].indent, 2); T.eq(l[3].indent, 2); T.eq(l[2][1].s, "n")
  l = R("1. alpha beta gamma delta epsilon zeta eta", 20)
  T.eq(l[2].indent, 3)
  l = R("- a\n  - alpha beta gamma delta epsilon zeta eta theta", 20)
  T.eq(l[2].indent, 2); T.eq(l[3].indent, 4)
  -- lazy continuation, inline in items, tasks
  l = R("- one\ncontinued\n- two **b**", 40)
  T.eq(joined(l), "\226\128\162 one continued|\226\128\162 two b")
  l = R("- [ ] todo\n- [x] done\n- [X] done2\n- [] not task", 40)
  T.eq(joined(l), "\226\152\144 todo|\226\152\145 done|\226\152\145 done2|\226\128\162 [] not task")
  -- list after paragraph and loose lists
  l = R("Intro:\n- a\n\n- b\n\nOutro", 40)
  T.eq(joined(l), "Intro:||\226\128\162 a|\226\128\162 b||Outro")
  T.eq(joined(R("- a\n---\n- b", 40)), "\226\128\162 a||||\226\128\162 b")
  -- streaming: list cut mid-item, bare marker
  T.eq(joined(R("- one\n-", 40)), "\226\128\162 one -")
  T.eq(joined(R("- one\n- tw", 40)), "\226\128\162 one|\226\128\162 tw")
  T.eq(joined(R("1. one\n2.", 40)), "1. one 2.", "marker without space is text")
  T.eq(joined(R("- ", 40)), "\226\128\162 ", "empty item")
  -- very deep nesting at narrow width still fits
  R("- a\n  - b\n    - c\n      - d\n        - e text text text text", 10)
  -- paragraph indented under a list item
  l = R("1. item\n\n   more text here\n2. next", 40)
  T.eq(joined(l), "1. item||more text here||2. next")
  T.eq(l[3].kind, "li")
end

-- ---------------------------------------------------------------- quotes and rules
do
  local l = R("> quoted text here\n> more\n\nafter", 40)
  T.eq(joined(l), "quoted text here more||after"); T.eq(l[1].kind, "quote"); T.eq(l[1].indent, 2); T.eq(l[3].kind, "p")
  l = R("> " .. string.rep("word ", 20), 20)
  T.ok(#l >= 5); for _, x in ipairs(l) do T.eq(x.kind, "quote"); T.eq(x.indent, 2) end
  l = R(">> nested\n> > also\n>no space", 40)
  T.eq(joined(l), "nested also||no space")
  T.eq(l[1].indent, 2)
  l = R("> # Head\n> - item\n> **b**", 40)
  T.eq(joined(l), "Head||\226\128\162 item b")
  T.eq(l[1].kind, "quote"); T.eq(l[1][1].s, "h")
  l = R("a\n---\nb\n***\nc\n___\nd\n- - -", 40)
  T.eq(joined(l), "a||||b||||c||||d||", "rules")
  T.eq(l[3].kind, "hr"); T.eq(#l[3], 0); T.eq(l[3].indent, 0)
  T.eq(R("**bold** text", 40)[1].kind, "p", "not a rule")
  T.eq(R("--", 40)[1].kind, "p")
end

-- ---------------------------------------------------------------- tables
do
  local t = "| Name | Qty |\n|------|----:|\n| apple | 3 |\n| kiwi | 12 |"
  local l = R(t, 40)
  T.eq(#l, 4)
  T.eq(flat(l[1]), "Name  \226\148\130 Qty", "header row")
  T.eq(flat(l[2]), "\226\148\128\226\148\128\226\148\128\226\148\128\226\148\128\226\148\128\226\148\188\226\148\128\226\148\128\226\148\128\226\148\128", "rule row")
  T.eq(flat(l[3]), "apple \226\148\130 3")
  T.eq(flat(l[4]), "kiwi  \226\148\130 12")
  for _, x in ipairs(l) do T.eq(x.kind, "table") end
  T.eq(l[1][1].s, "b"); T.eq(l[2][1].s, "m"); T.eq(l[1][#l[1] - 1].s, "m")
  T.eq(unicode.wlen(flat(l[2])), unicode.wlen(flat(l[3])) == 8 and 11 or 11)
  -- no outer pipes, inline formatting, escaped pipe
  l = R("a | b\n--|--\n`x` | **y** \\| z", 40)
  T.eq(joined(l), "a \226\148\130 b|\226\148\128\226\148\128\226\148\188\226\148\128\226\148\128\226\148\128\226\148\128\226\148\128\226\148\128|x \226\148\130 y | z")
  T.eq(flat(l[3]), "x \226\148\130 y | z")
  -- wider than the width: shrinks and wraps cells
  local wide = "| Column A | Column B |\n|---|---|\n| " .. string.rep("alpha ", 8) .. "| " .. string.rep("beta ", 8) .. "|\n| s | t |"
  for _, w in ipairs({ 10, 20, 37, 60 }) do
    l = R(wide, w)
    T.ok(#l >= 4, "table rows at " .. w)
    local rule = flat(l[2])
    T.ok(unicode.wlen(rule) <= w)
  end
  l = R(wide, 30)
  T.ok(#l > 4, "wrapped cells make extra lines")
  T.eq(l[2].kind, "table")
  -- a long single word in a cell
  R("| a | b |\n|-|-|\n| " .. string.rep("x", 100) .. " | y |", 30)
  -- many columns at narrow width
  R("| a | b | c | d | e | f | g | h |\n|-|-|-|-|-|-|-|-|\n| 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |", 10)
  -- cjk cells
  l = R("| \228\184\173\228\184\173 | x |\n|-|-|\n| a | \228\184\173 |", 40)
  T.eq(flat(l[1]), "\228\184\173\228\184\173 \226\148\130 x"); T.eq(flat(l[3]), "a    \226\148\130 \228\184\173")
  -- streaming: header without separator is a paragraph; separator without rows is a table
  T.eq(R("| a | b |", 40)[1].kind, "p")
  l = R("| a | b |\n|---|---|", 40)
  T.eq(#l, 2); T.eq(l[1].kind, "table")
  T.eq(joined(R("| a | b |\n|---|---|\n| 1 |", 40)), "a \226\148\130 b|\226\148\128\226\148\128\226\148\188\226\148\128\226\148\128|1 \226\148\130 ")
  -- paragraph before and after
  l = R("intro\n\n" .. t .. "\n\nafter", 40)
  T.eq(l[1].kind, "p"); T.eq(l[2].kind, "blank"); T.eq(l[3].kind, "table"); T.eq(l[#l].kind, "p")
end

-- ---------------------------------------------------------------- block mix and blanks
do
  local l = R("# T\npara\n- a\n- b\n```\ncode\n```\n> q\n| a |\n|---|\n| 1 |\ntail", 40)
  local kinds = {}
  for _, x in ipairs(l) do kinds[#kinds + 1] = x.kind end
  T.eq(table.concat(kinds, ","), "h1,blank,p,blank,li,li,blank,code,blank,quote,blank,table,table,table,blank,p")
end

-- ---------------------------------------------------------------- long single line, streaming, performance
do
  local words = {}
  local seed = 7
  while #table.concat(words, " ") < 3000 do
    seed = (seed * 1103 + 12345) % 65536
    words[#words + 1] = string.rep("abcdefghij", 2):sub(1, seed % 9 + 2)
    if seed % 11 == 0 then words[#words] = "**" .. words[#words] .. "**" end
    if seed % 11 ~= 0 and seed % 13 == 0 then words[#words] = "`" .. words[#words] .. "`" end
    if seed % 11 ~= 0 and seed % 13 ~= 0 and seed % 17 == 0 then words[#words] = "snake_case_" .. words[#words] end
  end
  local para = table.concat(words, " ")
  T.ok(#para >= 3000)
  local t0 = host.time()
  local l
  for _, w in ipairs({ 10, 37, 80, 158 }) do l = R(para, w) end
  print(string.format("3000-char paragraph: %d bytes, 4 widths in %.1f ms", #para, (host.time() - t0) * 1000))
  T.ok(#l >= 15)
  -- the text survives: strip markers and compare words
  local plain = para
  for _, m in ipairs({ "**", "`" }) do
    local parts, i = {}, 1
    while true do
      local j = plain:find(m, i, true)
      if not j then parts[#parts + 1] = plain:sub(i); break end
      parts[#parts + 1] = plain:sub(i, j - 1); i = j + #m
    end
    plain = table.concat(parts)
  end
  local back = {}
  for _, x in ipairs(R(para, 80)) do back[#back + 1] = flat(x) end
  T.eq(table.concat(back, " "), plain, "3000-char paragraph keeps its text")
  -- a long unbroken line with CJK
  t0 = host.time()
  R(string.rep("\228\184\173\230\150\135 ", 800), 60)
  R(string.rep("\228\184\173", 3000), 60)
  print(string.format("CJK 3000+: %.1f ms", (host.time() - t0) * 1000))
  -- long code line and long table row
  R("```\n" .. string.rep("x", 3000) .. "\n```", 80)
  R("| a | b |\n|-|-|\n| " .. para .. " | " .. para .. " |", 80)
  R("- " .. para, 80)
  R("> " .. para, 80)
  -- every prefix of a document renders (streaming)
  local doc = "# Title\n\nSome **bold** and `code` text with a [link](http://a.b/c_d).\n\n- one\n  - two *x*\n1. n\n\n```lua\nlocal a = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n> quote _it_\n\n~~~\nraw\n"
  for n = 1, #doc do
    local ok, err = pcall(md.render, doc:sub(1, n), 24)
    T.ok(ok, "prefix " .. n .. ": " .. tostring(err))
    if ok then R(doc:sub(1, n), 24) end
  end
  -- CRLF input
  T.eq(joined(R("a\r\nb\r\n\r\n# h\r\n", 40)), "a b||h")
  -- nil / odd input
  T.eq(#md.render(nil, 40), 0)
  T.eq(#md.render("x", 3), 1, "width clamps to 10")
end

-- ---------------------------------------------------------------- benchmark: ~20 KB realistic reply
do
  local sect = [[
## Setting up the thing

Here is a **short overview** of how the `config` module works. It reads `settings.json`, merges it with the
defaults (see [the docs](https://example.com/docs/config_module)) and exposes a single function, `load_config()`.
A paragraph like this one is typically a few hundred bytes long and has *some* emphasis, a snake_case_name,
and a URL like https://example.com/a/very/long/path_with_underscores/and/more?query=1&other=2 in the middle.

### Steps

1. Install the package with `pip install thing`.
2. Create a file called `thing.toml` with these keys:
   - `name`: the display name, which can be fairly long and will need to wrap on a narrow screen
   - `port`: a number between 1 and 65535
   - [ ] optional: `debug`
3. Run it and check the output.

```python
def load_config(path="settings.json", defaults=None):
    """Load the config and merge it with defaults."""
    with open(path) as f:
        data = json.load(f)
    merged = dict(defaults or {})
    merged.update(data)  # later keys win, so user settings override the defaults entirely
    return merged
```

| Option | Default | Meaning |
|--------|---------|---------|
| `name` | none | Display name shown in the title bar of the window and in the task list |
| `port` | 8080 | TCP port to listen on |
| `debug` | false | Enables verbose logging, which is slow |

> Note: this is a quoted remark that goes on for a while so that it wraps at least once or twice on the screen.

---

]]
  local doc = {}
  while #table.concat(doc) < 20000 do doc[#doc + 1] = sect end
  doc = table.concat(doc)
  local n = 10
  local t0 = host.time()
  local l
  for _ = 1, n do l = md.render(doc, 120) end
  local ms = (host.time() - t0) * 1000 / n
  print(string.format("benchmark: %d bytes -> %d lines, width 120, average %.1f ms over %d renders", #doc, #l, ms, n))
  R(doc, 120); R(doc, 40)
  T.ok(#l > 200)
end

T.done("md")
