#!/usr/bin/env python3
"""Run the scenarios under tests/scenarios against nvim.

    python3 tests/run.py [--show] [scenario...]

--show prints the grid after each step, with its runs.

Standard library only. docs/design.md (自動のテスト) describes the scenarios,
the audits, and the probes. The msgpack codec and the nvim driver come from
neovim-gui's tools/golden/golden.py.
"""

import concurrent.futures
import os
import select
import struct
import subprocess
import sys
import tempfile
import time
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCENARIOS = ROOT / "tests" / "scenarios"
NVIM = os.environ.get("NVIM_BIN", "nvim")
NVIM_ARGS = ["--embed", "--clean", "-n", "-i", "NONE"]
GUI_ATTRIBUTES = {"neovim_gui_scale": "1"}

# A step is over once nvim has answered the step's request and then writes
# nothing for QUIET seconds.
QUIET = 0.2
TIMEOUT = 10.0


class Fail(Exception):
    pass


class Timeout(Fail):
    pass


# ---------------------------------------------------------------- msgpack


class Incomplete(Exception):
    pass


def pack(obj):
    if obj is None:
        return b"\xc0"
    if obj is True:
        return b"\xc3"
    if obj is False:
        return b"\xc2"
    if isinstance(obj, int):
        if 0 <= obj < 0x80:
            return bytes([obj])
        if -32 <= obj < 0:
            return struct.pack(">b", obj)
        if obj >= 0:
            for tag, fmt, limit in ((0xCC, ">B", 1 << 8), (0xCD, ">H", 1 << 16), (0xCE, ">I", 1 << 32), (0xCF, ">Q", 1 << 64)):
                if obj < limit:
                    return bytes([tag]) + struct.pack(fmt, obj)
        for tag, fmt, limit in ((0xD0, ">b", 1 << 7), (0xD1, ">h", 1 << 15), (0xD2, ">i", 1 << 31), (0xD3, ">q", 1 << 63)):
            if -limit <= obj:
                return bytes([tag]) + struct.pack(fmt, obj)
        raise ValueError(f"integer out of range: {obj}")
    if isinstance(obj, float):
        return b"\xcb" + struct.pack(">d", obj)
    if isinstance(obj, str):
        data = obj.encode("utf-8")
        n = len(data)
        if n < 32:
            return bytes([0xA0 | n]) + data
        return _sized(n, 0xD9, 0xDA, 0xDB) + data
    if isinstance(obj, (list, tuple)):
        n = len(obj)
        head = bytes([0x90 | n]) if n < 16 else _sized(n, None, 0xDC, 0xDD)
        return head + b"".join(pack(x) for x in obj)
    if isinstance(obj, dict):
        n = len(obj)
        head = bytes([0x80 | n]) if n < 16 else _sized(n, None, 0xDE, 0xDF)
        return head + b"".join(pack(k) + pack(v) for k, v in obj.items())
    raise TypeError(f"cannot pack {type(obj).__name__}")


def _sized(n, tag8, tag16, tag32):
    if tag8 is not None and n < 1 << 8:
        return bytes([tag8, n])
    if n < 1 << 16:
        return bytes([tag16]) + struct.pack(">H", n)
    return bytes([tag32]) + struct.pack(">I", n)


_FIXED = {
    0xCA: ">f", 0xCB: ">d",
    0xCC: ">B", 0xCD: ">H", 0xCE: ">I", 0xCF: ">Q",
    0xD0: ">b", 0xD1: ">h", 0xD2: ">i", 0xD3: ">q",
}
_LENGTH = {0xC4: ">B", 0xC5: ">H", 0xC6: ">I", 0xC7: ">B", 0xC8: ">H", 0xC9: ">I",
           0xD9: ">B", 0xDA: ">H", 0xDB: ">I", 0xDC: ">H", 0xDD: ">I", 0xDE: ">H", 0xDF: ">I"}
_FIXEXT = {0xD4: 1, 0xD5: 2, 0xD6: 4, 0xD7: 8, 0xD8: 16}


def _take(buf, pos, n):
    if pos + n > len(buf):
        raise Incomplete
    return bytes(buf[pos:pos + n]), pos + n


def _struct(buf, pos, fmt):
    raw, pos = _take(buf, pos, struct.calcsize(fmt))
    return struct.unpack(fmt, raw)[0], pos


def unpack(buf, pos=0):
    """Decode one object at buf[pos:]. Returns (object, end). Raises Incomplete."""
    tag, pos = _struct(buf, pos, ">B")
    if tag <= 0x7F:
        return tag, pos
    if tag >= 0xE0:
        return tag - 0x100, pos
    if tag <= 0x8F:
        return _map(buf, pos, tag & 0x0F)
    if tag <= 0x9F:
        return _array(buf, pos, tag & 0x0F)
    if tag <= 0xBF:
        return _text(buf, pos, tag & 0x1F)
    if tag == 0xC0:
        return None, pos
    if tag == 0xC2:
        return False, pos
    if tag == 0xC3:
        return True, pos
    if tag in _FIXED:
        return _struct(buf, pos, _FIXED[tag])
    if tag in _FIXEXT:
        _, pos = _struct(buf, pos, ">b")
        return _take(buf, pos, _FIXEXT[tag])
    if tag in _LENGTH:
        n, pos = _struct(buf, pos, _LENGTH[tag])
        if tag <= 0xC6:
            return _take(buf, pos, n)
        if tag <= 0xC9:
            _, pos = _struct(buf, pos, ">b")
            return _take(buf, pos, n)
        if tag <= 0xDB:
            return _text(buf, pos, n)
        if tag <= 0xDD:
            return _array(buf, pos, n)
        return _map(buf, pos, n)
    raise Fail(f"invalid msgpack byte 0x{tag:02x}")


def _text(buf, pos, n):
    raw, pos = _take(buf, pos, n)
    return raw.decode("utf-8", "surrogateescape"), pos


def _array(buf, pos, n):
    out = []
    for _ in range(n):
        item, pos = unpack(buf, pos)
        out.append(item)
    return out, pos


def _map(buf, pos, n):
    out = {}
    for _ in range(n):
        key, pos = unpack(buf, pos)
        value, pos = unpack(buf, pos)
        out[key] = value
    return out, pos


# ---------------------------------------------------------------- nvim


class Nvim:
    """One nvim --embed process, started with --clean -n -i NONE and always stopped on exit.

    root is the checkout whose plugin nvim can load."""

    def __init__(self, root=ROOT):
        self.tmp = tempfile.TemporaryDirectory(prefix="markdown-style-")
        self.dir = Path(self.tmp.name)
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(self.dir),
            "TMPDIR": str(self.dir),
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "NVIM_LOG_FILE": str(self.dir / "nvim.log"),
            "MARKDOWN_STYLE_ROOT": str(root),
        }
        for name in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"):
            env[name] = str(self.dir / name.lower())
        self.stderr = open(self.dir / "stderr", "w+b")
        cmd = "lua vim.opt.rtp:prepend(vim.env.MARKDOWN_STYLE_ROOT) vim.opt.shortmess:append('I')"
        self.proc = subprocess.Popen([NVIM, *NVIM_ARGS, "--cmd", cmd],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=self.stderr, cwd=self.dir, env=env, bufsize=0)
        self.fd = self.proc.stdout.fileno()
        self.data = bytearray()
        self.parsed = 0
        self.msgs = []
        self.last_read = time.monotonic()
        self.next_id = 1

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def close(self):
        if self.proc.poll() is None:
            try:
                self.notify("nvim_command", "qa!")
                self.proc.wait(timeout=5)
            except (Fail, OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait()
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.stderr.close()
        self.tmp.cleanup()

    def _send(self, msg):
        try:
            self.proc.stdin.write(pack(msg))
        except BrokenPipeError:
            raise Fail(f"nvim exited: {self._stderr()}")

    def request(self, method, *params):
        msgid = self.next_id
        self.next_id += 1
        self._send([0, msgid, method, list(params)])
        return msgid

    def notify(self, method, *params):
        self._send([2, method, list(params)])

    def _stderr(self):
        self.stderr.seek(0)
        return self.stderr.read().decode("utf-8", "replace").strip() or "(no stderr)"

    def _read(self, timeout):
        """Read what nvim wrote within timeout seconds. Returns False on timeout."""
        ready, _, _ = select.select([self.fd], [], [], max(0.0, timeout))
        if not ready:
            return False
        chunk = os.read(self.fd, 1 << 16)
        if not chunk:
            raise Fail(f"nvim exited: {self._stderr()}")
        self.data += chunk
        self.last_read = time.monotonic()
        while True:
            try:
                obj, end = unpack(self.data, self.parsed)
            except Incomplete:
                return True
            self.msgs.append(obj)
            self.parsed = end

    def wait_response(self, msgid):
        """The result of request msgid, waiting up to TIMEOUT."""
        deadline = time.monotonic() + TIMEOUT
        first = 0
        while True:
            for m in self.msgs[first:]:
                if m[0] == 1 and m[1] == msgid:
                    if m[2] is not None:
                        raise Fail(f"nvim returned an error: {m[2]}")
                    return m[3]
            first = len(self.msgs)
            if time.monotonic() >= deadline:
                raise Timeout(f"no response to request {msgid} within {TIMEOUT}s")
            self._read(deadline - time.monotonic())

    def wait_quiet(self, msgid):
        """The result of request msgid, after nvim then writes nothing for QUIET seconds."""
        result = self.wait_response(msgid)
        deadline = time.monotonic() + TIMEOUT
        while True:
            quiet_at = self.last_read + QUIET
            now = time.monotonic()
            if now >= quiet_at and self.parsed == len(self.data):
                return result
            if now >= deadline:
                raise Timeout(f"nvim did not go quiet within {TIMEOUT}s")
            self._read(min(quiet_at, deadline) - now if now < quiet_at else 0.05)

    def call(self, method, *params):
        return self.wait_quiet(self.request(method, *params))


# ---------------------------------------------------------------- the grid


ENLARGE, SHRINK, PAD = "enlarge", "shrink", "pad"
SCALE_PREFIX = "NeovimGuiScale"


def mark_of(info):
    """The mark that the hl_attr_define info gives, as the GUI reads it (spec.md R9.1).

    Returns (ENLARGE, percent), (SHRINK, percent), (PAD, None), or None."""
    pad = False
    for item in info:
        name = item.get("hi_name", "")
        if not name.startswith(SCALE_PREFIX):
            continue
        digits = name[len(SCALE_PREFIX):]
        if len(digits) == 3 and digits.isdigit():
            percent = int(digits)
            if 101 <= percent <= 200:
                return (ENLARGE, percent)
            if 50 <= percent <= 99:
                return (SHRINK, percent)
        elif digits == "Pad":
            pad = True
    return (PAD, None) if pad else None


class Run:
    def __init__(self, row, start, end, percent, chars, reserved):
        self.row, self.start, self.end, self.percent = row, start, end, percent
        self.chars = chars  # [(col, text, width)]
        self.reserved = reserved  # the reserved row, or None

    def text(self):
        return "".join(text for _, text, _ in self.chars)


class Screen:
    """Applies the redraw events of one grid and audits each flush."""

    def __init__(self):
        self.cols = self.rows = 0
        self.cells = []
        self.cursor = (0, 0)
        self.mode = None
        self.rgb = {0: {}}
        self.marks = {0: None}
        self.separators = set()

    def apply(self, name, args):
        handler = getattr(self, "on_" + name, None)
        if handler is not None:
            handler(*args)

    def on_grid_resize(self, grid, width, height):
        self.cells = [
            [self.cells[r][c] if r < self.rows and c < self.cols else (" ", 0) for c in range(width)]
            for r in range(height)
        ]
        self.cols, self.rows = width, height

    def on_grid_clear(self, grid):
        self.cells = [[(" ", 0)] * self.cols for _ in range(self.rows)]

    def on_grid_line(self, grid, row, col, cells, wrap=None):
        hl = 0
        line = self.cells[row]
        for cell in cells:
            text = cell[0]
            if len(cell) > 1:
                hl = cell[1]
            for _ in range(cell[2] if len(cell) > 2 else 1):
                line[col] = (text, hl)
                col += 1

    def on_grid_scroll(self, grid, top, bot, left, right, rows, cols):
        if rows > 0:
            order = range(top, bot - rows)
        else:
            order = range(bot - 1, top - rows - 1, -1)
        for r in order:
            self.cells[r][left:right] = self.cells[r + rows][left:right]

    def on_grid_cursor_goto(self, grid, row, col):
        self.cursor = (row, col)

    def on_hl_attr_define(self, hl_id, rgb_attr, cterm_attr, info):
        self.rgb[hl_id] = rgb_attr
        self.marks[hl_id] = mark_of(info)
        if any(item.get("ui_name") == "WinSeparator" for item in info):
            self.separators.add(hl_id)
        else:
            self.separators.discard(hl_id)

    def on_mode_change(self, mode, mode_idx):
        self.mode = mode

    # The cell rules of spec.md 拡大の並び, written apart from neovim-gui's crates/core.

    def mark(self, r, c):
        return self.marks.get(self.cells[r][c][1])

    def is_pad(self, r, c):
        m = self.mark(r, c)
        return m is not None and m[0] == PAD and self.cells[r][c][0] == " "

    def unmarked(self, r, c):
        m = self.mark(r, c)
        return m is None or m[0] == SHRINK

    def enlarged_char(self, r, c):
        text, hl = self.cells[r][c]
        m = self.mark(r, c)
        if m is None or m[0] != ENLARGE or text == "":
            return False
        if r > 0 and not (self.is_pad(r - 1, c) or self.unmarked(r - 1, c)):
            return False
        repeats_below = r + 1 < self.rows and self.cells[r + 1][c] == (text, hl)
        return text == " " or not repeats_below

    def runs(self):
        taken = set()
        found = []
        for r in range(self.rows):
            c = 0
            while c < self.cols:
                if (r, c) in taken or not self.enlarged_char(r, c):
                    c += 1
                    continue
                percent = self.mark(r, c)[1]
                start, chars = c, []
                while c < self.cols:
                    if self.enlarged_char(r, c) and self.mark(r, c)[1] == percent:
                        wide = c + 1 < self.cols and self.cells[r][c + 1][0] == ""
                        chars.append((c, self.cells[r][c][0], 2 if wide else 1))
                        c += 2 if wide else 1
                    elif self.is_pad(r, c):
                        c += 1
                    else:
                        break
                if all(text == " " for _, text, _ in chars):
                    continue
                reserved = None
                if r > 0:
                    above = r - 1
                    span = range(start, c)
                    if all((above, x) not in taken and (self.is_pad(above, x) or self.unmarked(above, x)) for x in span) \
                            and any(self.is_pad(above, x) for x in range(self.cols)):
                        reserved = above
                        taken.update((above, x) for x in span)
                taken.update((r, x) for x in range(start, c))
                found.append(Run(r, start, c, percent, chars, reserved))
        return found

    def audit(self):
        """The failed audits of docs/design.md (自動のテスト) on the grid as it is."""
        errors = []
        runs = self.runs()
        for run in runs:
            where = f"run at row {run.row} col {run.start} ({run.percent}%, {run.text()!r})"
            if run.reserved is None and run.row > 0:
                errors.append(f"1: {where} has no reserved row")
            width = 0
            for col, text, w in run.chars:
                want = run.start + (run.percent * width + 50) // 100
                if col != want:
                    errors.append(f"2: {where}: {text!r} at col {col}, want {want}")
                    break
                width += w
            if run.start > 0 and self.is_pad(run.row, run.start - 1):
                errors.append(f"3: {where} starts right of a pad cell")
        if self.mode == "normal":
            r, c = self.cursor
            seps = [x for x in range(self.cols) if self.cells[r][x][1] in self.separators]
            left = max((x + 1 for x in seps if x < c), default=0)
            right = min((x for x in seps if x > c), default=self.cols)
            if self.is_pad(r, c) or any(run.reserved == r and run.start < right and left < run.end for run in runs):
                errors.append(f"4: the cursor at {r},{c} is on a pad cell or a reserved row")
        for r in range(self.rows):
            for c in range(self.cols):
                m = self.mark(r, c)
                if m is not None and m[0] == SHRINK:
                    if (c > 0 and self.is_pad(r, c - 1)) or (c + 1 < self.cols and self.is_pad(r, c + 1)):
                        errors.append(f"5: the shrunk cell at {r},{c} has a pad cell beside it")
        return errors

    def row_text(self, r):
        return "".join(text for text, _ in self.cells[r]).rstrip()

    def tail(self):
        """The last rows that hold text: a prompt that waits for a key is there."""
        rows = [text for r in range(self.rows) if (text := self.row_text(r))]
        return [f"  |{text}" for text in rows[-6:]]


# ---------------------------------------------------------------- probes


def check_probe(probe, screen, nv):
    errors = []
    row = probe.get("row")
    runs = screen.runs()
    on_row = [run for run in runs if row is None or run.row == row]
    if "percent" in probe:
        percent = probe["percent"]
        if percent > 100:
            match = [run for run in on_row if run.percent == percent]
            texts = [run.text() for run in match]
            if "text" in probe and probe["text"] not in texts:
                errors.append(f"row {row}: no {percent}% run {probe['text']!r}; runs {[(r.percent, r.text()) for r in on_row]}")
            elif not match:
                errors.append(f"row {row}: no {percent}% run")
            if "reserved" in probe and match and (match[0].reserved is not None) != probe["reserved"]:
                errors.append(f"row {row}: reserved row {match[0].reserved}, probe {probe['reserved']}")
        else:
            text = "".join(t for c, (t, _) in enumerate(screen.cells[row]) if screen.mark(row, c) == (SHRINK, percent))
            if text != probe.get("text", text) or not text:
                errors.append(f"row {row}: {percent}% cells {text!r}, probe {probe.get('text')!r}")
    if "runs" in probe and len(on_row) != probe["runs"]:
        errors.append(f"{'row ' + str(row) if row is not None else 'grid'}: {len(on_row)} runs, probe {probe['runs']}: "
                      f"{[(r.row, r.percent, r.text()) for r in on_row]}")
    if "pads" in probe:
        rows = [row] if row is not None else range(screen.rows)
        n = sum(screen.is_pad(r, c) for r in rows for c in range(screen.cols))
        if n != probe["pads"]:
            errors.append(f"{'row ' + str(row) if row is not None else 'grid'}: {n} pad cells, probe {probe['pads']}")
    if "marked" in probe:
        rows = [row] if row is not None else range(screen.rows)
        n = sum(screen.mark(r, c) is not None for r in rows for c in range(screen.cols))
        if n != probe["marked"]:
            errors.append(f"{'row ' + str(row) if row is not None else 'grid'}: {n} marked cells, probe {probe['marked']}")
    if "screen" in probe and screen.row_text(row) != probe["screen"]:
        errors.append(f"row {row}: screen {screen.row_text(row)!r}, probe {probe['screen']!r}")
    if "cursor" in probe and list(screen.cursor) != probe["cursor"]:
        errors.append(f"cursor {list(screen.cursor)}, probe {probe['cursor']}")
    if "cell" in probe:
        r, c = probe["cell"]
        attrs = screen.rgb.get(screen.cells[r][c][1], {})
        if "bold" in probe and bool(attrs.get("bold")) != probe["bold"]:
            errors.append(f"cell {r},{c} {screen.cells[r][c][0]!r}: bold {bool(attrs.get('bold'))}, probe {probe['bold']}")
        if "fg" in probe:
            want = nv.call("nvim_get_hl", 0, {"name": probe["fg"], "link": False}).get("fg")
            if attrs.get("foreground") != want:
                errors.append(f"cell {r},{c} {screen.cells[r][c][0]!r}: fg {attrs.get('foreground')}, {probe['fg']} {want}")
    if "lua" in probe:
        got = nv.call("nvim_exec_lua", probe["lua"], [])
        if got != probe["equals"]:
            errors.append(f"lua {probe['lua']!r}: {got!r}, probe {probe['equals']!r}")
    return errors


# ---------------------------------------------------------------- scenarios


# What the driver reads after each step: v:errmsg, which it empties, each markdown buffer whose tree
# differs from a parse of its text from scratch, with the first node that differs, and the grid
# rows [top, bottom) of the current window.
AFTER_STEP = """
local function dump(node, out)
  local row, col, end_row, end_col = node:range()
  out[#out + 1] = ("%s %d:%d-%d:%d"):format(node:type(), row, col, end_row, end_col)
  for child in node:iter_children() do
    dump(child, out)
  end
  return out
end
local trees = {}
for _, buf in ipairs(vim.api.nvim_list_bufs()) do
  local parser = vim.bo[buf].filetype == "markdown" and vim.treesitter.get_parser(buf, "markdown", { error = false })
  if parser then
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\\n") .. "\\n"
    local have = dump(parser:parse()[1]:root(), {})
    local want = dump(vim.treesitter.get_string_parser(text, "markdown"):parse()[1]:root(), {})
    for i = 1, math.max(#have, #want) do
      if have[i] ~= want[i] then
        trees[#trees + 1] = ("buffer %d has %s where its text parses to %s"):format(buf, have[i] or "no node", want[i] or "no node")
        break
      end
    end
  end
end
local errmsg = vim.v.errmsg
vim.v.errmsg = ""
local win = vim.api.nvim_get_current_win()
local top = vim.fn.win_screenpos(win)[1] - 1
return { errmsg = errmsg, trees = trees, window = { top, top + vim.api.nvim_win_get_height(win) } }
"""


STEP_REQUESTS = {
    "input": lambda keys: ("nvim_input", [keys]),
    "command": lambda command: ("nvim_command", [command]),
    "lua": lambda code: ("nvim_exec_lua", [code, []]),
    "resize": lambda size: ("nvim_ui_try_resize", list(size)),
}


def step_request(step):
    kind = next(iter(step), None)
    if len(step) != 1 or kind not in STEP_REQUESTS:
        raise Fail(f"a step needs exactly one of {', '.join(STEP_REQUESTS)}: {step}")
    return STEP_REQUESTS[kind](step[kind])


def show(step, screen):
    marks = {ENLARGE: "^", SHRINK: "v", PAD: "_"}
    lines = [f"-- step {step}, mode {screen.mode}, cursor {list(screen.cursor)}"]
    for r in range(screen.rows):
        text = "".join(t for t, _ in screen.cells[r])
        kinds = "".join(marks[m[0]] if (m := screen.mark(r, c)) else " " for c in range(screen.cols))
        lines.append(f"{r:2}|{text}|")
        if kinds.strip():
            lines.append(f"  |{kinds}|")
    lines += [f"  run row {run.row} col {run.start}-{run.end} {run.percent}% reserved {run.reserved} {run.text()!r}"
              for run in screen.runs()]
    return "\n".join(lines)


def run_scenario(path, shown=None):
    """Run one scenario. Returns (number of flushes, [errors])."""
    sc = tomllib.loads(path.read_text())
    cols, rows = sc["size"]
    steps = [step_request(s) for s in sc.get("step", [])]
    probes = sc.get("probe", [])
    errors = []
    screen = Screen()
    flushes = 0
    with Nvim() as nv:
        consumed = 0

        def replay(step):
            nonlocal consumed, flushes
            for msg in nv.msgs[consumed:]:
                if msg[0] != 2 or msg[1] != "redraw":
                    continue
                for name, *calls in msg[2]:
                    for args in calls:
                        screen.apply(name, args)
                        if name == "flush":
                            flushes += 1
                            errors.extend(f"step {step} flush {flushes}: audit {e}" for e in screen.audit())
            consumed = len(nv.msgs)

        def check(step):
            if shown is not None:
                shown.append(show(step, screen))
            state = nv.call("nvim_exec_lua", AFTER_STEP, [])
            if state["errmsg"]:
                errors.append(f"step {step}: nvim error: {state['errmsg']}")
            errors.extend(f"step {step}: audit tree: {e}" for e in state["trees"])
            top, bottom = state["window"]
            if not screen.mode.startswith("cmdline") and not top <= screen.cursor[0] < bottom:
                errors.append(f"step {step}: audit window: the cursor is on grid row {screen.cursor[0]}, outside the window's rows {top} to {bottom - 1}")
            for i, probe in enumerate(probes):
                if probe["step"] == step:
                    errors.extend(f"step {step} probe {i}: {e}" for e in check_probe(probe, screen, nv))
                    replay(step)

        md = nv.dir / "test.md"
        md.write_text(sc["file"])
        step = 0
        try:
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {},
                                        sc.get("attributes", GUI_ATTRIBUTES)))
            nv.call("nvim_ui_attach", cols, rows, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            if "before" in sc:
                nv.call("nvim_exec_lua", sc["before"], [])
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            nv.call("nvim_command", f"edit {md}")
            replay(0)
            check(0)
            for step, (method, params) in enumerate(steps, 1):
                nv.call(method, *params)
                replay(step)
                check(step)
        except Timeout as e:
            replay(step)
            errors.append(f"step {step}: {e}. The grid ends with:")
            errors.extend(screen.tail())
        except Fail as e:
            errors.append(f"step {step}: {e}")
        errors.extend(f"nvim wrote to stderr: {line}" for line in nv._stderr().splitlines() if line != "(no stderr)")
    return flushes, errors


def main():
    args = sys.argv[1:]
    shown = [] if "--show" in args else None
    names = [a for a in args if a != "--show"] or sorted(p.stem for p in SCENARIOS.glob("*.toml"))
    paths = [SCENARIOS / f"{name}.toml" for name in names]
    missing = [p.name for p in paths if not p.is_file()]
    if missing:
        sys.exit(f"no scenario {', '.join(missing)}")
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for path, (flushes, errors) in zip(paths, pool.map(lambda p: run_scenario(p, shown), paths)):
            if errors:
                failed += 1
                print(f"FAIL {path.stem}")
                for e in errors[:20]:
                    print(f"  {e if len(e) < 400 else e[:400] + ' ...'}")
                if len(errors) > 20:
                    print(f"  ... {len(errors) - 20} more")
            else:
                print(f"ok   {path.stem} ({flushes} flushes)")
    if shown:
        print("\n".join(shown))
    print(f"{len(paths) - failed} of {len(paths)} scenarios passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
