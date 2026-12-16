#!/usr/bin/env python3
"""Type random edits into a markdown buffer and check the plugin after each one.

    python3 tests/fuzz.py [--seeds N] [--edits N] [--first SEED]

Standard library only. docs/design.md (自動のテスト) describes the checks. A seed that fails prints
its keys, so that `--first SEED --seeds 1` plays it again.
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

# Each edit goes to a random line first. J, <BS>, <Del> and gq join lines: nvim reports those
# changes in two steps (design.md D1).
EDITS = [
    "dd", "yyp", "yyP", "o- item<Esc>", "o- [ ] task<Esc>", "O- [ ] t<Esc>", "J", ">>", "<lt><lt>", "x",
    "A x<Esc>", "I- <Esc>", "I# <Esc>", "0d2l", ":m +1<CR>", ":m -2<CR>", "ddp", "cc- new<Esc>", "p", "dj",
    "o<Esc>", "0i  <Esc>", "A<CR>- [ ] typed<Esc>", "ddkP", "O```<Esc>", "yyjp", "0i<BS><Esc>", "A<Del><Esc>",
    "gqq", "VjJ", "A<CR><Esc>", "o| a | b |<Esc>",
]
UNDOS = ["u", "u", "uu", "<C-r>"]

# The plugin's marks that hold in every window, on the current buffer and on a new buffer with the
# same text, and the link icons of the current window and of a window that shows the new buffer, but
# on the cursor's row, which the current window reveals. The plugin lays out the new buffer from
# nothing when its filetype is set.
MARKS = """
local api = vim.api
local ns = api.nvim_get_namespaces().markdown_style
local function marks(buf)
  local found = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    local d = m[4]
    found[#found + 1] = ("%d:%d to %d:%d, hl %s, conceal %s"):format(m[2], m[3], d.end_row, d.end_col, d.hl_group, d.conceal)
  end
  table.sort(found)
  return found
end
local row = api.nvim_win_get_cursor(0)[1] - 1
local function icons(buf, win)
  local found = {}
  local id
  for name, ns in pairs(api.nvim_get_namespaces()) do
    if name:match("^markdown_style%.links") and vim.list_contains(api.nvim__ns_get(ns).wins, win) then
      id = ns
      break
    end
  end
  assert(id, "no link namespace for window " .. win)
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, id, 0, -1, { details = true })) do
    if m[2] ~= row then
      found[#found + 1] = ("%d:%d icon %s"):format(m[2], m[3], m[4].virt_text[1][1])
    end
  end
  table.sort(found)
  return found
end
local lines = api.nvim_buf_get_lines(0, 0, -1, false)
local new = api.nvim_create_buf(false, true)
api.nvim_buf_set_lines(new, 0, -1, false, lines)
local win = api.nvim_open_win(new, false, { relative = "editor", row = 0, col = 0, width = 40, height = 10 })
vim.bo[new].filetype = "markdown"
local want, want_icons = marks(new), icons(new, win)
api.nvim_win_close(win, true)
api.nvim_buf_delete(new, { force = true })
return { have = marks(0), want = want, have_icons = icons(0, api.nvim_get_current_win()), want_icons = want_icons, lines = lines }
"""


def fuzz(seed, edits):
    """The errors of one seed, with the keys that led to the first one."""
    rng = random.Random(seed)
    keys = []
    errors = []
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
        md.write_text(DOC)
        count = DOC.count("\n")
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            nv.call("nvim_ui_attach", *SIZE, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_command", f"edit {md}")
            for _ in range(edits):
                if rng.random() < 0.15:
                    keys.append(rng.choice(UNDOS))
                else:
                    keys.append(f"{rng.randint(1, count)}G{rng.choice(EDITS)}")
                nv.call("nvim_input", keys[-1])
                replay()
                state = nv.call("nvim_exec_lua", run.AFTER_STEP, [])
                marks = nv.call("nvim_exec_lua", MARKS, [])
                count = len(marks["lines"])
                # nvim's own errors, as for :m on the last line, are not the plugin's.
                if "Lua" in state["errmsg"] or "markdown_style" in state["errmsg"]:
                    errors.append(f"nvim error: {state['errmsg']}")
                errors.extend(f"tree: {e}" for e in state["trees"])
                top, bottom = state["window"]
                if not top <= screen.cursor[0] < bottom:
                    errors.append(f"the cursor is on grid row {screen.cursor[0]}, outside the window's rows {top} to {bottom - 1}")
                if marks["have"] != marks["want"]:
                    errors.append("the marks differ from those of a new buffer with the same text")
                    errors.extend(f"  only on the buffer: {m}" for m in sorted(set(marks["have"]) - set(marks["want"])))
                    errors.extend(f"  only on the new buffer: {m}" for m in sorted(set(marks["want"]) - set(marks["have"])))
                    errors.extend(f"  {i}|{line}" for i, line in enumerate(marks["lines"]))
                if marks["have_icons"] != marks["want_icons"]:
                    errors.append("the link icons differ from those of a window on a new buffer with the same text")
                    errors.extend(f"  only on the buffer: {m}" for m in sorted(set(marks["have_icons"]) - set(marks["want_icons"])))
                    errors.extend(f"  only on the new buffer: {m}" for m in sorted(set(marks["want_icons"]) - set(marks["have_icons"])))
                    errors.extend(f"  {i}|{line}" for i, line in enumerate(marks["lines"]))
                if errors:
                    break
        except run.Timeout as e:
            replay()
            errors.append(f"{e}. The grid ends with:")
            errors.extend(screen.tail())
        except run.Fail as e:
            errors.append(str(e))
    return errors, keys


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seeds", type=int, default=20)
    parser.add_argument("--edits", type=int, default=50)
    parser.add_argument("--first", type=int, default=0)
    args = parser.parse_args()
    run.QUIET = QUIET
    failed = 0
    for seed in range(args.first, args.first + args.seeds):
        errors, keys = fuzz(seed, args.edits)
        if errors:
            failed += 1
            print(f"FAIL seed {seed} after {len(keys)} edits: {' '.join(keys)}")
            for e in errors[:40]:
                print(f"  {e}")
        else:
            print(f"ok   seed {seed} ({len(keys)} edits)")
    print(f"{args.seeds - failed} of {args.seeds} seeds passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
