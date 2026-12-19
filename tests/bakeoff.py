#!/usr/bin/env python3
"""Design-agnostic bakeoff for markdown-style.nvim prototypes. Judges only what a user sees.

    python3 tests/bakeoff.py [--root DIR] [--docs] [--only PROBE[,PROBE]] [--jobs N] [--json OUT]

--root is a directory with lua/markdown_style/init.lua whose setup() starts the plugin: this checkout
by default. --docs sweeps and walks the checkout's README.md and part of docs/design.md instead of the
suite's own documents, at 80 x 30. The fake GUI follows version 2 of the scale contract: a run's
reserved row is the row below it.

Probes:
  features  the plugin draws what it claims: enlarged H1-H3 with reserved rows, H1/H2 rules,
            tables and mermaid diagrams instead of source, 1x heading under the cursor with the
            rows below kept still, source of a block the cursor enters.
  sweep     <C-e> to the end of the document, then <C-y> back to the start, per window config.
  heights   the sweep under 'smoothscroll scrolloff=4' at 40 columns and each height from 9 to 20
            rows. A sweep under 'smoothscroll' at 40 columns reports the heights where <C-e>
            stalls; one at a height of STALL_BAND is in the stall band, not a failed view check.
  walk      j/k and gj/gk through the document, per window config.
  rows      the cursor on each line in turn; every line of every window takes the rows it takes
            with the cursor on line 1 (invariant 4, design.md 画面の行の作り方), per window config.
  edits    random edits; after each, every window's text rows equal a fresh nvim that opens the
            same text with the same size, cursor and view (an oracle for stale or doubled draws).
  widths    each input of the cells of chars ('ambiwidth', 'emoji', 'display' uhex, 'list' and
            'listchars', setcellwidths()) changed in two windows and changed back; after each
            change, every window equals a fresh nvim that never had other widths (an oracle for a
            memo whose key misses an input).
  perf      ms per edit and per <C-e> on big documents.

Every flush of every probe gets the GUI audits of tests/run.py (design.md 自動のテスト). An enlarged
run with no reserved row because its window ends under it passes audit 1 and is counted as a clip.
"""

import argparse
import concurrent.futures
import json
import random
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
    # Rows of text with each thing nvim conceals, each longer than 40 columns and shorter once
    # concealed, each a paragraph of its own: a line takes the rows of its longer form whatever line
    # the cursor is on.
    "text": "\n\n".join([
        "text ~~struck~~ here and it goes on to edg",
        "a `code span` here and the words run on t",
        "*emph* and _under_ and **strong** on and on",
        "an escaped \\* star and \\_ under, it goes o",
        "entity &amp; and &lt; with words to the ed",
        "a [shortcut] link and [full][ref] words to",
        "<https://example.com/a/b> autolink, words x",
        "see [link](https://ex.com/a) w\tyyyy z",
        "# see [link](https://ex.com/a) w\tyyyy z",
        '```python title="a long info string for this"\nx = 1\n```',
        "```markdown\nsee [a link](https://example.com/abc) and **b**\n```",
        "| name | value |\n|---|---|\n| **bold** and `code` | [link](http://x.org) aaa |",
        "- [ ] a task with [a link](https://x.org) to edg",
        "> quoted [link](https://example.com/q) words t",
        "end",
    ]) + "\n",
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

# Lines whose cells each width input changes, in every unit the plugin lays out: ambiguous α ① ─,
# 🌡 and 🇦 wide only with 'emoji', ^A that 'display' uhex draws as <01>, TABs that 'list' draws
# as ^I, a rule of ─.
WIDTHS_DOC = (
    "# Head α ① 🌡 🇦 \x01 and a [link](https://example.com/a) with words that wrap\n"
    "intro\n"
    "- item α ① 🌡 🇦 \x01 [link](https://example.com/abcdef) and more words to wrap\n"
    "- item\tα ① 🌡 🇦 [x](https://example.com/abcdefghijk) words words words words\n"
    "> quote α ① 🌡 \x01 [q](https://x.org) and words that wrap past the window's edge\n"
    "\tTAB line αα 🌡 \x01 [g](https://example.com/abcdefghij) to wrap in the window\n"
    "\n"
    "| a ─ α | 🌡 b | ① c [l](https://x.org) |\n"
    "|---|---|---|\n"
    "| ① α | 🇦 🌡 | x α |\n"
    "| long cell α α α α α α | 🌡🌡🌡🌡 | ①①①① |\n"
    "\n"
    "```mermaid\n"
    "graph TD\n"
    "A[🌡 node ─ α ①] --> B[🇦 ① α words that wrap in a label]\n"
    "B --> C[plain]\n"
    "```\n"
    "```mermaid\n"
    "sequenceDiagram\n"
    "Alice->>Bob: 🌡 hi ─ α ①\n"
    "Bob-->>Alice: 🇦 back\n"
    "```\n"
    "---\n"
    "## H2 α 🌡 \x01 ①\n"
    "end\n"
)

# Each width input: the commands that change it from nvim's default, and those that change it back.
# nvim 0.13 refuses any 'isprint' but its default (E519), so it has none. The last one also edits a
# line and moves the cursor in the same command: nvim lays the edit out with the cursor's new line
# before it draws, with no event since setcellwidths().
FLIPS = {
    "ambiwidth": (["set ambiwidth=double"], ["set ambiwidth=single"]),
    "emoji": (["set noemoji"], ["set emoji"]),
    "uhex": (["set display+=uhex"], ["set display-=uhex"]),
    "list": (["windo set list listchars=eol:$,nbsp:+", "1wincmd w"], ["windo set nolist listchars&", "1wincmd w"]),
    "listtab": (["windo set list listchars=tab:>-,eol:$", "1wincmd w"], ["windo set nolist listchars&", "1wincmd w"]),
    "cellwidths": (["call setcellwidths([[0x3b1, 0x3b1, 2], [0x2500, 0x2500, 2], [0x1f321, 0x1f321, 1]])"],
                   ["call setcellwidths([])"]),
    "cellwidths and an edit": (["call setcellwidths([[0x3b1, 0x3b1, 2]])"], ["call setcellwidths([])"],
                               'exe "normal! 3GA ' + "α" * 20 + '\\<Esc>10G"'),
}

CONFIGS = {
    "base": [],
    "smooth": ["set smoothscroll scrolloff=4"],
    "so5": ["set scrolloff=5"],
    "cocu": ["set concealcursor=n"],
    "cole1": ["set conceallevel=1"],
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
    def __init__(self, root, cols, rows):
        self.cols, self.rows = cols, rows
        self.raw = []
        self.gui = run.Gui(False, self.raw)
        self.gui.message = self.message
        self.tally = {}  # kind -> set of steps
        self.examples = {}  # kind -> first message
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

    def audit(self):
        screen = self.gui.screen
        runs = screen.runs()
        for e in screen.audit(runs):
            self.note("audit" + e[0], e)
        for r in runs:
            if screen.clipped(r):
                self.note("clip", f"run at row {r.row} ({r.text()!r}) on its window's last row has no reserved row")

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


def probe_sweep(root, doc, cfg, size=(40, 12)):
    res = new_result()
    s = Session(root, *size)
    s.label = f"sweep {doc} {cfg}" + ("" if size == (40, 12) else f" {size[0]}x{size[1]}")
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
    if cfg == "smooth" and size[0] == 40:
        band(res, doc, size[1])
    return res


# The grid heights where <C-e> may stall under 'smoothscroll scrolloff=4' at 40 columns: none.
# The stall came from nvim measuring the cursor's row with its drawn marks and its source
# unconcealed, before the reveal; rows.lua lays the reveal out at that measure (_on_conceal_line).
HEIGHTS = range(9, 21)
STALL_BAND = range(0)
STALL_CHECKS = ("C-e never moves the view back", "C-e reaches the last line")


# Reports whether <C-e> stalled. A stall at a height of STALL_BAND goes to the band instead of the
# view checks; at any other height, it fails them and the band check.
def band(res, doc, height):
    stalled = any(res["checks"].get(k, {}).get("fail") for k in STALL_CHECKS)
    res["stalls"] = {doc: {height: stalled}}
    if stalled and height in STALL_BAND:
        for k in STALL_CHECKS:
            res["checks"].pop(k, None)
    check(res, "<C-e> stalls only at the heights of STALL_BAND", not stalled or height in STALL_BAND,
          f"smooth/{doc} at 40 x {height}")


def probe_walk(root, doc, cfg, size=(40, 12)):
    res = new_result()
    s = Session(root, *size)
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


# Invariant 4 (design.md 画面の行の作り方): with the cursor on each line of the current window in
# turn, every line of every window on the buffer takes the rows it takes with the cursor on line 1.
# Returns each line that does not, with the first cursor line that changes it, or "".
ROWS = """
local api = vim.api
local cur = api.nvim_get_current_win()
local buf = api.nvim_win_get_buf(cur)
local wins = {}
for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
  if api.nvim_win_get_config(w).relative == "" and api.nvim_win_get_buf(w) == buf then
    wins[#wins + 1] = w
  end
end
local n = api.nvim_buf_line_count(buf)
local function heights()
  local out = {}
  for _, w in ipairs(wins) do
    for row = 0, n - 1 do
      out[#out + 1] = api.nvim_win_text_height(w, { start_row = row, end_row = row }).all
    end
  end
  return out
end
local first, seen, errors = nil, {}, {}
for lnum = 1, n do
  api.nvim_win_set_cursor(cur, { lnum, 0 })
  vim.cmd("redraw")
  local now = heights()
  first = first or now
  for k = 1, #now do
    if now[k] ~= first[k] and not seen[k] then
      seen[k] = true
      local w, row = wins[math.floor((k - 1) / n) + 1], (k - 1) % n
      errors[#errors + 1] = ("cursor on line %d: line %d of window %d takes %d rows, %d with the cursor on line 1: %q"):format(
        lnum, row + 1, vim.fn.win_id2win(w), now[k], first[k], api.nvim_buf_get_lines(buf, row, row + 1, false)[1])
    end
  end
end
return table.concat(errors, "; ")
"""


def probe_rows(root, doc, cfg, size=(40, 12)):
    res = new_result()
    s = Session(root, *size)
    s.label = f"rows {doc} {cfg}"
    try:
        s.start(DOCS[doc], CONFIGS[cfg])
        error = s.nv.call("nvim_exec_lua", ROWS, [])
        s.state()
        check(res, "a line takes the same rows whatever line the cursor is on (invariant 4)", error == "", f"{cfg}/{doc}: {error}")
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
    """Fresh renders: a new buffer of the same text in a window of the same size and options. Each
    nvim runs `first` before it opens any buffer."""

    def __init__(self, root, cfg_cmds, first=()):
        self.root, self.cmds = root, [c for c in cfg_cmds if c not in ("split", "wincmd j")]
        self.first = first
        self.sessions = {}
        self.n = 0

    def render(self, text, w):
        key = (w["width"], w["height"])
        s = self.sessions.get(key)
        if s is None:
            s = Session(self.root, w["width"], w["height"] + 2)
            s.label = "oracle"
            s.nv.wait_response(s.nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
            s.nv.call("nvim_ui_attach", s.cols, s.rows, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            s.nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            for c in self.first:
                s.nv.call("nvim_command", c)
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


def probe_edits(root, doc, cfg, seed, steps=30, size=(50, 16)):
    res = new_result()
    rng = random.Random(seed)
    s = Session(root, *size)
    s.label = f"edits {doc} {cfg} seed {seed}"
    oracle = Oracle(root, CONFIGS[cfg])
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


# Two windows side by side, of different widths, and the cursor in the table: each width input
# changes, then changes back. After each change, every window must equal a fresh nvim that had the
# widths it has now from the start: a memo whose key misses an input keeps cells from before.
def probe_widths(root, size=(100, 60)):
    res = new_result()
    s = Session(root, *size)
    s.label = "widths"
    oracles = {}

    def compare(state, cmds, step):
        st = s.state()
        oracle = oracles.get(state)
        if oracle is None:
            oracle = oracles[state] = Oracle(root, [], [c.removeprefix("windo ") for c in cmds])
        for w in st["wins"]:
            have = s.window_rows(w)
            want, oview = oracle.render(st["text"], w)
            detail = None
            if have != want:
                r = next(r for r in range(len(have)) if have[r] != want[r])
                detail = (f"widths {step}: window {'current' if w['current'] else 'other'} {w['width']}x{w['height']} "
                          f"view {w['view'][:3]} vs fresh {oview[:3]}: row {r}: have {''.join(c for c, _, _ in have[r])!r} "
                          f"fresh {''.join(c for c, _, _ in want[r])!r}")
            check(res, "every window equals a fresh render after a width input changes", have == want, detail)

    try:
        s.start(WIDTHS_DOC, ["vsplit", "vertical resize 45", "normal! 10G"])
        compare("default", [], "at the start")
        for name, (on, off, *keys) in FLIPS.items():
            for c in on[:-1]:
                s.command(c)
            s.command(" | ".join(on[-1:] + keys))
            compare(name, on, f"after {name}")
            for c in off:
                s.command(c)
            compare("default", [], f"after {name} and back")
    except run.Fail as e:
        s.note("crash", str(e)[:300])
    finally:
        s.close()
        for oracle in oracles.values():
            oracle.close()
    merge(res, *s.results())
    return res


def probe_features(root):
    res = new_result()
    s = Session(root, 60, 30)
    s.label = "features"
    try:
        st = s.start(FEATURES_DOC, ["normal! G"])
        cur = next(w for w in st["wins"] if w["current"])
        text = s.window_text(cur)
        runs = s.gui.screen.runs()
        big = {r.percent for r in runs}
        check(res, "H1, H2 and H3 are enlarged (200, 150, 125)", {200, 150, 125} <= big, f"enlarged percents {sorted(big)}")
        check(res, "every enlarged run has its reserved row", all(r.reserved is not None for r in runs), f"runs {[(r.row, r.reserved, r.text()) for r in runs]}")
        rules = [t for t in text if t.strip() and set(t.strip()) == {"─"} and len(t.rstrip()) >= cur["width"] - 1]
        check(res, "H1 and H2 have rule rows", len(rules) >= 2, f"rule rows {len(rules)}")
        check(res, "the table is drawn, not its source", any("│ a │ b │" in t for t in text) and not any("|---|" in t for t in text), "\n".join(text))
        header = next((i for i, t in enumerate(text) if t.startswith("│ a │ b │")), None)
        check(res, "the mermaid block is drawn, not its source", not any("graph TD" in t or "A-->B" in t for t in text), "\n".join(text))
        anchor = next((i for i, t in enumerate(text) if t.startswith("ANCHOR")), None)
        # Cursor on the H1: 1x, and ANCHOR keeps its row.
        st = s.key("gg")
        cur = next(w for w in st["wins"] if w["current"])
        text2 = s.window_text(cur)
        runs2 = s.gui.screen.runs()
        crow = s.gui.screen.cursor[0]
        check(res, "the cursor's heading is drawn at 1x", not any(r.row == crow for r in runs2), f"runs {[(r.row, r.text()) for r in runs2]} cursor row {crow}")
        anchor2 = next((i for i, t in enumerate(text2) if t.startswith("ANCHOR")), None)
        check(res, "revealing a heading keeps the rows below still", anchor == anchor2, f"ANCHOR row {anchor} -> {anchor2}")
        # Cursor into the table: source.
        st = s.key("8G")
        cur = next(w for w in st["wins"] if w["current"])
        text3 = s.window_text(cur)
        check(res, "the table the cursor enters shows its source", any("|---|" in t for t in text3), "\n".join(text3))
        header3 = next((i for i, t in enumerate(text3) if t.startswith("| a | b |")), None)
        check(res, "the header's source is on the row of its drawn text", header is not None and header == header3, f"header row {header} -> {header3}")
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


def probe_perf(root):
    res = new_result()
    s = Session(root, 80, 40)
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
    s = Session(root, 80, 40)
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
            jobs.append((f"rows {doc} {cfg}", probe_rows, (doc, cfg, (80, 30))))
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
            if "rows" in only:
                jobs.append((f"rows {doc} {cfg}", probe_rows, (doc, cfg)))
    if "heights" in only:
        for doc in ("heads", "topwrap"):
            for h in HEIGHTS:
                jobs.append((f"heights {doc} {h}", probe_sweep, (doc, "smooth", (40, h))))
    if "edits" in only:
        for doc in ("heads", "blocks"):
            for cfg in ("base", "split", "smooth", "cocu"):
                for seed in (1, 2):
                    jobs.append((f"edits {doc} {cfg} {seed}", probe_edits, (doc, cfg, seed)))
    if "widths" in only:
        jobs.append(("widths", probe_widths, ()))
    if "perf" in only:
        jobs.append(("perf", probe_perf, ()))
    return jobs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(REPO))
    ap.add_argument("--docs", action="store_true")
    ap.add_argument("--only", default="features,sweep,walk,rows,heights,edits,widths,perf")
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
        jobs = [j for j in jobs_for(only) if not (only - {"features", "sweep", "walk", "rows", "heights", "edits", "widths", "perf"}) or j[0] in only]
    total = new_result()
    stalls = {}
    t0 = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        futs = {pool.submit(fn, str(root), *a): name for name, fn, a in jobs}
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
            for doc, heights in r.get("stalls", {}).items():
                stalls.setdefault(doc, {}).update(heights)
    total["seconds"] = round(time.monotonic() - t0)
    total["stalls"] = {doc: {str(h): stalled for h, stalled in sorted(hs.items())} for doc, hs in stalls.items()}
    print(f"root {root}  {len(jobs)} probes in {total['seconds']} s")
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
    for doc, heights in sorted(total["stalls"].items()):
        hs = [int(h) for h in heights]
        at = [h for h in hs if heights[str(h)]]
        span = f"heights {min(hs)}-{max(hs)}" if len(hs) > 1 else f"height {hs[0]}"
        print(f"  stall band: smooth/{doc} at 40 columns, {span}: stalls at {at or 'none'}")
    if args.json:
        Path(args.json).write_text(json.dumps(total, indent=1, ensure_ascii=False))


if __name__ == "__main__":
    main()
