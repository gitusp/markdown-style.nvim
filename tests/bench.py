#!/usr/bin/env python3
"""Time each keystroke to the flush that draws it, with and without the plugin (R5.1).

    python3 tests/bench.py [--runs N] [--lines N]

docs/design.md (速さの測定) describes the file, the keys, the sides, and the budget.
Each run starts a fresh nvim per side and rotates which side goes first. The
plugin's side also audits every flush, as tests/run.py does.
"""

import argparse
import statistics
import tempfile
import time
from pathlib import Path

import run

SIZE = (120, 40)
# The plugin; nvim with no plugin and the 'conceallevel' the plugin sets; nvim as it starts.
SIDES = ("plugin", "conceal", "none")
# R5.1: the plugin adds less than one 60 Hz frame to the median of conceal.
BUDGET = 1000 / 60
CHARS = "abcdefghijklmnopqrst"
# The third backtick puts every heading below in a code block. Its backspace brings them back.
FENCES = 3
CASES = ("typing", "fence", "unfence")


def markdown(lines):
    """lines rows: a heading every 10 rows, H1 to H6 in turn. One heading in 5 has **, `, and a
    link, and wraps at 120 columns."""
    out = []
    for n in range(lines // 10):
        level = n % 6 + 1
        text = f"Heading {n}"
        if n % 5 == 4:
            text += " with **bold words**, `code`, and [a link](https://example.com/a/long/path) " + "long " * 12
        out += [f"{'#' * level} {text}", ""]
        out += [f"Body line {k} of section {n}, plain text that fills part of the row." for k in range(7)]
        out.append("")
    return "\n".join(out[:lines]) + "\n"


class Bench:
    def __init__(self, nv, plugin):
        self.nv, self.plugin = nv, plugin
        self.screen = run.Screen()
        self.consumed = 0
        self.bad = 0

    def replay(self):
        flushed = False
        for msg in self.nv.msgs[self.consumed:]:
            if msg[0] != 2 or msg[1] != "redraw":
                continue
            for name, *calls in msg[2]:
                for args in calls:
                    self.screen.apply(name, args)
                    if name == "flush":
                        flushed = True
                        if self.plugin and self.screen.audit():
                            self.bad += 1
        self.consumed = len(self.nv.msgs)
        return flushed

    def settle(self, method, *params):
        self.nv.call(method, *params)
        self.replay()

    def key(self, keys):
        """Milliseconds from sending keys to the first redraw that has a flush."""
        nv = self.nv
        self.replay()
        start = time.perf_counter()
        nv.request("nvim_input", keys)
        while not self.replay():
            if not nv._read(run.TIMEOUT):
                raise run.Fail(f"no flush within {run.TIMEOUT}s of {keys!r}")
        elapsed = (time.perf_counter() - start) * 1000
        nv.wait_quiet(nv.request("nvim_get_mode"))
        self.replay()
        return elapsed


def one_run(path, side):
    """{case: [ms]} and the stale flushes. On the plugin's side, fails unless each key changed the
    layout as it should."""
    plugin = side == "plugin"
    with run.Nvim() as nv:
        b = Bench(nv, plugin)
        nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
        b.settle("nvim_ui_attach", *SIZE, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
        if plugin:
            b.settle("nvim_exec_lua", "require('markdown_style').setup()", [])
        b.settle("nvim_command", f"edit {path}")
        if side == "conceal":
            b.settle("nvim_command", "setlocal conceallevel=2")
        b.settle("nvim_input", "ggA")
        times = {case: [] for case in CASES}
        times["typing"] = [b.key(c) for c in CHARS]
        typed = [r.text() for r in b.screen.runs() if r.row <= 1]
        if plugin and not any(t.endswith(CHARS) for t in typed):
            raise run.Fail(f"the typed heading is not laid out: {typed}")
        b.settle("nvim_input", "<Esc>ggO``")
        for _ in range(FENCES):
            for case, key, runs in (("fence", "`", False), ("unfence", "<BS>", True)):
                times[case].append(b.key(key))
                if plugin and bool(b.screen.runs()) != runs:
                    raise run.Fail(f"{case}: {len(b.screen.runs())} runs on the screen")
        error = nv.call("nvim_exec_lua", "return vim.v.errmsg", [])
        if error:
            raise run.Fail(f"nvim error: {error}")
        return times, b.bad


def summary(samples):
    return f"median {statistics.median(samples):6.1f} ms, {min(samples):6.1f} to {max(samples):6.1f} (n={len(samples)})"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--lines", type=int, default=5000)
    args = parser.parse_args()
    times = {side: {case: [] for case in CASES} for side in SIDES}
    bad = 0
    with tempfile.TemporaryDirectory(prefix="markdown-style-bench-") as tmp:
        path = Path(tmp) / "bench.md"
        path.write_text(markdown(args.lines))
        for i in range(args.runs):
            for side in SIDES[i % 3:] + SIDES[:i % 3]:
                cases, stale = one_run(path, side)
                for case, ms in cases.items():
                    times[side][case] += ms
                bad += stale
    print(f"{args.lines} rows, {args.runs} runs per side, {SIZE[0]}x{SIZE[1]}")
    for case in CASES:
        for side in SIDES:
            print(f"{case:7} {side:7} {summary(times[side][case])}")
        added = statistics.median(times["plugin"][case]) - statistics.median(times["conceal"][case])
        verdict = "within" if added < BUDGET else "over"
        print(f"{case:7} the plugin adds {added:.1f} ms to the median of conceal, {verdict} the {BUDGET:.1f} ms budget")
    print(f"flushes with the plugin that failed an audit: {bad}")


if __name__ == "__main__":
    main()
