#!/usr/bin/env python3
"""Scroll past a wrapped H1 on line 1 with <C-e> and back with <C-y>, in 'smoothscroll' windows.

    python3 tests/scrollsweep.py [--window HEIGHT,SCROLLOFF]

Standard library only. docs/design.md (自動のテスト) describes the windows and the checks. A window
that fails prints its views. --window plays one window and prints its views.
"""

import argparse
import concurrent.futures
import sys

import run

QUIET = 0.03
COLS = 40
HEIGHTS = [8, 9, 10, 11, 12, 14, 16, 20]
SCROLLOFFS = [0, 2, 3, 4, 5, 8]
KEYS = 16
TEXT = "# " + "x" * 50 + "\n" + "".join(f"line {i}\n" for i in range(1, 13))
VIEW = "local v = vim.fn.winsaveview() return { v.topline, v.topfill, v.skipcol }"


def scroll(height, scrolloff):
    """The views before the keys and after each, and the errors."""
    errors = []
    views = []
    gui = run.Gui(False, errors)
    with run.Nvim(on_message=gui.message) as nv:
        gui.nv, gui.dir = nv, nv.dir.resolve()
        md = nv.dir / "test.md"
        md.write_text(TEXT)
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            nv.call("nvim_ui_attach", COLS, height, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_command", f"edit {md}")
            nv.call("nvim_command", f"set smoothscroll scrolloff={scrolloff}")
            views.append(nv.call("nvim_exec_lua", VIEW, []))
            for key in ["<C-e>"] * KEYS + ["<C-y>"] * KEYS:
                gui.step += 1
                nv.call("nvim_input", key)
                views.append(nv.call("nvim_exec_lua", VIEW, []))
        except run.Fail as e:
            errors.append(str(e))
    return views, errors


def check(views, errors):
    """What fails, and the keys that move the view back. Key i is the step of its audits."""
    failed = errors[:20]
    if len(views) <= 2 * KEYS:
        return failed, []
    if views[KEYS][0] == 1:
        failed.append(f"the topline stays on the heading after {KEYS} <C-e>")
    if views[-1] != views[0]:
        failed.append(f"{KEYS} <C-y> end at {views[-1]}, not at {views[0]}")
    # Grows as the view moves down.
    at = [(top, -fill, skip) for top, fill, skip in views]
    back = []
    for i in range(1, len(at)):
        if at[i] < at[i - 1] if i <= KEYS else at[i] > at[i - 1]:
            key = "<C-e>" if i <= KEYS else "<C-y>"
            back.append(f"key {i}, {key}, moves the view back from {views[i - 1]} to {views[i]}")
    return failed, back


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--window", help="HEIGHT,SCROLLOFF")
    args = parser.parse_args()
    run.QUIET = QUIET
    if args.window:
        windows = [tuple(int(n) for n in args.window.split(","))]
    else:
        windows = [(h, so) for h in HEIGHTS for so in SCROLLOFFS]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        results = list(pool.map(lambda w: scroll(*w), windows))
    passed = moved = 0
    for (height, scrolloff), (views, errors) in zip(windows, results):
        failed, back = check(views, errors)
        name = f"{COLS}x{height} scrolloff={scrolloff}"
        print(f"{'FAIL' if failed or back else 'ok  '} {name}")
        for line in failed + back:
            print(f"  {line}")
        if failed or back or args.window:
            print(f"  views {views}")
        passed += not (failed or back)
        moved += bool(back)
    print(f"{passed} of {len(windows)} windows passed, {moved} moved back")
    sys.exit(0 if passed == len(windows) else 1)


if __name__ == "__main__":
    main()
