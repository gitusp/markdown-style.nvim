#!/usr/bin/env python3
"""Check invariant 4 at the moment nvim measures a row: a line has as many rows when nvim measures it
right after the cursor moves onto it as once the view settles.

    python3 tests/measure.py [--root DIR] [DOC...]

nvim measures the cursor's new line before CursorMoved and before the redraw (update_topline, H,
<C-e>). For each line l, the view settles with the cursor on the last line; then one Lua call moves
the cursor to l and measures l with nvim_win_text_height, as nvim does. After a redraw, l is
measured again. The two must be equal. A line that has another height once settled with the cursor
on it than with the cursor away (inline conceal) is counted apart and does not fail the run.

DOC names a document of tests/bakeoff.py, or readme or design for the checkout's own (default:
heads, blocks, readme, design), each at 40 and 80 columns. Standard library only.
"""

import argparse
import sys
from pathlib import Path

import bakeoff

HEIGHT = "local l = ... return vim.api.nvim_win_text_height(0, { start_row = l - 1, end_row = l - 1 }).all"
MOVE = "local l = ... vim.api.nvim_win_set_cursor(0, { l, 0 }) " + HEIGHT.replace("local l = ... ", "")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(bakeoff.REPO))
    ap.add_argument("docs", nargs="*", default=["heads", "blocks", "readme", "design"])
    args = ap.parse_args()
    docs = dict(bakeoff.DOCS)
    docs.update(bakeoff.held_out())
    root = Path(args.root).resolve()
    failed = 0
    for name in args.docs:
        for width in (40, 80):
            s = bakeoff.Session(root, width, 30)
            n = s.start(docs[name], ["normal! G"])["lines"]
            away = [s.nv.call("nvim_exec_lua", HEIGHT, [l]) for l in range(1, n + 1)]
            text = s.nv.call("nvim_buf_get_lines", 0, 0, -1, False)
            bad, apart = [], 0
            for l in range(1, n):
                s.nv.call("nvim_command", f"normal! {n}G")
                s.nv.call("nvim_command", "redraw")
                moved = s.nv.call("nvim_exec_lua", MOVE, [l])
                s.nv.call("nvim_command", "redraw")
                settled = s.nv.call("nvim_exec_lua", HEIGHT, [l])
                apart += settled != away[l - 1]
                if moved != settled:
                    bad.append(f"line {l}: {moved} rows as the cursor moves there, {settled} settled: {text[l - 1][:40]!r}")
            s.close()
            failed += len(bad)
            print(f"{'FAIL' if bad else 'ok  '} {name} at {width} columns: {len(bad)} of {n - 1} lines; "
                  f"{apart} with another height under the cursor once settled")
            for b in bad[:10]:
                print(f"  {b}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
