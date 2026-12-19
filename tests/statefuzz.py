#!/usr/bin/env python3
"""Drive one nvim through edits, undo, option changes, resizes, folds, buffer and filetype switches,
then compare every window's marks, row heights and text columns with a second, fresh nvim that is
given only the end state (text, window sizes, options, closed folds, cursors).

    python3 tests/statefuzz.py [--seeds N] [--steps N] [--first SEED] [--ops a,b,c] [--cursor-rows]

Standard library only. docs/design.md (自動のテスト) describes the checks. A seed that fails prints
its keys, which `--replay` plays again. A step whose nvim tree differs from a parse of its text
ends the seed unjudged, as in tests/fuzz.py.
"""

import argparse
import json
import random

import run

SIZE = (100, 40)

DOC = """\
# Title that is long enough to wrap in the narrow window xxxxxxxxxx yyyyyyyyyyyy zzzzzzzzzzzz

- [ ] task one
- bullet under <a@b.c>
  - nested bullet with a long text that goes on and on until it wraps in a narrow window for sure
  - [x] nested task

paragraph text here with [a link](https://x.org) and **bold text** and `code span` and more words to wrap
and <https://y.org> on the [next][] row

## Section with **bold** and `code` and [link](x)

| name | value |
|---|---:|
| one | [**1**](u) |
| two | 2 |

### Third

```lua
local x = 1
```

> - quoted bullet
> - [ ] quoted task
> quoted text that is long enough to wrap in the narrow window, with *emphasis* in it and more

---

```mermaid
graph TD
  A --> B
  B --> C
```

1. numbered
2. [ ] numbered task

| a | b |
|---|---|
| c | d |

text
#### Sub **four**
more text ~~struck~~ here
"""

DOC2 = """\
# 見出し with wide chars 漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字 and tail

\ttab indented text with **bold** and a\ttab inside the line that is long enough to wrap around
- item\twith tab and [link](https://example.com/a/very/long/url/that/goes/on) more more more more more
  1. nested ordered with `code` and *emph* and text that wraps in narrow windows for sure yes
     - deep bullet 漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字
> # quoted heading that is long enough to wrap in a narrow window okay
> > nested quote with [ref][r] and <https://auto.link/long/long/long/long/long/long/long>
> | q | t |
> |---|---|
> | 漢 | **b** |

- | in | list |
  |----|------|
  | x  | y    |

### H3 with `code` 絵文字 👍🏽 and [a](b) link in a heading that wraps wraps wraps wraps wraps wraps

***
Setext heading with **bold**
============================

  ```mermaid
  sequenceDiagram
    A->>B: hi
    B-->>A: yo
  ```

~~~
plain fence
~~~
##### H5 small
###### H6 smaller with a long text that should wrap when the window is narrow enough yes
<div>html block</div>

[r]: https://example.com
"""

EDITS = [
    "dd", "yyp", "yyP", "o- item<Esc>", "J", "x", "A x<Esc>", "I# <Esc>", "0d2l", ":m +1<CR>", ":m -2<CR>",
    "ddp", "cc- new<Esc>", "p", "dj", "o<Esc>", "A<CR>- [ ] typed<Esc>", "ddkP", "O```<Esc>", "yyjp",
    "0i<BS><Esc>", "A<Del><Esc>", "VjJ", "o| a | b |<Esc>", "I## <Esc>", "o|---|---|<Esc>", "A [l](u)<Esc>",
    "I> <Esc>", "0x", "d3j", "yip}p", "o---<Esc>", "A **b** and more text to make this line longer<Esc>",
    "O```mermaid<CR>graph LR<CR>X --> Y<CR>```<Esc>", ">>", "<lt><lt>", "gqq", "A |<Esc>", "ggdG", "P",
    ":g/^$/d<CR>", ":%s/a/aa/e<CR>", "5dd", "yy3p", "ddGp", ":2,5m$<CR>", ":1,3t.<CR>",
]
UNDOS = ["u", "u", "uu", "<C-r>", ":earlier 3<CR>", ":later 2<CR>", "uuu<C-r>", ":undo 0<CR>", "<C-r><C-r>"]
MOVES = ["gg", "G", "<C-d>", "<C-u>", "<C-e>", "<C-y>", "j", "k", "5j", "5k", "zz", "zt", "zb", "<C-f>", "<C-b>", "}", "{"]
WINDOW = ["<C-w>w", ":vertical resize 30<CR>", ":vertical resize 45<CR>", ":vertical resize 60<CR>",
          ":vertical resize 18<CR>", "TOGGLESPLIT", "RESIZE", ":vertical resize 3<CR>", ":vertical resize 8<CR>", ":vertical resize 1<CR>",
          ":vertical resize 12<CR>"]
OPTIONS = [
    ":setlocal wrap!<CR>", ":setlocal linebreak!<CR>", ":setlocal number!<CR>", ":setlocal relativenumber!<CR>",
    ":setlocal signcolumn=yes<CR>", ":setlocal signcolumn=auto<CR>", ":setlocal foldcolumn=2<CR>",
    ":setlocal foldcolumn=0<CR>", ":set showbreak=>><CR>", ":set showbreak=<CR>", ":setlocal breakindent!<CR>",
    ":setlocal breakindentopt=list:-1<CR>", ":setlocal breakindentopt=shift:2,list:-1<CR>",
    ":setlocal breakindentopt=sbr,list:-1<CR>",
    ":setlocal conceallevel=0<CR>", ":setlocal conceallevel=1<CR>", ":setlocal conceallevel=2<CR>",
    ":setlocal conceallevel=3<CR>", ":setlocal concealcursor=n<CR>", ":setlocal concealcursor=<CR>",
    ":setlocal list!<CR>", ":set cpoptions+=n<CR>", ":set cpoptions-=n<CR>", ":setlocal tabstop=4<CR>",
    ":setlocal tabstop=8<CR>", 
    ":setlocal numberwidth=6<CR>", ":setlocal numberwidth=4<CR>", ":setlocal listchars=eol:$,tab:>-<CR>",
    ":setlocal listchars=tab:>-<CR>", ":setlocal statuscolumn=%l\\ <CR>", ":setlocal statuscolumn=<CR>",
]
FOLDS = ["zfj", "zf2j", "zo", "zc", "zR", "zM", "zE", "zD", "zfip", "za", "zn", "zN", "zi"]
BUFFERS = [
    ":enew<CR>:buffer 1<CR>", ":set ft=text<CR>:set ft=markdown<CR>", ":tabnew<CR>:tabclose<CR>",
    ":silent w<CR>", ":silent w<CR>:e!<CR>", ":e<CR>", ":split<CR>:close<CR>", ":tab split<CR>:tabclose<CR>",
    ":setlocal ft=markdown<CR>",
    ":only<CR>", ":new<CR>:bwipeout<CR>", ":bdelete<CR>:buffer 1<CR>",
]
MODES = ["i", "A", "o", "O", "v", "V", "<C-v>", "vj", "Vjj", "vip", "<Esc>", "<Esc>", "<Esc>", "ihello ", "A world", "o| x | y |",
         "<CR>", "<BS>", "x", "j", "k", "typed **b** text ", "<C-o>j", "<C-o>k", "3j", "3k", "G", "gg", "d", "y", "J", "<C-w>w",
         "<Down>", "<Up>", "# ", "- ", "<C-c>"]
PREVIEW = [":%s/a/bb<Esc>", ":%s/# //<Esc>", ":s/.*//<Esc>", ":%s/\\n//<Esc>", ":%s/|/||<Esc>", ":%s/^/> <Esc>", ":%s/```/~~~<Esc>",
           ":%s/a/bb<CR>", ":%s/^#\\+ //<CR>", "qaA x<Esc>jq3@a", ":normal! Ax<CR>", ":normal! ddp<CR>", ":%s/-/*/<Esc>",
           ":lua vim.api.nvim_buf_set_lines(0, 2, 4, false, {'# new', '| p | q |', '|---|---|'})<CR>",
           ":lua vim.api.nvim_buf_set_text(0, 0, 0, 0, 2, {'## '})<CR>", ":2,9d<Esc>", ":%s/\\v(.*)\\n(.*)/\\2\\r\\1<Esc>"]
NOAU = [":noautocmd enew<CR>:noautocmd buffer 1<CR>", ":noautocmd wincmd w<CR>", "NOAUSPLIT", ":noautocmd tabnew<CR>:noautocmd tabclose<CR>",
        ":noautocmd edit<CR>", ":noautocmd setlocal wrap!<CR>", ":noautocmd setlocal number!<CR>", ":noautocmd vertical resize 30<CR>",
        ":noautocmd normal! ddp<CR>", ":noautocmd normal! Ax<CR>", ":set eventignore=all<CR>ddp:set eventignore=<CR>",
        ":set eventignore=all<CR>:vertical resize 50<CR>:setlocal linebreak!<CR>:set eventignore=<CR>",
        ":set eventignore=all<CR><C-w>w:set eventignore=<CR>", ":noautocmd setlocal conceallevel=3<CR>", ":noautocmd setlocal conceallevel=2<CR>",
        ":lua vim.api.nvim_buf_set_lines(0, 2, 4, false, {'# new', '| p | q |', '|---|---|'})<CR>",
        ":lua vim.api.nvim_win_set_cursor(0, {1, 0})<CR>", ":lua vim.api.nvim_win_set_width(0, 33)<CR>"]
CLASSES = {"noau": NOAU, "mode": MODES, "preview": PREVIEW, "edit": EDITS, "undo": UNDOS, "move": MOVES, "window": WINDOW, "option": OPTIONS, "fold": FOLDS, "buffer": BUFFERS}

WINOPTS = ["wrap", "linebreak", "number", "relativenumber", "signcolumn", "foldcolumn", "breakindent",
           "breakindentopt", "conceallevel", "concealcursor", "list", "listchars", "numberwidth", "statuscolumn",
           "foldenable", "showbreak"]
BUFOPTS = ["tabstop", "vartabstop", "shiftwidth", "expandtab"]
GLOBALS = ["showbreak", "cpoptions", "ambiwidth", "breakat", "display", "columns", "lines"]

STATE = """
local api = vim.api
local WINOPTS, BUFOPTS, GLOBALS, redraw = ...
if redraw then vim.cmd("redraw") end
local buf = api.nvim_get_current_buf()
local cur = api.nvim_get_current_win()
local out = { wins = {}, mode = api.nvim_get_mode().mode, errmsg = vim.v.errmsg, ft = vim.bo[buf].filetype,
  lines = api.nvim_buf_get_lines(buf, 0, -1, false), globals = {}, bufopts = {}, name = api.nvim_buf_get_name(buf),
  active = vim.treesitter.highlighter.active[buf] ~= nil }
vim.v.errmsg = ""
for _, name in ipairs(GLOBALS) do out.globals[name] = api.nvim_get_option_value(name, { scope = "global" }) end
for _, name in ipairs(BUFOPTS) do out.bufopts[name] = api.nvim_get_option_value(name, { buf = buf }) end
local function marks(win)
  local found, invalid = {}, 0
  for name, ns in pairs(api.nvim_get_namespaces()) do
    if name:match("^markdown_style%.win%d+$") and vim.list_contains(api.nvim__ns_get(ns).wins, win) then
      for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        local d = m[4]
        if d.invalid then
          invalid = invalid + 1
        else
          found[#found + 1] = ("%d:%d to %s:%s %s"):format(m[2], m[3], tostring(d.end_row), tostring(d.end_col),
            vim.inspect({ d.virt_text, d.virt_text_pos, d.virt_text_win_col, d.conceal, d.hl_group, d.virt_text_repeat_linebreak, d.priority, d.virt_lines, d.conceal_lines },
              { newline = "", indent = "" }))
        end
      end
    end
  end
  table.sort(found)
  return found, invalid
end
-- every namespace of the plugin that holds marks in buf but is scoped to no window of this tab
local stray = 0
local tabwins = api.nvim_tabpage_list_wins(0)
for name, ns in pairs(api.nvim_get_namespaces()) do
  if name:match("^markdown_style%.win%d+$") then
    local scoped = api.nvim__ns_get(ns).wins
    local live = false
    for _, w in ipairs(scoped) do live = live or api.nvim_win_is_valid(w) end
    if not live then stray = stray + #api.nvim_buf_get_extmarks(buf, ns, 0, -1, {}) end
  end
end
out.stray = stray
local text = table.concat(out.lines, "\\n") .. "\\n"
local function dump(node, acc)
  local a, b, c, d = node:range()
  acc[#acc + 1] = ("%s %d:%d-%d:%d"):format(node:type(), a, b, c, d)
  for child in node:iter_children() do dump(child, acc) end
  return acc
end
out.drift = false
local parser = vim.treesitter.get_parser(buf, "markdown", { error = false })
if parser then
  local have = table.concat(dump(parser:parse()[1]:root(), {}), "|")
  local want = table.concat(dump(vim.treesitter.get_string_parser(text, "markdown"):parse()[1]:root(), {}), "|")
  out.drift = have ~= want
end
if parser and not out.drift then
  local function trees(p)
    local found = {}
    local child = p:children().markdown_inline
    for _, tree in pairs(child and child:trees() or {}) do
      local root = tree:root()
      local a, b, c, d = root:range()
      found[("%d:%d-%d:%d %s"):format(a, b, c, d, root:sexpr())] = true
    end
    return found
  end
  local fresh = vim.treesitter.get_string_parser(text, "markdown")
  fresh:parse(true)
  parser:parse(true)
  local have = trees(parser)
  for tree in pairs(trees(fresh)) do
    if not have[tree] then out.drift = true end
  end
end
out.vstart = vim.fn.getpos("v")
-- The marks first: nvim_win_call makes a window current for a while, and a row measured there
-- reveals that window's cursor row until its next redraw.
local taken = {}
for _, w in ipairs(tabwins) do
  if api.nvim_win_get_config(w).relative == "" and api.nvim_win_get_buf(w) == buf then
    local m, inv = marks(w)
    taken[w] = { m, inv }
  end
end
for _, w in ipairs(tabwins) do
  if api.nvim_win_get_config(w).relative == "" then
    local W = { width = api.nvim_win_get_width(w), height = api.nvim_win_get_height(w), cur = w == cur,
      cursor = api.nvim_win_get_cursor(w), same = api.nvim_win_get_buf(w) == buf, opts = {}, heights = {}, folds = {},
      textoff = vim.fn.getwininfo(w)[1].textoff,
      view = api.nvim_win_call(w, vim.fn.winsaveview),
      top = api.nvim_win_call(w, function() return vim.fn.line("w0") end),
      bot = api.nvim_win_call(w, function() return vim.fn.line("w$") end) }
    for _, name in ipairs(WINOPTS) do W.opts[name] = api.nvim_get_option_value(name, { win = w }) end
    if W.same then
      W.marks, W.invalid = taken[w][1], taken[w][2]
      api.nvim_win_call(w, function()
        local l, n = 1, api.nvim_buf_line_count(buf)
        while l <= n do
          local e = vim.fn.foldclosedend(l)
          if e ~= -1 then
            W.folds[#W.folds + 1] = { vim.fn.foldclosed(l), e }
            l = e + 1
          else
            l = l + 1
          end
        end
      end)
      for row = 0, #out.lines - 1 do
        W.heights[row + 1] = api.nvim_win_text_height(w, { start_row = row, end_row = row }).all
      end
      -- The text columns only: the fold column marks open folds, which the fresh nvim lacks.
      local pos = vim.fn.win_screenpos(w)
      local grid = {}
      for r = pos[1], pos[1] + W.height - 1 do
        local cells = {}
        for c = pos[2] + W.textoff, pos[2] + W.width - 1 do cells[#cells + 1] = vim.fn.screenstring(r, c) end
        grid[#grid + 1] = table.concat(cells)
      end
      W.grid = grid
    end
    out.wins[#out.wins + 1] = W
  end
end
return out
"""

BUILD = """
local api = vim.api
local S, path = ...
for name, value in pairs(S.globals) do
  if name ~= "columns" and name ~= "lines" then api.nvim_set_option_value(name, value, { scope = "global" }) end
end
vim.cmd.edit(vim.fn.fnameescape(path))
local buf = api.nvim_get_current_buf()
for name, value in pairs(S.bufopts) do api.nvim_set_option_value(name, value, { buf = buf }) end
for _ = 2, #S.wins do vim.cmd("vsplit") end
local wins = api.nvim_tabpage_list_wins(0)
local current
for i, W in ipairs(S.wins) do
  local w = wins[i]
  if i < #S.wins then api.nvim_win_set_width(w, W.width) end
  for name, value in pairs(W.opts) do api.nvim_set_option_value(name, value, { win = w, scope = "local" }) end
  api.nvim_win_call(w, function()
    vim.cmd("normal! zE")
    for _, f in ipairs(W.folds) do vim.cmd(("%d,%dfold"):format(f[1], f[2])) end
  end)
  api.nvim_win_set_cursor(w, W.cursor)
  api.nvim_win_call(w, function() vim.fn.winrestview(W.view) end)
  if W.cur then current = w end
end
api.nvim_set_current_win(current)
for i, W in ipairs(S.wins) do
  if i < #S.wins then api.nvim_win_set_width(wins[i], W.width) end
end
local cursor = api.nvim_win_get_cursor(current)
local m = S.mode:sub(1, 1)
if m == "i" then
  api.nvim_input("i")
elseif m == "v" or m == "V" or m == "\22" then
  api.nvim_win_set_cursor(current, { S.vstart[2], math.max(S.vstart[3] - 1, 0) })
  api.nvim_input(m == "\22" and "<C-v>" or m)
end
"""

FINISH = """
local S = ...
local m = S.mode:sub(1, 1)
if m == "v" or m == "V" or m == "\22" then
  for _, W in ipairs(S.wins) do
    if W.cur then vim.api.nvim_win_set_cursor(0, W.cursor) end
  end
end
"""

# Invariant 4 in the fresh nvim: each line's rows with the cursor elsewhere and with the cursor on it.
CURSOR_ROWS = """
local api = vim.api
local win = api.nvim_get_current_win()
local n = api.nvim_buf_line_count(0)
local away = {}
local function h(row) return api.nvim_win_text_height(win, { start_row = row, end_row = row }).all end
local diffs = {}
local start = api.nvim_win_get_cursor(win)
for row = 0, n - 1 do
  if vim.fn.foldclosed(row + 1) == -1 then
    -- away: the cursor on a far line
    local far = row < n / 2 and n or 1
    api.nvim_win_set_cursor(win, { far, 0 })
    vim.cmd("redraw")
    local a = h(row)
    api.nvim_win_set_cursor(win, { row + 1, 0 })
    vim.cmd("redraw")
    local b = h(row)
    if a ~= b then diffs[#diffs + 1] = ("line %d: %d rows away, %d rows under the cursor: %s"):format(row + 1, a, b, api.nvim_buf_get_lines(0, row, row + 1, false)[1]) end
  end
end
api.nvim_win_set_cursor(win, start)
return diffs
"""


def attach(nv, size):
    nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
    nv.call("nvim_ui_attach", *size, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
    nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])


def reference(state, cursor_rows=False):
    with run.Nvim() as nv:
        md = nv.dir / "test.md"
        md.write_text("\n".join(state["lines"]) + "\n")
        attach(nv, (state["globals"]["columns"], state["globals"]["lines"]))
        nv.call("nvim_exec_lua", BUILD, [state, str(md)])
        nv.call("nvim_exec_lua", FINISH, [state])
        ref = nv.call("nvim_exec_lua", STATE, [WINOPTS, BUFOPTS, GLOBALS, True])
        diffs = nv.call("nvim_exec_lua", CURSOR_ROWS, []) if cursor_rows else []
        return ref, diffs


FOLDED = [False]


def compare(state, ref):
    errors = []
    if len(state["wins"]) != len(ref["wins"]):
        return [f"reference has {len(ref['wins'])} windows, not {len(state['wins'])}"], False
    comparable = True
    if state["mode"] != ref["mode"]:
        return [f"reference in mode {ref['mode']!r}, not {state['mode']!r}"], False
    for i, (a, b) in enumerate(zip(state["wins"], ref["wins"])):
        if a["cursor"][0] != b["cursor"][0]:
            return [f"reference cursor {b['cursor']}, not {a['cursor']}"], False
        if (a["width"], a["height"], a["textoff"]) != (b["width"], b["height"], b["textoff"]) or a["opts"] != b["opts"] or a["folds"] != b["folds"]:
            comparable = False
            errors.append(f"window {i}: reference not built alike: {a['width']}x{a['height']} vs {b['width']}x{b['height']}, "
                          f"opts {[(k, a['opts'][k], b['opts'][k]) for k in a['opts'] if a['opts'][k] != b['opts'][k]]}, folds {a['folds']} vs {b['folds']}")
            continue
        if a["marks"] != b["marks"]:
            sa, sb = set(a["marks"]), set(b["marks"])
            rows = sorted({int(m.split(":")[0]) + 1 for m in sa ^ sb})
            seen = [r for r in rows if a["top"] <= r <= a["bot"]]
            where = "VISIBLE" if seen else "offscreen"
            if not seen and a["heights"] == b["heights"] and (a["folds"] or FOLDED[0]):
                continue
            errors.append(f"window {i} (current={a['cur']}, cursor {a['cursor']}, {a['width']}x{a['height']}, lines {a['top']}-{a['bot']}): "
                          f"marks differ from a fresh nvim, {where}, lines {rows}")
            errors += [f"    only under test: {m[:300]}" for m in sorted(sa - sb)[:6]]
            errors += [f"    only fresh:      {m[:300]}" for m in sorted(sb - sa)[:6]]
        if a["heights"] != b["heights"]:
            rows = [(k + 1, x, y) for k, (x, y) in enumerate(zip(a["heights"], b["heights"])) if x != y]
            errors.append(f"window {i}: line heights differ (line, under test, fresh): {rows[:10]}")
        if a["view"] == b["view"] and a["grid"] != b["grid"]:
            rows = [(k, x, y) for k, (x, y) in enumerate(zip(a["grid"], b["grid"])) if x != y]
            errors.append(f"window {i}: grid differs on {len(rows)} rows")
            errors += [f"    row {k}: under test {x!r}\n            fresh      {y!r}" for k, x, y in rows[:6]]
    return errors, comparable


REPLAY = []


def fuzz(seed, steps, classes, cursor_rows):
    rng = random.Random(seed)
    FOLDED[0] = False
    keys, errors, notes = [], [], []
    size = list(SIZE)
    with run.Nvim() as nv:
        md = nv.dir / "test.md"
        doc = DOC if seed % 2 else DOC2
        md.write_text(doc)
        count = doc.count("\n")
        try:
            attach(nv, size)
            nv.call("nvim_command", f"edit {md}")
            if rng.random() < 0.6:
                nv.call("nvim_command", "vsplit | vertical resize 45")
            mode = "n"
            for step in range(steps):
                cls = rng.choice(classes)
                op = rng.choice(CLASSES[cls])
                if REPLAY:
                    if step >= len(REPLAY):
                        break
                    cls, op = "replay", REPLAY[step]
                    if op.startswith("<resize "):
                        size = json.loads(op[8:-1])
                        keys.append(op)
                        nv.call("nvim_ui_try_resize", *size)
                        op = None
                if op == "NOAUSPLIT":
                    n = nv.call("nvim_exec_lua", "return #vim.api.nvim_tabpage_list_wins(0)", [])
                    op = ":noautocmd vsplit<CR>" if n == 1 else ":noautocmd close<CR>"
                if op == "TOGGLESPLIT":
                    n = nv.call("nvim_exec_lua", "return #vim.api.nvim_tabpage_list_wins(0)", [])
                    op = ":vsplit<CR>" if n == 1 else ":close<CR>"
                if op is None:
                    pass
                elif op == "RESIZE":
                    size = [rng.choice([60, 80, 100, 120]), rng.choice([20, 30, 40])]
                    keys.append(f"<resize {size}>")
                    nv.call("nvim_ui_try_resize", *size)
                else:
                    if cls not in ("mode", "replay") and mode != "n":
                        op = "<Esc>" + op
                    FOLDED[0] = FOLDED[0] or cls == "fold"
                    if cls in ("edit", "fold"):
                        op = f"{rng.randint(1, max(count, 1))}G{op}"
                    keys.append(op)
                    nv.call("nvim_input", op)
                state = nv.call("nvim_exec_lua", STATE, [WINOPTS, BUFOPTS, GLOBALS, True])
                count = len(state["lines"])
                mode = state["mode"]
                if state["errmsg"] and "markdown_style" in state["errmsg"]:
                    errors.append(f"step {step}: nvim error: {state['errmsg']}")
                    break
                if state["mode"] not in ("n", "i", "v", "V", "\x16"):
                    nv.call("nvim_input", "<Esc><Esc>")
                    mode = "n"
                    notes.append(f"step {step}: mode {state['mode']}")
                    continue
                if state["ft"] != "markdown" or not all(w["same"] for w in state["wins"]) or len(state["wins"]) > 2 or not state["name"]:
                    notes.append(f"step {step}: not comparable (ft {state['ft']}, wins {len(state['wins'])})")
                    continue
                if not state["active"]:
                    notes.append(f"step {step}: no highlighter, not judged from here")
                    break
                if state["drift"]:
                    notes.append(f"step {step}: tree drift, not judged from here")
                    break
                if state["stray"]:
                    notes.append(f"step {step}: {state['stray']} marks in namespaces scoped to no live window")
                ref, diffs = reference(state, cursor_rows)
                errs, comparable = compare(state, ref)
                if not comparable:
                    notes += [f"step {step}: {e}" for e in errs]
                    continue
                errors += [f"step {step}: {e}" for e in errs]
                errors += [f"step {step}: cursor rows: {d}" for d in diffs]
                if errors:
                    errors += [f"  {i + 1}|{line}" for i, line in enumerate(state["lines"])]
                    break
        except run.Fail as e:
            errors.append(f"driver: {e}")
            errors.append(nv._stderr())
    return errors, keys, notes


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--seeds", type=int, default=10)
    p.add_argument("--steps", type=int, default=25)
    p.add_argument("--first", type=int, default=1)
    p.add_argument("--ops", default="edit,undo,move,window,option,fold,buffer")
    p.add_argument("--cursor-rows", action="store_true")
    p.add_argument("--notes", action="store_true")
    p.add_argument("--replay", help="json list of keys; --first gives the document and the first split")
    p.add_argument("--doc", type=int, help="1 or 2")
    args = p.parse_args()
    if args.replay:
        REPLAY.extend(json.loads(args.replay))
        args.steps = len(REPLAY)
    failed = 0
    for seed in range(args.first, args.first + args.seeds):
        errors, keys, notes = fuzz(seed, args.steps, args.ops.split(","), args.cursor_rows)
        print(("FAIL" if errors else "ok  "), "seed", seed, f"({len(keys)} steps, {len(notes)} notes)", flush=True)
        if errors:
            failed += 1
            print("  keys", json.dumps(keys))
            for e in errors[:70]:
                print(" ", e)
        if args.notes:
            for n in notes:
                print("  note", n)
    print(f"{args.seeds - failed} of {args.seeds} seeds passed")
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    main()
