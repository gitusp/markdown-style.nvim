#!/usr/bin/env python3
"""Edit a markdown buffer shown in two windows of different widths, and after each edit compare the
other window's marks with those of a new float that shows the same buffer at the same size.

    python3 tests/splitfuzz.py [--seeds N] [--edits N] [--first SEED]

Standard library only. docs/design.md (自動のテスト) describes the checks. A seed that fails prints
its keys, so that `--first SEED --seeds 1` plays it again.
"""

import argparse
import random

import run

SIZE = (120, 36)

DOC = """\
# Title that is long enough to wrap in the narrow window xxxxxxxxxx

- [ ] task one
- bullet under <a@b.c>
  - nested bullet

paragraph text here with [a link](https://x.org)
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

# Another heading

| a | b |
|---|---|
| c | d |

text
## Sub
more text
| e | f |
|---|---|
| g | h |
"""

EDITS = [
    "dd", "yyp", "yyP", "o- item<Esc>", "J", "x", "A x<Esc>", "I# <Esc>", "0d2l", ":m +1<CR>", ":m -2<CR>",
    "ddp", "cc- new<Esc>", "p", "dj", "o<Esc>", "A<CR>- [ ] typed<Esc>", "ddkP", "O```<Esc>", "yyjp",
    "0i<BS><Esc>", "A<Del><Esc>", "VjJ", "o| a | b |<Esc>", "I## <Esc>", "o|---|---|<Esc>", "A [l](u)<Esc>",
]
UNDOS = ["u", "uu", "<C-r>"]

# The marks of the window's own namespaces on its visible rows, of the other window and of a float
# opened with its size, options, cursor and view.
COMPARE = """
local api = vim.api
vim.cmd("redraw!")
local cur = api.nvim_get_current_win()
local other
for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
  if w ~= cur and api.nvim_win_get_config(w).relative == "" then other = w end
end
local buf = api.nvim_win_get_buf(other)
local view = api.nvim_win_call(other, vim.fn.winsaveview)
local first, last = view.topline - 1, api.nvim_win_call(other, function() return vim.fn.line("w$") end) - 1
local function marks(win)
  local found = {}
  for name, ns in pairs(api.nvim_get_namespaces()) do
    local kind = name:match("^markdown_style%.(%a+)%d+$")
    if kind and vim.list_contains(api.nvim__ns_get(ns).wins, win) then
      for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, { first, 0 }, { last, -1 }, { details = true })) do
        local d = m[4]
        found[#found + 1] = ("%s %d:%d end %s:%s %s"):format(kind, m[2], m[3], tostring(d.end_row), tostring(d.end_col),
          vim.inspect({ d.virt_lines, d.virt_text, d.conceal, d.conceal_lines, d.hl_group, d.virt_lines_above, d.virt_text_pos, d.virt_text_win_col }, { newline = "", indent = "" }))
      end
    end
  end
  table.sort(found)
  return found
end
local fl = api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0, width = api.nvim_win_get_width(other), height = api.nvim_win_get_height(other) })
for _, o in ipairs({ "conceallevel", "breakindent", "breakindentopt", "wrap", "linebreak", "number", "signcolumn", "foldcolumn" }) do
  vim.wo[fl][o] = vim.wo[other][o]
end
api.nvim_win_set_cursor(fl, api.nvim_win_get_cursor(other))
api.nvim_win_call(fl, function() vim.fn.winrestview(view) end)
vim.cmd("redraw!")
local have, want = marks(other), marks(fl)
local fview = api.nvim_win_call(fl, vim.fn.winsaveview)
api.nvim_win_close(fl, true)
local same_view = fview.topline == view.topline and fview.topfill == view.topfill
return { have = have, want = want, lines = api.nvim_buf_get_lines(buf, 0, -1, false), range = { first, last }, same_view = same_view, errmsg = vim.v.errmsg }
"""


def fuzz(seed, edits):
    rng = random.Random(seed)
    keys, errors = [], []
    with run.Nvim() as nv:
        md = nv.dir / "test.md"
        md.write_text(DOC)
        count = DOC.count("\n")
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            nv.call("nvim_ui_attach", *SIZE, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_command", f"edit {md}")
            nv.call("nvim_command", "vsplit | vertical resize 45")
            for _ in range(edits):
                r = rng.random()
                if r < 0.15:
                    keys.append(rng.choice(UNDOS))
                elif r < 0.3:
                    keys.append("<C-w>w")
                else:
                    keys.append(f"{rng.randint(1, count)}G{rng.choice(EDITS)}")
                nv.call("nvim_input", keys[-1])
                res = nv.call("nvim_exec_lua", COMPARE, [])
                count = len(res["lines"])
                if "Lua" in res["errmsg"] or "markdown_style" in res["errmsg"]:
                    errors.append("nvim error: " + res["errmsg"])
                # A float can open on another view than the window's, as when the window's topline is
                # a row that nvim hides. Its marks are then not comparable.
                if res["same_view"] and res["have"] != res["want"]:
                    errors.append(f"other window rows {res['range']} differ from a new float")
                    errors += [f"  only the window: {m}" for m in sorted(set(res["have"]) - set(res["want"]))]
                    errors += [f"  only the float:  {m}" for m in sorted(set(res["want"]) - set(res["have"]))]
                    errors += [f"  {i}|{line}" for i, line in enumerate(res["lines"])]
                if errors:
                    break
        except run.Fail as e:
            errors.append(str(e))
    return errors, keys


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--seeds", type=int, default=20)
    p.add_argument("--edits", type=int, default=60)
    p.add_argument("--first", type=int, default=1)
    args = p.parse_args()
    failed = 0
    for seed in range(args.first, args.first + args.seeds):
        errors, keys = fuzz(seed, args.edits)
        print(("FAIL" if errors else "ok  "), "seed", seed, flush=True)
        if errors:
            failed += 1
            print("  keys", keys)
            for e in errors[:80]:
                print(" ", e)
    print(f"{args.seeds - failed} of {args.seeds} seeds passed")
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    main()
