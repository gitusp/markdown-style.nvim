#!/usr/bin/env python3
"""Type random edits into a markdown buffer and check the plugin after each one.

    python3 tests/fuzz.py [--seeds N] [--edits N] [--first SEED]

Standard library only. docs/design.md (自動のテスト) describes the checks. A seed that fails prints
its keys, so that `--first SEED --seeds 1` plays it again. A seed whose nvim tree differs from a
parse of its text is not judged from that edit on: nvim drew from that tree, not the plugin.
"""

import argparse
import random
import sys

import run

SIZE = (60, 30)
# nvim answers a request after it took the keys before it and drew, so a step needs no long wait.
QUIET = 0.03

DOC = """\
# Title

- [ ] task one
- bullet under <a@b.c>
  - nested bullet
  - [x] nested task
- [ ] task two
  continuation

paragraph text here with [a link](https://x.org)
and <https://y.org> on the [next][] row

## Section with **bold** and `code`

* star item
* [ ] star task
1. numbered
2. [ ] numbered task

> - quoted bullet
> - [ ] quoted task

| name | value |
|---|---:|
| one | **1** |

- last bullet
- [x] last task
"""
# The document of an odd seed: a rule right above the table, and no blank row for its top border. A rule
# adds no markdown_inline tree, which nvim could drop (INLINE).
RULED = DOC.replace("\n| name", "\n---\n| name")

# Each edit goes to a random line first. J, <BS>, <Del> and gq join lines: nvim reports those
# changes in two steps (design.md D1).
EDITS = [
    "dd", "yyp", "yyP", "o- item<Esc>", "o- [ ] task<Esc>", "O- [ ] t<Esc>", "J", ">>", "<lt><lt>", "x",
    "A x<Esc>", "I- <Esc>", "I# <Esc>", "0d2l", ":m +1<CR>", ":m -2<CR>", "ddp", "cc- new<Esc>", "p", "dj",
    "o<Esc>", "0i  <Esc>", "A<CR>- [ ] typed<Esc>", "ddkP", "O```<Esc>", "yyjp", "0i<BS><Esc>", "A<Del><Esc>",
    "gqq", "VjJ", "A<CR><Esc>", "o| a | b |<Esc>",
]
UNDOS = ["u", "u", "uu", "<C-r>"]

# The markdown_inline trees over the window's rows that a parse of the text from nothing has and
# nvim's parser lacks, each as its range and nodes. nvim 0.13.0 can drop such a tree in an edit and
# keep the child marked valid, so that its highlights conceal nothing there (design.md 自動のテスト).
# nvim parses the injections of the window's rows when it draws them: other rows may lack trees.
INLINE = """
local api = vim.api
local first, last = vim.fn.line("w0") - 1, vim.fn.line("w$") - 1
local function trees(parser)
  local found = {}
  local child = parser:children().markdown_inline
  for _, tree in pairs(child and child:trees() or {}) do
    local root = tree:root()
    local row, col, end_row, end_col = root:range()
    if row <= last and (end_row > first or end_row == first and end_col > 0) then
      found[("%d:%d-%d:%d %s"):format(row, col, end_row, end_col, root:sexpr())] = true
    end
  end
  return found
end
local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\\n") .. "\\n"
local fresh = vim.treesitter.get_string_parser(text, "markdown")
fresh:parse(true)
local have = trees(vim.treesitter.get_parser(0, "markdown"))
local missing = {}
for tree in pairs(trees(fresh)) do
  if not have[tree] then
    missing[#missing + 1] = tree
  end
end
table.sort(missing)
return missing
"""

# The same drift on rows that come into the window in a step: nvim draws a markdown_inline region
# it counts parsed (the child's _is_entirely_valid or _valid_regions) from no tree, and parses it
# again only on an edit there. After a step, the window shows a parsed tree, and only a flush in the
# step drew the region with its `[ ]` and `**` unconcealed (seed 5014 of 5000-5029). A decoration
# provider notes each such region that a window draws. Its on_win reads the state nvim draws from:
# nvim's highlighter parses no region of a child it counts parsed.
DRAWN = """
local ns = vim.api.nvim_create_namespace("fuzz.drawn")
_G.fuzz_drawn = {}
vim.api.nvim_set_decoration_provider(ns, {
  on_win = function(_, _, buf, top, bottom)
    local hl = vim.treesitter.highlighter.active[buf]
    local child = hl and hl.tree:children().markdown_inline
    for i, region in pairs(child and child:included_regions() or {}) do
      local r = region[1]
      if r and not child._trees[i] and (child._is_entirely_valid or child._valid_regions[i])
          and r[1] <= bottom and r[4] >= top then
        _G.fuzz_drawn[("nvim drew the markdown_inline region at %d:%d-%d:%d, which it counts parsed, from no tree")
          :format(r[1], r[2], r[4], r[5])] = true
      end
    end
  end,
})
"""
DRAWN_READ = "local d = vim.tbl_keys(_G.fuzz_drawn); _G.fuzz_drawn = {}; table.sort(d); return d"

# The marks of the current window's namespace, and those of a float of its size, options, cursor
# and view, entered, on a new buffer with the same text: the same rows reveal in both. The plugin
# lays out the new buffer from nothing when its filetype is set. The float closes before nvim draws
# it: the flushes the audits see are the window's.
MARKS = """
local api = vim.api
local function marks(win)
  local found = {}
  for name, ns in pairs(api.nvim_get_namespaces()) do
    if name:match("^markdown_style%.win%d+$") and vim.list_contains(api.nvim__ns_get(ns).wins, win) then
      for _, m in ipairs(api.nvim_buf_get_extmarks(api.nvim_win_get_buf(win), ns, 0, -1, { details = true })) do
        local d = m[4]
        found[#found + 1] = ("%d:%d to %s:%s %s"):format(m[2], m[3], tostring(d.end_row), tostring(d.end_col),
          vim.inspect({ d.virt_text, d.virt_text_pos, d.virt_text_win_col, d.conceal, d.hl_group, d.virt_text_repeat_linebreak }, { newline = "", indent = "" }))
      end
    end
  end
  table.sort(found)
  return found
end
local cur = api.nvim_get_current_win()
local have = marks(cur)
local lines = api.nvim_buf_get_lines(0, 0, -1, false)
local view = vim.fn.winsaveview()
local new = api.nvim_create_buf(false, true)
api.nvim_buf_set_lines(new, 0, -1, false, lines)
local win = api.nvim_open_win(new, true, { relative = "editor", row = 0, col = 0, width = api.nvim_win_get_width(cur), height = api.nvim_win_get_height(cur) })
vim.fn.winrestview(view)
vim.bo[new].filetype = "markdown"
for _, o in ipairs({ "conceallevel", "concealcursor", "breakindent", "breakindentopt", "wrap", "linebreak", "showbreak",
  "number", "relativenumber", "signcolumn", "foldcolumn", "list", "listchars" }) do
  vim.wo[win][o] = vim.wo[cur][o]
end
local want = marks(win)
api.nvim_win_close(win, true)
api.nvim_buf_delete(new, { force = true })
return { have = have, want = want, lines = lines }
"""


def fuzz(seed, edits):
    """The errors of one seed, the keys that led to the first one, and how nvim's trees differed
    from a parse of the text after the last key. A seed stops at its first error or difference."""
    rng = random.Random(seed)
    keys = []
    errors = []
    trees = []
    screen = run.Screen()
    with run.Nvim() as nv:
        consumed = 0

        def replay():
            nonlocal consumed
            for msg in nv.msgs[consumed:]:
                if msg[0] == 2 and msg[1] == "redraw":
                    for name, *calls in msg[2]:
                        for args in calls:
                            screen.apply(name, args)
                            if name == "flush":
                                errors.extend(f"audit {e}" for e in screen.audit())
            consumed = len(nv.msgs)

        md = nv.dir / "test.md"
        doc = RULED if seed % 2 else DOC
        md.write_text(doc)
        count = doc.count("\n")
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            nv.call("nvim_ui_attach", *SIZE, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_exec_lua", DRAWN, [])
            nv.call("nvim_command", f"edit {md}")
            for _ in range(edits):
                if rng.random() < 0.15:
                    keys.append(rng.choice(UNDOS))
                else:
                    keys.append(f"{rng.randint(1, count)}G{rng.choice(EDITS)}")
                nv.call("nvim_input", keys[-1])
                replay()
                # Before AFTER_STEP parses the buffer: the trees are those nvim drew from.
                inline = nv.call("nvim_exec_lua", INLINE, [])
                state = nv.call("nvim_exec_lua", run.AFTER_STEP, [])
                marks = nv.call("nvim_exec_lua", MARKS, [])
                count = len(marks["lines"])
                # nvim's own errors, as for :m on the last line, are not the plugin's.
                if "Lua" in state["errmsg"] or "markdown_style" in state["errmsg"]:
                    errors.append(f"nvim error: {state['errmsg']}")
                trees.extend(f"tree: {e}" for e in state["trees"])
                trees.extend(f"tree: nvim's parser lacks the markdown_inline tree {t}" for t in inline)
                trees.extend(f"tree: {t}" for t in nv.call("nvim_exec_lua", DRAWN_READ, []))
                top, bottom = state["window"]
                if not top <= screen.cursor[0] < bottom:
                    errors.append(f"the cursor is on grid row {screen.cursor[0]}, outside the window's rows {top} to {bottom - 1}")
                if marks["have"] != marks["want"]:
                    errors.append("the marks differ from those of a new buffer with the same text")
                    errors.extend(f"  only on the buffer: {m}" for m in sorted(set(marks["have"]) - set(marks["want"])))
                    errors.extend(f"  only on the new buffer: {m}" for m in sorted(set(marks["want"]) - set(marks["have"])))
                    errors.extend(f"  {i}|{line}" for i, line in enumerate(marks["lines"]))
                if errors or trees:
                    break
        except run.Timeout as e:
            replay()
            errors.append(f"{e}. The grid ends with:")
            errors.extend(screen.tail())
        except run.Fail as e:
            errors.append(str(e))
    return errors, keys, trees


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seeds", type=int, default=20)
    parser.add_argument("--edits", type=int, default=50)
    parser.add_argument("--first", type=int, default=0)
    args = parser.parse_args()
    run.QUIET = QUIET
    failed = differed = 0
    for seed in range(args.first, args.first + args.seeds):
        errors, keys, trees = fuzz(seed, args.edits)
        if trees:
            differed += 1
            print(f"skip seed {seed} after {len(keys)} edits, nvim tree differs; not judged from here: {' '.join(keys)}")
            for e in (trees + errors)[:40]:
                print(f"  {e}")
        elif errors:
            failed += 1
            print(f"FAIL seed {seed} after {len(keys)} edits: {' '.join(keys)}")
            for e in errors[:40]:
                print(f"  {e}")
        else:
            print(f"ok   seed {seed} ({len(keys)} edits)")
    print(f"{args.seeds - failed - differed} of {args.seeds} seeds passed, {failed} failed, "
          f"{differed} not judged: nvim's tree differed from a parse of the text")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
