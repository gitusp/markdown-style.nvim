#!/usr/bin/env python3
"""Compare first flushes after a split and after a table image loads.

    python3 tests/updates.py [--base CHECKOUT] [--runs 5]

Use the same fake GUI and fixtures as bench.py. Each trial opens a fresh editor.
The image timer starts when the GUI replies, excluding file I/O and decoding.
"""

import argparse
import tempfile
from pathlib import Path

import bench
import run


def split(b):
    ms = b.timed("nvim_command", "vsplit")
    if not b.screen.runs() or b.settle("nvim_eval", "winnr('$')") != 2:
        raise run.Fail("the split did not show the document in two windows")
    return ms


def image_ready(b):
    loads = [m[2] for m in b.nv.msgs if m[:2] == [2, "neovim_gui_image_load"]]
    if len(loads) != 1 or b.screen.placements() or not any("┌" in row for row in b.rows()):
        raise run.Fail("expected one pending image and a drawn table")
    ident, path = loads[0][:2]
    b.held[ident] = path
    width, height = run.natural_size(path)
    data = {"id": ident, "width": width, "height": height}
    ms = b.timed("nvim_exec_autocmds", "User", {"pattern": "NeovimGuiImage", "data": data})
    # The rows of the images are wrapped rows of each table line's inline chunks.
    count = b.settle("nvim_exec_lua", """
        local n = 0
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {details=true, type="virt_text"})) do
          for _, chunk in ipairs(m[4].virt_text or {}) do
            local hl = chunk[2]
            if hl == "NeovimGuiImage" or type(hl) == "table" and vim.list_contains(hl, "NeovimGuiImage") then n = n + 1 end
          end
        end
        return n
    """, [])
    # 100 instances of a 140 x 56 point image, each four rows of 14 points.
    if count != 400 or not b.screen.placements():
        raise run.Fail(f"expected 400 image rows and a visible image, found {count} rows")
    return ms


def compare(action, text, path, roots, runs, preview):
    path.write_text(text)
    samples = {side: [] for side in roots}
    expected = None

    def drive(b, want):
        nonlocal expected
        ms = action(b)
        if expected is None:
            expected = b.first
        if b.first != expected or b.first != b.frame():
            raise run.Fail(f"{action.__name__}: first flush differs from the reference or settled grid")
        return ms

    for i in range(runs):
        for side in reversed(roots) if i % 2 else roots:
            ms, bad = bench.one_run(drive, path, side, roots[side], set(), bench.SIZE, preview)
            if bad:
                raise run.Fail(f"{side}: {bad} flushes failed an audit")
            samples[side].append(ms)
    for side, values in samples.items():
        print(f"{action.__name__} {side}: {bench.summary(values)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path)
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    roots = {"base": args.base.resolve()} if args.base else {}
    roots["plugin"] = run.ROOT
    preview = run.checkout_image_preview()
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "bench.md"
        (path.parent / "a.png").write_bytes(run.png(140, 56))
        compare(split, bench.markdown(5000, True), path, roots, args.runs, preview)
        compare(image_ready, bench.table(300, "![a](a.png)"), path, roots, args.runs, preview)


if __name__ == "__main__":
    main()
