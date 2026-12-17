#!/usr/bin/env python3
"""Design-agnostic bakeoff for markdown-style.nvim prototypes. Judges only what a user sees.

    python3 tests/bakeoff.py [--root DIR] [--docs] [--below] [--only PROBE[,PROBE]] [--jobs N] [--json OUT]

--root is a directory with lua/markdown_style/init.lua whose setup() starts the plugin: this checkout
by default. --docs sweeps and walks the checkout's README.md and part of docs/design.md instead of the
suite's own documents, at 80 x 30. --below audits a reserved row right BELOW its text row.

Probes:
  features  the plugin draws what it claims: enlarged H1-H3 with reserved rows, H1/H2 rules,
            tables and mermaid diagrams instead of source, 1x heading under the cursor with the
            rows below kept still, source of a block the cursor enters.
  sweep     <C-e> to the end of the document, then <C-y> back to the start, per window config.
  walk      j/k and gj/gk through the document, per window config.
  edits     random edits; after each, every window's text rows equal a fresh nvim that opens the
            same text with the same size, cursor and view (an oracle for stale or doubled draws).
  perf      ms per edit and per <C-e> on big documents.

Every flush of every probe gets the GUI audits of tests/run.py (design.md 自動のテスト), except that
an enlarged run with no reserved row on the edge row of its window is counted as a clip, not as an
audit 1 failure.
"""

import argparse
import concurrent.futures
import json
import random
import re
import statistics
import sys
import time
from pathlib import Path

import run

REPO = Path(__file__).resolve().parents[1]

run.QUIET = 0.05

# ---------------------------------------------------------------- documents

FILLER = "".join(f"tail line {i}\n" for i in range(1, 25))

DOCS = {
    # Headings next to everything that has bitten the current design.
    "heads": (
        "# A first heading that is long enough to wrap in forty columns\n"
        "\n"
        "intro paragraph\n"
        "## Heading two right above a fence\n"
        "```lua\n"
        "local x = 1\n"
        "```\n"
        "after fence\n"
        "\n"
        "- item one\n"
        "- item two\n"
        "  - nested item\n"
        "\n"
        "### Heading three right above mermaid\n"
        "```mermaid\n"
        "graph TD\n"
        "A-->B\n"
        "B-->C\n"
        "```\n"
        "# H1 right above a table\n"
        "| a | b |\n"
        "|---|---|\n"
        "| 1 | 2 |\n"
        "## Heading two\n"
        "\n"
        "---\n"
        "\n"
        "##### heading five\n"
        "###### heading six\n"
        "# H1\twith a tab\n"
        "text under\n"
        + FILLER
    ),
    # Drawn blocks at the edges: buffer start/end, back to back, in containers, taller than a window.
    "blocks": (
        "| top | table |\n"
        "|---|---|\n"
        "| x | y |\n"
        "```mermaid\n"
        "sequenceDiagram\n"
        "Alice->>Bob: hello\n"
        "Bob-->>Alice: hi back\n"
        "```\n"
        "| c | d |\n"
        "|---|---|\n"
        "| 3 | 4 |\n"
        "# Heading after table\n"
        "- list item\n"
        "\n"
        "  | in | list |\n"
        "  |---|---|\n"
        "  | 5 | 6 |\n"
        "\n"
        "> | in | quote |\n"
        "> |---|---|\n"
        "> | 7 | 8 |\n"
        "\n"
        "| tall | table |\n"
        "|---|---|\n"
        + "".join(f"| row {i} | value {i} |\n" for i in range(1, 19))
        + "```lua\n"
        "code right below a table\n"
        "```\n"
        "## H2\n"
        "```mermaid\n"
        "flowchart TD\n"
        + "".join(f"N{i}[node {i}] --> N{i + 1}[node {i + 1}]\n" for i in range(1, 8))
        + "```\n"
        "text\n"
        "| end | table |\n"
        "|---|---|\n"
        "| 9 | 10 |"
    ),
    # A wrapped H1 on line 1 and plain text: the scrollsweep.py document.
    "topwrap": "# " + "x" * 50 + "\n" + "".join(f"line {i}\n" for i in range(1, 13)),
}

FEATURES_DOC = (
    "# Big heading\n"
    "para one\n"
    "## Second heading\n"
    "para two\n"
    "### Third heading\n"
    "para three\n"
    "| a | b |\n"
    "|---|---|\n"
    "| 1 | 2 |\n"
    "\n"
    "```mermaid\n"
    "graph TD\n"
    "A-->B\n"
    "```\n"
    "ANCHOR\n"
    "end\n"
)

CONFIGS = {
    "base": [],
    "smooth": ["set smoothscroll scrolloff=4"],
    "so5": ["set scrolloff=5"],
    "cocu": ["set concealcursor=n"],
    "nowrap": ["set nowrap"],
    "number": ["set number relativenumber cpoptions+=n"],
    "list": ["set list listchars=tab:>-,eol:$,trail:~"],
    "linebreak": ["set linebreak showbreak=>>\\ "],
    "fold": ["setlocal foldmethod=expr foldexpr=v:lua.vim.treesitter.foldexpr() foldlevel=1"],
    "split": ["split", "wincmd j"],
}

STATE = """
local w = vim.api.nvim_get_current_win()
local v = vim.fn.winsaveview()
local wins = {}
for _, x in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  if vim.api.nvim_win_get_config(x).relative == "" then
    local p = vim.fn.win_screenpos(x)
    local xv = vim.api.nvim_win_call(x, vim.fn.winsaveview)
    wins[#wins + 1] = { id = x, top = p[1] - 1, left = p[2] - 1, height = vim.api.nvim_win_get_height(x),
      width = vim.api.nvim_win_get_width(x), current = x == w,
      view = { xv.topline, xv.topfill, xv.skipcol, xv.lnum, xv.col, xv.leftcol } }
  end
end
local errmsg = vim.v.errmsg
vim.v.errmsg = ""
return { view = { v.topline, v.topfill, v.skipcol, v.lnum, v.col },
  lines = vim.api.nvim_buf_line_count(0), bot = vim.fn.line("w$"), fold_end = vim.fn.foldclosedend(v.lnum), wins = wins, errmsg = errmsg,
  text = vim.api.nvim_buf_get_lines(0, 0, -1, false), mode = vim.api.nvim_get_mode().mode }
"""


# ---------------------------------------------------------------- one nvim with the fake GUI


class Session:
    def __init__(self, root, cols, rows, below=False):
        self.cols, self.rows, self.below = cols, rows, below
        self.raw = []
        self.gui = run.Gui(False, self.raw)
        self.gui.message = self.message
        self.tally = {}  # kind -> set of steps
        self.examples = {}  # kind -> first message
        self.edges = [(0, rows - 3)]  # (top, bottom) of each window, grid rows; one window until state() reads them
        self.label = ""
        self.nv = run.Nvim(root=root, on_message=self.message)
        self.gui.nv, self.gui.dir = self.nv, self.nv.dir.resolve()

    def note(self, kind, msg):
        self.tally.setdefault(kind, set()).add((self.label, self.gui.step))
        self.examples.setdefault(kind, f"[{self.label} step {self.gui.step}] {msg}")

    def message(self, msg):
        if msg[0] != 2 or msg[1] != "redraw":
            return
        for name, *calls in msg[2]:
            for args in calls:
                self.gui.screen.apply(name, args)
                if name == "flush":
                    self.gui.flushes += 1
                    self.audit()

    def flipped(self):
        """The grid upside down, so that the audits of the above contract read the below one."""
        screen = self.gui.screen
        f = run.Screen.__new__(run.Screen)
        f.__dict__.update(screen.__dict__)
        f.cells = screen.cells[::-1]
        f.cursor = (screen.rows - 1 - screen.cursor[0], screen.cursor[1])
        last = screen.rows - 1

        def after_marker(r):
            # The 'smoothscroll' marker is on the real row 0, the flipped grid's last row.
            if r.row != last:
                return False
            c = r.start - 1
            while c >= 0 and f.is_pad(last, c):
                c -= 1
            return c >= 0 and f.cells[last][c][1] in f.nontext
        f.after_marker = after_marker
        return f

    def runs(self):
        """The runs, with rows of the real grid."""
        if not self.below:
            return self.gui.screen.runs()
        last = self.gui.screen.rows - 1
        out = []
        for r in self.flipped().runs():
            out.append(run.Run(last - r.row, r.start, r.end, r.percent, r.chars, None if r.reserved is None else last - r.reserved))
        return out

    def audit(self):
        screen = self.gui.screen
        if self.below:
            flipped = self.flipped()
            errors = flipped.audit()
            edge_rows = {screen.rows - 1 - bottom for _, bottom in self.edges}
        else:
            errors = screen.audit()
            edge_rows = {top for top, _ in self.edges}
        for e in errors:
            m = re.match(r"(\d): run at row (\d+)", e)
            if m and m.group(1) == "1" and int(m.group(2)) in edge_rows:
                self.note("clip", e)
            else:
                self.note("audit" + e[0], e)
        # audit 1 lets grid row 0 go: count it as a clip too.
        source = flipped if self.below else screen
        for r in source.runs():
            if r.reserved is None and r.row == 0:
                self.note("clip", f"run at row {r.row} ({r.text()!r}) on the window's edge has no reserved row")

    def start(self, text, cmds):
        md = self.nv.dir / "test.md"
        md.write_text(text)
        self.nv.wait_response(self.nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
        self.nv.call("nvim_ui_attach", self.cols, self.rows, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
        self.nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
        self.nv.call("nvim_command", f"edit {md}")
        for c in cmds:
            self.nv.call("nvim_command", c)
        return self.state()

    def state(self):
        s = self.nv.call("nvim_exec_lua", STATE, [])
        self.edges = [(w["top"], w["top"] + w["height"] - 1) for w in s["wins"]]
        if s["errmsg"]:
            self.note("nvim-error", s["errmsg"])
        cur = next(w for w in s["wins"] if w["current"])
        if s["mode"].startswith("n"):
            r = self.gui.screen.cursor[0]
            if not cur["top"] <= r < cur["top"] + cur["height"]:
                self.note("cursor-outside", f"cursor on grid row {r}, window rows {cur['top']}-{cur['top'] + cur['height'] - 1}")
        return s

    def key(self, keys):
        self.gui.step += 1
        self.nv.call("nvim_input", keys)
        return self.state()

    def command(self, cmd):
        self.gui.step += 1
        self.nv.call("nvim_command", cmd)
        return self.state()

    def window_rows(self, w):
        """The text rows of window w as (char, mark) cells."""
        sc = self.gui.screen
        out = []
        for r in range(w["top"], w["top"] + w["height"]):
            row = []
            for c in range(w["left"], w["left"] + w["width"]):
                m = sc.mark(r, c)
                row.append((sc.cells[r][c][0], m[0] if m else None, m[1] if m else None))
            out.append(row)
        return out

    def window_text(self, w):
        return ["".join(ch for ch, _, _ in row) for row in self.window_rows(w)]

    def close(self):
        stderr = self.nv._stderr()
        if stderr != "(no stderr)":
            self.note("stderr", stderr[:300])
        self.nv.close()

    def results(self):
        return {k: len(v) for k, v in self.tally.items()}, self.examples


def merge(into, tally, examples):
    for k, n in tally.items():
        into["counts"][k] = into["counts"].get(k, 0) + n
    for k, e in examples.items():
        into["examples"].setdefault(k, e)


def new_result():
    return {"counts": {}, "examples": {}, "checks": {}, "info": {}}


def check(res, name, ok, detail=None):
    c = res["checks"].setdefault(name, {"pass": 0, "fail": 0, "first": None})
    if ok:
        c["pass"] += 1
    else:
        c["fail"] += 1
        if c["first"] is None:
            c["first"] = detail


def vkey(v):
    return (v[0], -v[1], v[2])


# ---------------------------------------------------------------- probes


def probe_sweep(root, below, doc, cfg, size=(40, 12)):
    res = new_result()
    s = Session(root, *size, below=below)
    s.label = f"sweep {doc} {cfg}"
    try:
        st = s.start(DOCS[doc], CONFIGS[cfg])
        v0 = st["view"]
        views = [v0]
        cap = 3 * st["lines"] + 40
        same = 0
        for _ in range(cap):
            st = s.key("<C-e>")
            v = st["view"]
            if vkey(v[:3]) < vkey(views[-1][:3]):
                check(res, "C-e never moves the view back", False, f"{cfg}/{doc}: {views[-1][:3]} -> {v[:3]}")
            same = same + 1 if v[:3] == views[-1][:3] else 0
            views.append(v)
            if same >= 2:
                break
        check(res, "C-e never moves the view back", True)
        check(res, "C-e reaches the last line", st["bot"] == st["lines"], f"{cfg}/{doc}: stopped at view {v[:3]}, bottom line {st['bot']} of {st['lines']}")
        back = [views[-1]]
        same = 0
        for _ in range(cap):
            st = s.key("<C-y>")
            v = st["view"]
            if vkey(v[:3]) > vkey(back[-1][:3]):
                check(res, "C-y never moves the view forward", False, f"{cfg}/{doc}: {back[-1][:3]} -> {v[:3]}")
            same = same + 1 if v[:3] == back[-1][:3] else 0
            back.append(v)
            if same >= 2:
                break
        check(res, "C-y never moves the view forward", True)
        check(res, "C-y returns to the first view", v[:3] == v0[:3], f"{cfg}/{doc}: start view {v0[:3]} end view {v[:3]}")
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
    merge(res, *s.results())
    return res


def probe_walk(root, below, doc, cfg, size=(40, 12)):
    res = new_result()
    s = Session(root, *size, below=below)
    s.label = f"walk {doc} {cfg}"
    try:
        st = s.start(DOCS[doc], CONFIGS[cfg] + ["normal! gg0"])
        n = st["lines"]
        folded = cfg == "fold"
        prev = st["view"][3]
        for _ in range(n + 5):
            st = s.key("j")
            lnum = st["view"][3]
            if not folded and lnum != min(prev + 1, n):
                check(res, "j moves one line down", False, f"{cfg}/{doc}: {prev} -> {lnum}")
                break
            prev = lnum
            if lnum == n or st["fold_end"] == n:
                prev = n
                break
        check(res, "j moves one line down", True)
        check(res, "j reaches the last line", prev == n, f"{cfg}/{doc}: stuck at {prev} of {n}")
        for _ in range(n + 5):
            st = s.key("k")
            lnum = st["view"][3]
            if lnum == 1:
                break
        check(res, "k reaches line 1", st["view"][3] == 1, f"{cfg}/{doc}: stuck at {st['view'][3]}")
        # gj / gk
        st = s.key("gg0")
        pos = (st["view"][3], st["view"][4], s.gui.screen.cursor)
        stuck = None
        for _ in range(6 * n + 20):
            st = s.key("gj")
            p = (st["view"][3], st["view"][4], s.gui.screen.cursor)
            if p[0] < pos[0]:
                stuck = f"{cfg}/{doc}: gj went back from line {pos[0]} to {p[0]}"
                break
            if p == pos and p[0] < n and st["fold_end"] != n:
                stuck = f"{cfg}/{doc}: gj stuck at line {p[0]} col {p[1]} grid {p[2]}"
                break
            pos = p
            if (p[0] == n or st["fold_end"] == n) and st["bot"] == n:
                break
        check(res, "gj walks to the last line", stuck is None and (pos[0] == n or st["fold_end"] == n), stuck or f"{cfg}/{doc}: ended at line {pos[0]}")
        stuck = None
        for _ in range(6 * n + 20):
            st = s.key("gk")
            p = (st["view"][3], st["view"][4], s.gui.screen.cursor)
            if p[0] > pos[0]:
                stuck = f"{cfg}/{doc}: gk went forward from line {pos[0]} to {p[0]}"
                break
            if p == pos and p[0] > 1:
                stuck = f"{cfg}/{doc}: gk stuck at line {p[0]} col {p[1]} grid {p[2]}"
                break
            pos = p
            if p[0] == 1:
                break
        check(res, "gk walks to line 1", stuck is None and pos[0] == 1, stuck or f"{cfg}/{doc}: ended at line {pos[0]}")
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
    merge(res, *s.results())
    return res


SNIPPETS = ["# New heading", "## Another", "| x | y |", "|---|---|", "text", "", "- item", "```mermaid",
            "```", "---", "### three", "> quote", "A-->B"]


def edit_ops(rng, n):
    line = rng.randint(1, max(1, n))
    kind = rng.randrange(11)
    if kind == 0:
        return f"{line}Gdd"
    if kind == 1:
        return f"{line}Go{rng.choice(SNIPPETS)}<Esc>"
    if kind == 2:
        return f"{line}GO{rng.choice(SNIPPETS)}<Esc>"
    if kind == 3:
        return "u"
    if kind == 4:
        return "<C-r>"
    if kind == 5:
        return f"{line}GJ"
    if kind == 6:
        return f"{line}Gx"
    if kind == 7:
        return f"{line}Gyyp"
    if kind == 8:
        return f"{line}Gddp"
    if kind == 9:
        return f"{line}G2dd"
    return f"{line}GA zz<Esc>"


class Oracle:
    """Fresh renders: a new buffer of the same text in a window of the same size and options."""

    def __init__(self, root, below, cfg_cmds):
        self.root, self.below, self.cmds = root, below, [c for c in cfg_cmds if c not in ("split", "wincmd j")]
        self.sessions = {}
        self.n = 0

    def render(self, text, w, cmds_extra=()):
        key = (w["width"], w["height"])
        s = self.sessions.get(key)
        if s is None:
            s = Session(self.root, w["width"], w["height"] + 2, self.below)
            s.label = "oracle"
            s.nv.wait_response(s.nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            s.nv.call("nvim_ui_attach", s.cols, s.rows, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            s.nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            self.sessions[key] = s
        self.n += 1
        md = s.nv.dir / f"o{self.n}.md"
        md.write_text("\n".join(text) + "\n")
        topline, topfill, skipcol, lnum, col, leftcol = w["view"]
        lua = f"""
        local old = vim.api.nvim_get_current_buf()
        vim.cmd.edit(vim.fn.fnameescape(...))
        if old ~= vim.api.nvim_get_current_buf() and vim.api.nvim_buf_is_valid(old) then
          pcall(vim.cmd, 'bwipeout! ' .. old)
        end
        for _, c in ipairs({json.dumps(self.cmds).replace('[', '{').replace(']', '}')}) do vim.cmd(c) end
        vim.api.nvim_win_set_cursor(0, {{ {lnum}, {col} }})
        """
        restore = f"vim.fn.winrestview({{ topline = {topline}, topfill = {topfill}, skipcol = {skipcol}, leftcol = {leftcol}, lnum = {lnum}, col = {col} }})"
        s.nv.call("nvim_exec_lua", lua, [str(md)])
        # Twice: nvim clamps 'topfill' to the filler rows that exist, and a plugin may lay rows out
        # only once the window draws.
        for _ in range(2):
            s.nv.call("nvim_exec_lua", restore, [])
            s.nv.call("nvim_eval", "0")
        if not w["current"]:
            s.nv.call("nvim_exec_lua", f"""
            local b = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_open_win(b, true, {{ relative = 'editor', row = {w['height']}, col = {w['width'] - 1}, width = 1, height = 1, style = 'minimal' }})
            """, [])
        s.nv.call("nvim_eval", "0")
        st = s.nv.call("nvim_exec_lua", STATE, [])
        main = next(x for x in st["wins"] if x["top"] == 0)
        main = dict(main, height=w["height"], width=w["width"])
        rows = s.window_rows(main)
        if not w["current"]:
            s.nv.call("nvim_command", "close")
        return rows, main["view"]

    def close(self):
        for s in self.sessions.values():
            s.close()


def probe_edits(root, below, doc, cfg, seed, steps=30, size=(50, 16)):
    res = new_result()
    rng = random.Random(seed)
    s = Session(root, *size, below=below)
    s.label = f"edits {doc} {cfg} seed {seed}"
    oracle = Oracle(root, below, CONFIGS[cfg])
    try:
        st = s.start(DOCS[doc], CONFIGS[cfg])
        for i in range(steps):
            op = edit_ops(rng, st["lines"])
            s.key(op)
            st = s.key(f"{rng.randint(1, st['lines'])}G")
            for w in st["wins"]:
                have = s.window_rows(w)
                want, oview = oracle.render(st["text"], w)
                same = have == want
                detail = None
                if not same:
                    diff = [r for r in range(len(have)) if have[r] != want[r]]
                    r = diff[0]
                    detail = (f"{cfg}/{doc} seed {seed} edit {i} {op!r} window {'current' if w['current'] else 'other'} view {w['view'][:3]} vs fresh {oview[:3]}: "
                              f"row {r}: have {''.join(c for c, _, _ in have[r])!r} fresh {''.join(c for c, _, _ in want[r])!r}")
                check(res, "every window equals a fresh render", same, detail)
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
        oracle.close()
    merge(res, *s.results())
    return res


def probe_features(root, below):
    res = new_result()
    s = Session(root, 60, 30, below=below)
    s.label = "features"
    try:
        st = s.start(FEATURES_DOC, ["normal! G"])
        cur = next(w for w in st["wins"] if w["current"])
        text = s.window_text(cur)
        runs = s.runs()
        big = {r.percent for r in runs}
        check(res, "H1, H2 and H3 are enlarged (200, 150, 125)", {200, 150, 125} <= big, f"enlarged percents {sorted(big)}")
        check(res, "every enlarged run has its reserved row", all(r.reserved is not None for r in runs), f"runs {[(r.row, r.reserved, r.text()) for r in runs]}")
        rules = [t for t in text if t.strip() and set(t.strip()) == {"─"} and len(t.rstrip()) >= cur["width"] - 1]
        check(res, "H1 and H2 have rule rows", len(rules) >= 2, f"rule rows {len(rules)}")
        check(res, "the table is drawn, not its source", any("┌" in t for t in text) and not any("|---|" in t for t in text), "\n".join(text))
        check(res, "the mermaid block is drawn, not its source", not any("graph TD" in t or "A-->B" in t for t in text), "\n".join(text))
        anchor = next((i for i, t in enumerate(text) if t.startswith("ANCHOR")), None)
        # Cursor on the H1: 1x, and ANCHOR keeps its row.
        st = s.key("gg")
        cur = next(w for w in st["wins"] if w["current"])
        text2 = s.window_text(cur)
        runs2 = s.runs()
        crow = s.gui.screen.cursor[0]
        check(res, "the cursor's heading is drawn at 1x", not any(r.row == crow for r in runs2), f"runs {[(r.row, r.text()) for r in runs2]} cursor row {crow}")
        anchor2 = next((i for i, t in enumerate(text2) if t.startswith("ANCHOR")), None)
        check(res, "revealing a heading keeps the rows below still", anchor == anchor2, f"ANCHOR row {anchor} -> {anchor2}")
        # Cursor into the table: source.
        st = s.key("8G")
        cur = next(w for w in st["wins"] if w["current"])
        text3 = s.window_text(cur)
        check(res, "the table the cursor enters shows its source", any("|---|" in t for t in text3), "\n".join(text3))
        st = s.key("13G")
        cur = next(w for w in st["wins"] if w["current"])
        text4 = s.window_text(cur)
        check(res, "the mermaid block the cursor enters shows its source", any("A-->B" in t for t in text4), "\n".join(text4))
        # TUI-like UI with no scale contract would go elsewhere; skipped here.
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
    merge(res, *s.results())
    return res


PERF_LUA = """
local keys = vim.api.nvim_replace_termcodes(..., true, false, true)
local t = vim.uv.hrtime()
vim.api.nvim_feedkeys(keys, 'tx', false)
local done = false
vim.schedule(function() done = true end)
vim.wait(5000, function() return done end, 1)
vim.cmd.redraw()
return (vim.uv.hrtime() - t) / 1e6
"""


def big_doc():
    out = []
    for i in range(250):
        out += [f"## Section {i}", "", f"Paragraph {i} with some words in it that go on for a while.", "",
                f"- item {i} a", f"- item {i} b", "  - nested", ""]
        if i % 50 == 25:
            out += ["```mermaid", "graph TD", "A-->B", "```", ""]
    return "\n".join(out) + "\n"


def table_doc():
    return "intro\n\n| a | b | c |\n|---|---|---|\n" + "".join(f"| r{i} | v{i} | w{i} |\n" for i in range(300)) + "\nend\n"


def probe_perf(root, below):
    res = new_result()
    s = Session(root, 80, 40, below=below)
    s.label = "perf"
    try:
        s.start(big_doc(), ["normal! 1000Gzz"])
        times = [s.nv.call("nvim_exec_lua", PERF_LUA, ["ix<Esc>"]) for _ in range(15)]
        res["info"]["5000-line doc: ms per typed char"] = round(statistics.median(times), 1)
        s.nv.call("nvim_command", "normal! gg")
        times = [s.nv.call("nvim_exec_lua", PERF_LUA, ["<C-e>"]) for _ in range(30)]
        res["info"]["5000-line doc: ms per <C-e> from the top"] = round(statistics.median(times), 1)
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
    merge(res, *s.results())
    s = Session(root, 80, 40, below=below)
    s.label = "perf table"
    try:
        s.start(table_doc(), ["split", "normal! 1Gzt", "wincmd w", "normal! 150Gzz"])
        times = []
        for _ in range(8):
            times.append(s.nv.call("nvim_exec_lua", PERF_LUA, ["yyp"]))
            times.append(s.nv.call("nvim_exec_lua", PERF_LUA, ["dd"]))
        res["info"]["300-row table, other window on its start: ms per row added/removed"] = round(statistics.median(times), 1)
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
    merge(res, *s.results())
    return res


# ---------------------------------------------------------------- main


def held_out():
    """The checkout's own documents, which the suite was not written against."""
    design = (REPO / "docs" / "design.md").read_text().splitlines(keepends=True)
    return {"readme": (REPO / "README.md").read_text(), "design": "".join(design[960:1180])}


def jobs_for_docs():
    jobs = []
    for doc in DOCS:
        for cfg in ("base", "smooth", "so5", "split", "number"):
            jobs.append((f"sweep {doc} {cfg}", probe_sweep, (doc, cfg, (80, 30))))
            if cfg != "split":
                jobs.append((f"walk {doc} {cfg}", probe_walk, (doc, cfg, (80, 30))))
    return jobs


def jobs_for(only):
    jobs = []
    if "features" in only:
        jobs.append(("features", probe_features, ()))
    for doc in DOCS:
        for cfg in CONFIGS:
            if "sweep" in only:
                jobs.append((f"sweep {doc} {cfg}", probe_sweep, (doc, cfg)))
            if "walk" in only and cfg != "split":
                jobs.append((f"walk {doc} {cfg}", probe_walk, (doc, cfg)))
    if "edits" in only:
        for doc in ("heads", "blocks"):
            for cfg in ("base", "split", "smooth", "cocu"):
                for seed in (1, 2):
                    jobs.append((f"edits {doc} {cfg} {seed}", probe_edits, (doc, cfg, seed)))
    if "perf" in only:
        jobs.append(("perf", probe_perf, ()))
    return jobs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(REPO))
    ap.add_argument("--docs", action="store_true")
    ap.add_argument("--below", action="store_true")
    ap.add_argument("--only", default="features,sweep,walk,edits,perf")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--json")
    args = ap.parse_args()
    only = set(args.only.split(","))
    root = Path(args.root).resolve()
    if args.docs:
        DOCS.clear()
        DOCS.update(held_out())
        jobs = jobs_for_docs()
    else:
        jobs = [j for j in jobs_for(only) if not (only - {"features", "sweep", "walk", "edits", "perf"}) or j[0] in only]
    total = new_result()
    t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        futs = {pool.submit(fn, str(root), args.below, *a): name for name, fn, a in jobs}
        for f in concurrent.futures.as_completed(futs):
            try:
                r = f.result()
            except Exception as e:  # a probe that dies is a finding
                r = new_result()
                r["counts"]["probe-died"] = 1
                r["examples"]["probe-died"] = f"{futs[f]}: {type(e).__name__}: {e}"[:400]
            for k, n in r["counts"].items():
                total["counts"][k] = total["counts"].get(k, 0) + n
            for k, e in r["examples"].items():
                total["examples"].setdefault(k, e)
            for k, c in r["checks"].items():
                t = total["checks"].setdefault(k, {"pass": 0, "fail": 0, "first": None})
                t["pass"] += c["pass"]
                t["fail"] += c["fail"]
                t["first"] = t["first"] or c["first"]
            total["info"].update(r["info"])
    total["seconds"] = round(time.monotonic() - t0)
    print(f"root {root}  protocol {'below' if args.below else 'above'}  {len(jobs)} probes in {total['seconds']} s")
    print("checks (failed / run):")
    for k, c in sorted(total["checks"].items()):
        print(f"  {'FAIL' if c['fail'] else 'ok  '} {c['fail']:3} / {c['pass'] + c['fail']:3}  {k}")
        if c["first"]:
            print(f"        first: {c['first'][:600]}")
    print("steps with (audits are per step, clip is informational):")
    for k, n in sorted(total["counts"].items()):
        print(f"  {k:15} {n:5}   e.g. {total['examples'].get(k, '')[:300]}")
    for k, v in total["info"].items():
        print(f"  perf: {k}: {v}")
    if args.json:
        Path(args.json).write_text(json.dumps(total, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
