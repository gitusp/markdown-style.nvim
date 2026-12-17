#!/usr/bin/env python3
"""Reproduce #153 and #107 with Neovim extmarks alone. See docs/layout-decision.md.

    python3 tests/layout_boundary.py

The output records what this version of Neovim draws.
"""

from itertools import product

import run


SCROLL = r"""
local above, below, hidden, full = ...
local api = vim.api
local ns = api.nvim_create_namespace("scroll")
vim.cmd("enew!")
local lines = { "intro 1", "intro 2", "## Heading", "```lua", "local x = 1", "local y = 2", "```" }
for i = 1, 24 do
    lines[#lines + 1] = "after " .. i
end
api.nvim_buf_set_lines(0, 0, -1, false, lines)
vim.wo.conceallevel = 2
if hidden then
    for _, row in ipairs({ 3, 6 }) do
        api.nvim_buf_set_extmark(0, ns, row, 0, { conceal_lines = "" })
    end
end
if above then
    api.nvim_buf_set_extmark(0, ns, 2, 0, { virt_lines = { { { "PAD" } } }, virt_lines_above = true })
end
if below then
    api.nvim_buf_set_extmark(0, ns, 2, 1, { virt_lines = { { { "RULE" } } } })
end
vim.cmd("normal! 20Gzb")
vim.cmd.redraw()
for i = 1, 28 do
    vim.cmd(([[execute "normal! \<C-%s>"]]):format(i <= 4 and "e" or "y"))
    vim.cmd(full and "redraw!" or "redraw")
end
return vim.fn.winsaveview().topline
"""

BLOCK = """
local above, rule, kept = ...
local api = vim.api
local ns = api.nvim_create_namespace("block")
vim.cmd("enew!")
local lines = { "top", "Heading", "first", "second", "third", "fourth", "body" }
api.nvim_buf_set_lines(0, 0, -1, false, lines)
vim.wo.conceallevel = 2
vim.wo.concealcursor = "nvic"
api.nvim_buf_set_extmark(0, ns, 1, 0, { virt_lines = { { { "PAD" } } }, virt_lines_above = above })
if rule then
    api.nvim_buf_set_extmark(0, ns, 1, 1, { virt_lines = { { { "RULE" } } } })
end
api.nvim_buf_set_extmark(0, ns, 2 + kept, 0, { end_row = 5, conceal_lines = "" })
"""


def main():
    run.QUIET = 0.03
    errors = []
    gui = run.Gui(False, errors)
    with run.Nvim(on_message=gui.message) as nv:
        nv.call("nvim_ui_attach", 40, 12, {"ext_linegrid": True, "rgb": True})
        print("#153  above  below  hidden  redraw!  final topline")
        for switches in product([False, True], repeat=4):
            top = nv.call("nvim_exec_lua", SCROLL, list(switches))
            print("     %6s %6s %7s %8s %14d" % (*switches, top))

        print("\n#107  pad    rule  kept  cursor row text at 3G, 4G, 5G, 6G")
        for above, rule, kept in product([True, False], [False, True], range(3)):
            nv.call("nvim_exec_lua", BLOCK, [above, rule, kept])
            rows = []
            for line in range(3, 7):
                nv.call("nvim_input", f"{line}G")
                rows.append(gui.screen.row_text(gui.screen.cursor[0]))
            pad = "above" if above else "below"
            print(f"      {pad} {str(rule):>5} {kept:5}  {', '.join(rows)}")

    if errors:
        raise run.Fail("\n".join(errors))


if __name__ == "__main__":
    main()
