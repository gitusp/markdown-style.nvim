#!/usr/bin/env python3
"""Time each keystroke to the flush that draws it, with and without the plugin (R5.1).

    python3 tests/bench.py [--runs N] [--cases a,b] [--base CHECKOUT] [--lines N] [--table-rows N]
                           [--columns N] [--block-rows N]

docs/design.md (速さの測定) describes the files, the keys, the sides, and the budget.
Each run starts a fresh nvim per file and side, and rotates which side goes first. The
sides that load the plugin also audit every flush, as tests/run.py does, and load
image-preview.nvim, as tests/run.py does, so that the plugin looks for images. The GUI answers a
load only in the table-image case, as tests/run.py's GUI does, so that only that case draws images.
--base adds a side that loads the plugin from another checkout, to compare two versions in one run.
"""

import argparse
import functools
import os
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
CHARS = "abcdefghij"
# The third backtick puts every heading below in a code block. Its backspace brings them back.
FENCES = 3
CASES = ("typing", "fence", "unfence", "table", "table-split", "table-row", "mermaid", "mermaid-split", "image", "img",
         "html", "table-image")
# The typing and fence cases on the file with no lists.
PLAIN = tuple("plain-" + case for case in CASES[:3])
# What the image and img cases put at the start of a body row, each with its image's file beside
# the markdown.
IMAGES = {"image": ("![a](a.png) ", "a.png"), "img": ('<img src="t.png" width="70"> ', "t.png")}
# The <img> in the html case's block, and its file.
BLOCK_IMAGE = ('<img src="b.png" width="70">', "b.png")
# The rows above the table.
TABLE_TOP = 20


def body(n, k):
    return f"Body line {k} of section {n}, plain text that fills part of the row."


def items(n):
    """The 7 rows under heading n: prose, bullets, tasks, and numbered items in turn."""
    return (
        [body(n, k) for k in range(7)],
        [body(n, 0), f"- Item one of section {n}", "  - Nested item with `code`", "    * Deep item", "  - Nested item",
         "- Item two with **bold words** and [a link](https://example.com/a)", "* Starred item"],
        [body(n, 0), f"- [ ] Open task of section {n}", "- [x] Done task", "  - [ ] Nested open task",
         "  - [x] Nested done task", "- [ ] Open task with `code`", "- Item beside the tasks"],
        [body(n, 0), f"1. First step of section {n}", "2. Second step", "   - Detail under a step",
         "   - Another detail", "3. Third step with **bold words**", "4. Fourth step"],
    )[n % 4]


def markdown(lines, lists):
    """lines rows: a heading every 10 rows, H1 to H6 in turn. One heading in 5 has **, `, and a
    link, and wraps at 120 columns. With lists, 3 headings in 4 have list items under them."""
    out = []
    for n in range(lines // 10):
        level = n % 6 + 1
        text = f"Heading {n}"
        if n % 5 == 4:
            text += " with **bold words**, `code`, and [a link](https://example.com/a/long/path) " + "long " * 12
        out += [f"{'#' * level} {text}", ""]
        out += items(n) if lists else [body(n, k) for k in range(7)]
        out.append("")
    return "\n".join(out[:lines]) + "\n"


def block(lines, rows):
    """The file with lists, with an html block of rows rows right below the middle heading: a
    <div>, rows of <p>, BLOCK_IMAGE in the middle, and the </div>. Returns the file and the row,
    from 1, of the <p> right below BLOCK_IMAGE."""
    out = markdown(lines, True).splitlines()
    # The rows of section n start at row 10n, from 0, and its first body row is row 10n + 2.
    at = lines // 20 * 10 + 2
    half = (rows - 3) // 2
    paragraphs = [f"<p>{body(0, k)}</p>" for k in range(rows - 3)]
    out[at:at] = ["<div>"] + paragraphs[:half] + [BLOCK_IMAGE[0]] + paragraphs[half:] + ["</div>", ""]
    return "\n".join(out) + "\n", at + half + 3


def table(rows, image=None):
    """A pipe table of 4 columns and rows body rows, with prose above and below. One row in 3
    has **, `, and a link. With image, another row in 3 has it in its last cell."""
    out = [body(0, k) for k in range(TABLE_TOP - 1)]
    out += ["", "| Name | Text | Link | Note |", "|---|---|---|---|"]
    digits = len(str(rows - 1))
    for k in range(rows):
        # Every first cell is as wide as the others, so a character typed in one widens the column.
        name = f"Row {k:0{digits}}"
        if k % 3 == 1:
            out.append(f"| **{name}** | `code {k}` | [link {k}](https://example.com/{k}) | note |")
        else:
            note = image if image and k % 3 == 2 else "note"
            out.append(f"| {name} | plain text {k} | value {k} | {note} |")
    out += [""] + [body(1, k) for k in range(29)]
    return "\n".join(out) + "\n"


def sequence(n):
    """A sequence diagram of 4 participants: an activation, a self message, an alt frame, and a note."""
    return ["sequenceDiagram", f"participant C as Client {n}", "participant G as Gateway",
            "participant S as Service", "participant D as Database",
            f"C->>+G: request {n} with a body that takes a long line", "G->>S: forward the call",
            "S->>S: check the input", "alt the reply is cached", "S-->>G: cached reply", "else",
            "S->>D: read the rows", "D-->>S: rows", "S-->>G: fresh reply", "end",
            "G-->>-C: response", "Note over C,D: the request is done"]


def flowchart(n):
    """A flowchart of 7 nodes: a decision, an edge back, labels, and the three line styles."""
    return [f"flowchart {('TD', 'LR')[n % 2]}", f"A([Start {n}]) --> B{{Is the input valid?}}",
            "B -->|yes| C[Process the request]", "B -->|no| D[Report the error]", "D -.-> A",
            "C ==> E[(Store the result)]", "C --> F[Notify the user] --> G((Done))", "E --> G"]


def state(n):
    """A state diagram of 5 states, one of them composite."""
    return ["stateDiagram-v2", "[*] --> Idle", f"Idle --> Running: start {n}", "state Running {",
            "[*] --> Loading", "Loading --> Working: loaded", "Working --> [*]", "}",
            "Running --> Idle: finished", "Running --> Failed: error", "Failed --> [*]"]


WORDS = ("reads the input", "checks the batch", "writes the rows to the store", "sends a reply",
         "waits", "retries the call that failed", "merges the parts", "logs")
SHAPES = ("[{}]", "({})", "{{{}}}", "([{}])", "[({})]")


def large():
    """A flowchart of 50 nodes and 60 edges, top down. Node 0 fans out to 5 subgraphs side by side,
    each 8 nodes in two branches that meet, and the subgraphs meet in a chain of 9 nodes. An edge
    joins two subgraphs, and one goes back up the chain. 16 edges have a label. The last line
    ends in the label of node 49, the last of the chain."""
    def node(i):
        return f"n{i}" + SHAPES[i % 5].format(f"Step {i} {WORDS[i % len(WORDS)]}")

    def edge(k, a, b, label=None):
        arrow = "-.->" if k % 5 == 4 else "==>" if k % 7 == 6 else "-->"
        label = label or (("yes", "next batch", "the rows are ready")[k // 4 % 3] if k % 4 == 3 else None)
        return f"{a} {arrow}{f'|{label}|' if label else ''} {b}"

    out, k, seen = ["flowchart TD"], 0, set()

    def add(a, b, label=None):
        nonlocal k
        ends = [f"n{i}" if i in seen else node(i) for i in (a, b)]
        seen.update((a, b))
        out.append(edge(k, *ends, label))
        k += 1

    for g in range(5):
        p = 8 * g + 1
        out.append(f"subgraph s{g} [Stage {g}]")
        for a, b in ((0, 1), (0, 2), (1, 3), (2, 4), (3, 5), (4, 5), (5, 6), (6, 7)):
            add(p + a, p + b)
        out.append("end")
    for g in range(5):
        add(0, 8 * g + 1)
        add(8 * g + 8, 41)
    add(4, 13)
    for i in range(41, 48):
        add(i, i + 1)
    add(45, 41, "retry")
    add(48, 49)
    return out


# The sections of the mermaid file, and the one that holds the large flowchart.
SECTIONS = 20
LARGE = 10


def diagrams():
    """The mermaid file, and its rows that the keys go to: SECTIONS sections, each a heading, three
    paragraphs, a diagram, and a paragraph right below the closing fence. The diagram of section
    LARGE is large(), and the others cycle through sequence(), flowchart() and state(). The places
    are the row and byte where the label of node 49 ends in the last line of large(), and the row
    right below its closing fence."""
    out = []
    for n in range(SECTIONS):
        out += [f"{'#' * (n % 3 + 1)} Section {n}", ""]
        for p in range(3):
            out += [body(n, 7 * p + k) for k in range(7)] + [""]
        src = large() if n == LARGE else (sequence, flowchart, state)[n % 3](n)
        out += ["```mermaid", src[0]] + ["    " + line for line in src[1:]] + ["```"]
        if n == LARGE:
            label = (len(out) - 2, out[-2].rindex("batch") + len("batch"))
            below = len(out)
        out += [body(n, 21 + k) for k in range(3)] + [""]
    return "\n".join(out) + "\n", label, below


class Bench:
    def __init__(self, nv, plugin):
        self.nv, self.plugin = nv, plugin
        self.screen = run.Screen()
        self.consumed = 0
        self.bad = 0
        self.answered = 0
        self.held = {}

    def redraws(self):
        return [msg[2] for msg in self.nv.msgs[self.consumed:] if msg[0] == 2 and msg[1] == "redraw"]

    def frame(self):
        return self.rows(), [vars(r) for r in self.screen.runs()], self.screen.placements(), self.screen.cursor

    def replay(self, before=None):
        for redraw in self.redraws():
            for name, *calls in redraw:
                for args in calls:
                    self.screen.apply(name, args)
                    if name == "flush" and before is not None:
                        if self.screen.cells == before:
                            raise run.Fail("the first timed flush drew nothing")
                        self.first = self.frame()
                        self.drawn = self.first[0]
                        before = None
                    if name == "flush" and self.plugin and (self.screen.audit() or self.screen.image_audit(self.held)):
                        self.bad += 1
        self.consumed = len(self.nv.msgs)

    def answer(self):
        """Answers each load that nvim asked of the GUI since the last answer, as tests/run.py's GUI
        does when it holds no reply, and waits until nvim draws what the answers change."""
        while self.answered < len(self.nv.msgs):
            start, self.answered = self.answered, len(self.nv.msgs)
            for msg in self.nv.msgs[start:self.answered]:
                if msg[:2] != [2, "neovim_gui_image_load"]:
                    continue
                id, path = msg[2][:2]
                width, height = run.natural_size(path)
                self.held[id] = path
                data = {"id": id, "width": width, "height": height}
                self.settle("nvim_exec_autocmds", "User", {"pattern": "NeovimGuiImage", "data": data})

    def settle(self, method, *params):
        result = self.nv.call(method, *params)
        self.replay()
        return result

    def rows(self):
        return [self.screen.row_text(r) for r in range(self.screen.rows)]

    def key(self, keys):
        return self.timed("nvim_input", keys)

    def timed(self, method, *params):
        """Milliseconds from sending a request to receiving the first redraw that has a flush. The
        redraws reach the grid and the audit after the clock stops, on every side alike.
        self.drawn is the grid as that redraw left it. Fails unless the redraw changed the grid."""
        nv = self.nv
        self.replay()
        before = [row[:] for row in self.screen.cells]
        start = time.perf_counter()
        request = nv.request(method, *params)
        while not any(event[0] == "flush" for redraw in self.redraws() for event in redraw):
            if not nv._read(run.TIMEOUT):
                raise run.Fail(f"no flush within {run.TIMEOUT}s of {method} {params!r}")
        elapsed = (time.perf_counter() - start) * 1000
        self.replay(before)
        nv.wait_response(request)
        nv.wait_quiet(nv.request("nvim_get_mode"))
        self.replay()
        return elapsed


def fences(b, want, prefix, lists):
    """Types in the first heading, then types and deletes the third backtick of a fence above
    every heading. With the plugin, fails unless each key changed the layout as it should."""
    times = {}
    b.settle("nvim_input", "ggA")
    if prefix + "typing" in want:
        times[prefix + "typing"] = [b.key(c) for c in CHARS]
        # The cursor's heading draws at 1x, over the blank row that keeps its reserved row (scale
        # contract v2).
        top = b.rows()[:2]
        if b.below and not (top[0].endswith(CHARS) and top[1] == ""):
            raise run.Fail(f"the typed heading is not laid out at 1x over a blank row: {top}")
    if want.isdisjoint({prefix + "fence", prefix + "unfence"}):
        return times

    def laid():
        """Whether the screen has an enlarged heading and, in the file with lists, a drawn bullet."""
        found = [bool(b.screen.runs())]
        if lists:
            found.append(any("•" in row for row in b.rows()))
        return found

    b.settle("nvim_input", "<Esc>ggO``")
    if b.plugin and not all(laid()):
        raise run.Fail(f"before the fence: headings and bullets on the screen {laid()}")
    times[prefix + "fence"], times[prefix + "unfence"] = [], []
    for _ in range(FENCES):
        for case, key, there in (("fence", "`", False), ("unfence", "<BS>", True)):
            times[prefix + case].append(b.key(key))
            if b.plugin and any(on != there for on in laid()):
                raise run.Fail(f"{case}: headings and bullets on the screen {laid()}")
    return times


def tables(b, want, rows):
    """Types in the first cell of the table's middle row, which widens the column: in one
    window, then with a second window that draws the table's end. Fails unless the typed
    text is on the screen, and unless only the second window draws the table, wider at each
    key's flush. Then pastes the middle row below itself and undoes it, in turn, with the second
    window drawing the table's start. Fails unless each key adds or removes the row, and unless
    the second window draws the table at each key's flush."""
    times = {}
    middle = TABLE_TOP + 2 + rows // 2 + 1
    cell = f"{middle}G0f|hi"

    def border(drawn):
        return max((len(row) for row in drawn if row.startswith("└")), default=0)

    def typing(split):
        b.settle("nvim_input", cell)
        widths, ms = [border(b.rows())], []
        for c in CHARS:
            ms.append(b.key(c))
            widths.append(border(b.drawn))
        if CHARS not in b.screen.row_text(b.screen.cursor[0]):
            raise run.Fail(f"the typed cell is not on the cursor's row: {b.screen.row_text(b.screen.cursor[0])!r}")
        if split:
            right = widths[0] > 0 and all(after == before + 1 for before, after in zip(widths, widths[1:]))
        else:
            right = not any(widths)
        if b.plugin and not right:
            raise run.Fail(f"the width of the drawn table at each flush, {'two windows' if split else 'one window'}: {widths}")
        b.settle("nvim_input", "<Esc>")
        return ms

    if "table" in want:
        times["table"] = typing(False)
    if "table-split" in want:
        # The lower window keeps its cursor two rows below the table, on the window's last row.
        b.settle("nvim_input", f"{TABLE_TOP + 2 + rows + 2}G:split<CR><C-w>jzb<C-w>k")
        times["table-split"] = typing(True)
    if "table-row" in want:
        # 'showcmd' would draw each key, and flush, before the key changes the text.
        b.settle("nvim_command", "set noshowcmd")
        b.settle("nvim_input", f"<C-w>o{TABLE_TOP}G:split<CR><C-w>jzt<C-w>k{middle}Gyy")
        count = b.settle("nvim_buf_line_count", 0)
        times["table-row"], counts = [], []
        for key in "pu" * 5:
            times["table-row"].append(b.key(key))
            counts.append(b.settle("nvim_buf_line_count", 0) - count)
            if b.plugin and not any(row.startswith("┌") for row in b.drawn):
                raise run.Fail(f"no drawn table at the flush of {key!r}")
        if counts != [1, 0] * 5:
            raise run.Fail(f"the rows each key added: {counts}")
    return times


def table_images(b, want, rows):
    """The keys of the table-split case on the table whose rows hold images, after the GUI answers
    the loads. With a plugin that draws the images of cells, fails unless the lower window draws
    them at the last key's flush."""
    b.answer()
    times = {"table-image": tables(b, {"table-split"}, rows)["table-split"]}
    if b.cells and not b.screen.placements():
        raise run.Fail("the drawn table shows no image")
    return times


def mermaids(b, want, label, below):
    """Types at the end of the row right below the large flowchart: in one window, then in the
    flowchart's source, at the end of the label of its last node, with a second window that draws
    the flowchart's end. Fails unless the typed text is on the cursor's row, and, on a side whose
    plugin draws diagrams, unless each key's flush shows the drawing: above the cursor in one
    window, and changed in the lower window of two."""
    times = {}

    def drawing(rows):
        return not any("-->" in row for row in rows) and any(c in row for row in rows for c in "─│")

    def typed():
        if CHARS not in b.screen.row_text(b.screen.cursor[0]):
            raise run.Fail(f"the typed text is not on the cursor's row: {b.screen.row_text(b.screen.cursor[0])!r}")
        b.settle("nvim_input", "<Esc>")

    if "mermaid" in want:
        b.settle("nvim_input", f"{below + 1}GA")
        times["mermaid"] = []
        for c in CHARS:
            times["mermaid"].append(b.key(c))
            if b.diagrams and not drawing(b.drawn[:b.screen.cursor[0]]):
                raise run.Fail(f"the rows above the cursor at the flush of {c!r}: {b.drawn[:b.screen.cursor[0]]}")
        typed()
    if "mermaid-split" in want:
        # The lower window keeps its cursor on the row right below the flowchart, on its last row.
        b.settle("nvim_input", f"{below + 1}G:split<CR><C-w>jzb<C-w>k{label[0] + 1}G{label[1] + 1}|i")
        top, height = b.settle("nvim_exec_lua", "return { vim.fn.win_screenpos(2)[1] - 1, vim.fn.winheight(2) }", [])
        times["mermaid-split"] = []
        for c in CHARS:
            before = b.rows()[top:top + height]
            times["mermaid-split"].append(b.key(c))
            lower = b.drawn[top:top + height]
            if b.diagrams and (lower == before or not drawing(lower)):
                raise run.Fail(f"the lower window at the flush of {c!r}, {'unchanged' if lower == before else 'not drawn'}: {lower}")
        typed()
    return times


def asked(b, name):
    """Fails unless nvim asked the GUI to load the image file name."""
    if not any(msg[:2] == [2, "neovim_gui_image_load"] and msg[2][1].endswith("/" + name) for msg in b.nv.msgs):
        raise run.Fail(f"the plugin did not find the image: nvim asked the GUI for no load of {name}")


def typed(b):
    if not b.screen.row_text(b.screen.cursor[0]).rstrip().endswith(CHARS):
        raise run.Fail(f"the typed row is not on the cursor's row: {b.screen.row_text(b.screen.cursor[0])!r}")


def images(b, want, lines):
    """Types at the end of a body row in the middle of the file with lists, after putting an
    image at the row's start: a markdown image for the image case, and an <img> one section below
    for the img case. With a plugin that looks for that image, fails unless nvim asked the GUI to
    load its file."""
    times = {}
    for k, (case, (image, name)) in enumerate(IMAGES.items()):
        if case not in want:
            continue
        # The rows of section n start at row 10n + 1, and its first body row is row 10n + 3. nvim_input
        # reads a < as the start of a key's name.
        b.settle("nvim_input", f"{(lines // 20 + k) * 10 + 3}G0i{image.replace('<', '<LT>')}<Esc>A")
        looks = b.images if case == "image" else b.tags
        if looks:
            asked(b, name)
        times[case] = [b.key(c) for c in CHARS]
        typed(b)
        b.settle("nvim_input", "<Esc>")
    return times


def blocks(b, want, row):
    """Types at the end of the row right below the <img> of the long html block. With a plugin
    that looks for <img> tags, fails unless nvim asked the GUI to load its file."""
    b.settle("nvim_input", f"{row}GA")
    if b.tags:
        asked(b, BLOCK_IMAGE[1])
    times = {"html": [b.key(c) for c in CHARS]}
    typed(b)
    return times


def one_run(scene, path, side, root, want, size, image_preview):
    """{case: [ms]} of scene and the stale flushes. root is the checkout of the plugin, or None
    on a side with no plugin."""
    with run.Nvim(root or run.ROOT, image_preview if root else None) as nv:
        b = Bench(nv, root is not None)
        b.diagrams = root is not None and (root / "lua" / "markdown_style" / "mermaid.lua").is_file()
        b.images = root is not None and (root / "lua" / "markdown_style" / "image.lua").is_file()
        # A checkout from before #52 finds no <img>.
        b.tags = b.images and "html_block" in (root / "lua" / "markdown_style" / "image.lua").read_text()
        # A checkout from before #79 draws no image in a table's cells.
        b.cells = b.images and "markdown_style.image" in (root / "lua" / "markdown_style" / "pipe_table.lua").read_text()
        # A checkout from before contract v2 scales no heading for this GUI, and keeps no reserved row.
        b.below = root is not None and 'neovim_gui_scale == "2"' in (root / "lua" / "markdown_style" / "init.lua").read_text()
        nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, run.GUI_ATTRIBUTES))
        b.settle("nvim_ui_attach", *size, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
        if root:
            api = b.settle("nvim_exec_lua", "local ip = require('image_preview') ip.setup() return ip.api", [])
            if b.images and api != 1:
                raise run.Fail(f"image-preview.nvim at {image_preview} has no API: its api is {api}")
            loaded = b.settle("nvim_exec_lua", "local m = require('markdown_style') m.setup() "
                              "return debug.getinfo(m.setup, 'S').source", [])
            if not Path(loaded[1:]).resolve().is_relative_to(root):
                raise run.Fail(f"{side} loaded the plugin from {loaded}, not from {root}")
        b.settle("nvim_command", f"edit {path}")
        if side == "conceal":
            b.settle("nvim_command", "setlocal conceallevel=2")
        times = scene(b, want)
        error = nv.call("nvim_exec_lua", "return vim.v.errmsg", [])
        if error:
            raise run.Fail(f"nvim error: {error}")
        return times, b.bad


def summary(samples):
    return f"median {statistics.median(samples):6.1f} ms, {min(samples):6.1f} to {max(samples):6.1f} (n={len(samples)})"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--cases", default=",".join(CASES),
                        help=f"comma-separated, from {', '.join(CASES + PLAIN)} (default: %(default)s)")
    parser.add_argument("--base", type=Path, help="a checkout whose plugin runs as a fourth side, base")
    parser.add_argument("--lines", type=int, default=5000)
    parser.add_argument("--table-rows", type=int, default=300)
    parser.add_argument("--columns", type=int, default=SIZE[0], help="the UI's width (default: %(default)s)")
    parser.add_argument("--block-rows", type=int, default=300, help="the rows of the html case's block (default: %(default)s)")
    args = parser.parse_args()
    size = (args.columns, SIZE[1])
    want = set(args.cases.split(","))
    if want - set(CASES + PLAIN):
        parser.error(f"no case {', '.join(sorted(want - set(CASES + PLAIN)))}")
    roots = {"plugin": run.ROOT}
    sides = SIDES
    if args.base:
        roots["base"] = args.base.resolve()
        if not (roots["base"] / "lua" / "markdown_style").is_dir():
            parser.error(f"no plugin in {roots['base']}")
        sides = ("plugin", "base") + SIDES[1:]
    image_preview = run.checkout_image_preview()
    chart, label, below = diagrams()
    html, row = block(args.lines, args.block_rows)
    # The cases of a file, the file, and the keys that produce the cases' times.
    scenes = [(cases, text, drive) for cases, text, drive in (
        (CASES[:3], markdown(args.lines, True), functools.partial(fences, prefix="", lists=True)),
        (PLAIN, markdown(args.lines, False), functools.partial(fences, prefix="plain-", lists=False)),
        (CASES[3:6], table(args.table_rows), functools.partial(tables, rows=args.table_rows)),
        (CASES[6:8], chart, functools.partial(mermaids, label=label, below=below)),
        (CASES[8:10], markdown(args.lines, True), functools.partial(images, lines=args.lines)),
        (CASES[10:11], html, functools.partial(blocks, row=row)),
        (CASES[11:], table(args.table_rows, IMAGES["image"][0].strip()),
         functools.partial(table_images, rows=args.table_rows)),
    ) if want & set(cases)]
    times = {side: {case: [] for case in CASES + PLAIN} for side in sides}
    bad = dict.fromkeys(roots, 0)
    load = [os.getloadavg()[0]]
    with tempfile.TemporaryDirectory(prefix="markdown-style-bench-") as tmp:
        path = Path(tmp) / "bench.md"
        for name in ("a.png", "t.png", BLOCK_IMAGE[1]):
            (Path(tmp) / name).write_bytes(run.png(140, 56))
        for i in range(args.runs):
            for _, text, drive in scenes:
                path.write_text(text)
                for side in sides[i % len(sides):] + sides[:i % len(sides)]:
                    cases, stale = one_run(drive, path, side, roots.get(side), want, size, image_preview)
                    for case, ms in cases.items():
                        times[side][case].append(ms)
                    if side in bad:
                        bad[side] += stale
    load.append(os.getloadavg()[0])
    print(f"{args.lines} rows, a table of {args.table_rows} rows, {args.runs} runs per side, {size[0]}x{size[1]}, "
          f"1-minute load {load[0]:.2f} before and {load[1]:.2f} after")
    print(f"image-preview.nvim is {image_preview}")
    if args.base:
        print(f"base is {roots['base']}")
    for case in CASES + PLAIN:
        if case not in want:
            continue
        median = {}
        for side in sides:
            samples = [ms for one in times[side][case] for ms in one]
            median[side] = statistics.median(samples)
            by_run = " ".join(f"{statistics.median(one):.1f}" for one in times[side][case])
            print(f"{case:13} {side:7} {summary(samples)}, by run {by_run}")
        for side in roots:
            added = median[side] - median["conceal"]
            verdict = "within" if added < BUDGET else "over"
            print(f"{case:13} {side} adds {added:.1f} ms to the median of conceal, {verdict} the {BUDGET:.1f} ms budget")
        if args.base:
            print(f"{case:13} the median of plugin minus the median of base: {median['plugin'] - median['base']:+.1f} ms")
    for side, stale in bad.items():
        print(f"flushes with {side} that failed an audit: {stale}")


if __name__ == "__main__":
    main()
