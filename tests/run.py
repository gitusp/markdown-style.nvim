#!/usr/bin/env python3
"""Run the scenarios under tests/scenarios against nvim, with a fake GUI attached.

    python3 tests/run.py [--show] [scenario...]

--show prints the grid after each step, with its runs and its images.

nvim loads image-preview.nvim from the checkout that $IMAGE_PREVIEW_NVIM names, as it is, or
else from tests/deps/image-preview.nvim at IMAGE_PREVIEW_COMMIT, which the run clones and checks
out when it has to.

Standard library only. docs/design.md (自動のテスト) describes the scenarios,
the audits, and the probes. The msgpack codec and the nvim driver come from
neovim-gui's tools/golden/golden.py, and the fake GUI, the image audits, and the
HTTP server from image-preview.nvim's tests/run.py.
"""

import concurrent.futures
import functools
import http.server
import math
import os
import select
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCENARIOS = ROOT / "tests" / "scenarios"
NVIM = os.environ.get("NVIM_BIN", "nvim")
NVIM_ARGS = ["--embed", "--clean", "-n", "-i", "NONE"]
GUI_ATTRIBUTES = {
    "neovim_gui_scale": "2",
    "neovim_gui_image": "1",
    "neovim_gui_cell_width": "7",
    "neovim_gui_cell_height": "14",
}
IMAGE_GROUP = "NeovimGuiImage"
# The groups of the rows under a window's last row.
WINDOW_ENDS = {"StatusLine", "StatusLineNC", "StatusLineTerm", "StatusLineTermNC", "MsgArea"}
LIMIT = 112 * 112

# The image-preview.nvim that the scenarios load when $IMAGE_PREVIEW_NVIM is not set. The commit is
# a sha or a prefix of one.
IMAGE_PREVIEW_URL = "https://github.com/gitusp/image-preview.nvim.git"
IMAGE_PREVIEW_COMMIT = "abd06ea"
IMAGE_PREVIEW_DEP = ROOT / "tests" / "deps" / "image-preview.nvim"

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

    root is the checkout whose plugin nvim can load, and image_preview the checkout of
    image-preview.nvim that it can load, or None. on_message, when given, is called with each
    message from nvim, in order, as soon as it is read."""

    def __init__(self, root=ROOT, image_preview=None, on_message=None):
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
        # The last prepend comes first: this checkout stays ahead of image-preview.nvim's.
        rtp = "vim.opt.rtp:prepend(vim.env.MARKDOWN_STYLE_ROOT)"
        if image_preview is not None:
            env["IMAGE_PREVIEW_ROOT"] = str(image_preview)
            rtp = "vim.opt.rtp:prepend(vim.env.IMAGE_PREVIEW_ROOT) " + rtp
        self.on_message = on_message
        self.stderr = open(self.dir / "stderr", "w+b")
        cmd = f"lua {rtp} vim.opt.shortmess:append('I')"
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
            if self.on_message is not None:
                self.on_message(obj)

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


def checkout_image_preview():
    """The checkout of image-preview.nvim that nvim loads: $IMAGE_PREVIEW_NVIM as it is, or else
    IMAGE_PREVIEW_DEP at IMAGE_PREVIEW_COMMIT, cloned or checked out first when it is not. Exits
    when git fails."""
    if os.environ.get("IMAGE_PREVIEW_NVIM"):
        path = Path(os.environ["IMAGE_PREVIEW_NVIM"]).resolve()
    else:
        path = IMAGE_PREVIEW_DEP

        def git(*args):
            try:
                done = subprocess.run(["git", *args], capture_output=True, text=True)
            except OSError as e:
                sys.exit(f"cannot run git for image-preview.nvim: {e}")
            if done.returncode:
                sys.exit(f"git {' '.join(args)} failed: {done.stderr.strip()}")
            return done.stdout.strip()

        if not path.is_dir():
            git("clone", "--quiet", IMAGE_PREVIEW_URL, str(path))
        if not git("-C", str(path), "rev-parse", "HEAD").startswith(IMAGE_PREVIEW_COMMIT):
            git("-C", str(path), "fetch", "--quiet", "origin")
            git("-C", str(path), "switch", "--quiet", "--detach", IMAGE_PREVIEW_COMMIT)
    if not (path / "lua" / "image_preview").is_dir():
        sys.exit(f"{path} is not a checkout of image-preview.nvim: it has no lua/image_preview")
    return path


# ---------------------------------------------------------------- image files


def png(width, height, dpi=None):
    """A PNG of one color, width × height pixels, with a pHYs chunk for dpi when given."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    raw = (b"\x00" + b"\x30\x80\xc0" * width) * height
    phys = b""
    if dpi is not None:
        ppm = round(dpi / 0.0254)
        phys = chunk(b"pHYs", struct.pack(">IIB", ppm, ppm, 1))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + phys + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def natural_size(path):
    """The natural size in points of a PNG, as the GUI computes it: pixels × 72 / DPI, where the DPI
    is the horizontal one, and 72 without one. ImageIO rounds the DPI of pHYs to a whole number:
    sips reads 4000 pixels per meter as 102 DPI. Returns (width, height) or an error string."""
    try:
        data = Path(path).read_bytes()
    except OSError as e:
        return f"cannot read the file: {e.strerror}"
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        return "the file is not an image that the fake GUI reads"
    width, height = struct.unpack(">II", data[16:24])
    dpi = 72.0
    pos = 8
    while pos + 8 <= len(data):
        n, kind = struct.unpack(">I4s", data[pos:pos + 8])
        if kind == b"pHYs" and n == 9:
            ppx, _, unit = struct.unpack(">IIB", data[pos + 8:pos + 17])
            if unit == 1 and round(ppx * 0.0254) > 0:
                dpi = float(round(ppx * 0.0254))
        pos += 12 + n
    return (width * 72.0 / dpi, height * 72.0 / dpi)


def fill(text, directory, server):
    """The text with {dir} and {server} replaced by nvim's working directory and the server's URL.
    A list is filled item by item, and any other value comes back as it is."""
    if isinstance(text, list):
        return [fill(item, directory, server) for item in text]
    if not isinstance(text, str):
        return text
    return text.replace("{dir}", str(directory)).replace("{server}", server)


def write_files(directory, files, server):
    for name, spec in files.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(spec, str):
            path.write_text(fill(spec, directory, server))
        elif "png" in spec:
            path.write_bytes(png(*spec["png"], spec.get("dpi")))
        elif spec.get("delete"):
            path.unlink(missing_ok=True)
        else:
            raise Fail(f"a file needs a string, png, or delete: {name}")


class Server:
    """An HTTP server on 127.0.0.1 for the files under a directory. It keeps the paths it was asked
    for."""

    def __init__(self, directory, stall=False):
        directory.mkdir(parents=True, exist_ok=True)
        self.requests = []
        self.peak = 0
        self.serve = threading.Event()
        if not stall:
            self.serve.set()
        server = self
        lock = threading.Lock()
        in_flight = 0

        class Quiet(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                nonlocal in_flight
                with lock:
                    server.requests.append(self.path)
                    in_flight += 1
                    server.peak = max(server.peak, in_flight)
                try:
                    server.serve.wait()
                    super().do_GET()
                except ConnectionError:
                    pass
                finally:
                    with lock:
                        in_flight -= 1

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(directory)))
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.serve.set()
        self.httpd.shutdown()
        self.httpd.server_close()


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


def decode(text):
    """The (id, r, c, C) of an image cell's string, or None when it breaks the rules."""
    if len(text) != 9 or text[0] != " ":
        return None
    digits = [ord(ch) - 0x300 for ch in text[1:]]
    if any(not 0 <= d < 112 for d in digits):
        return None
    return tuple(digits[i] * 112 + digits[i + 1] for i in (0, 2, 4, 6))


class Run:
    def __init__(self, row, start, end, percent, chars, reserved):
        self.row, self.start, self.end, self.percent = row, start, end, percent
        self.chars = chars  # [(col, text, width)]
        self.reserved = reserved  # the reserved row, the row below, or None

    def text(self):
        return "".join(text for _, text, _ in self.chars)


class Screen:
    """Applies the redraw events of one grid and audits each flush.

    A hl can have a scale mark and the image mark at once: each is read from its own items of the
    hl's info."""

    def __init__(self):
        self.cols = self.rows = 0
        self.cells = []
        self.cursor = (0, 0)
        self.mode = None
        self.rgb = {0: {}}
        self.marks = {0: None}
        self.image_hl = set()
        self.separators = set()
        self.nontext = set()
        self.ends = set()  # the hls of the rows that end a window: its statusline, the cmdline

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
        if any(item.get("hi_name") == IMAGE_GROUP for item in info):
            self.image_hl.add(hl_id)
        else:
            self.image_hl.discard(hl_id)
        if any(item.get("ui_name") == "WinSeparator" for item in info):
            self.separators.add(hl_id)
        else:
            self.separators.discard(hl_id)
        if any(item.get("ui_name") == "NonText" for item in info):
            self.nontext.add(hl_id)
        else:
            self.nontext.discard(hl_id)
        if any(item.get("ui_name") in WINDOW_ENDS for item in info):
            self.ends.add(hl_id)
        else:
            self.ends.discard(hl_id)

    def on_mode_change(self, mode, mode_idx):
        self.mode = mode

    # The cell rules of spec.md 拡大の並び, version 2 of the scale contract, written apart from
    # neovim-gui's crates/core: a run's reserved row is the row below it.

    def mark(self, r, c):
        return self.marks.get(self.cells[r][c][1])

    def is_pad(self, r, c):
        m = self.mark(r, c)
        return m is not None and m[0] == PAD and self.cells[r][c][0] == " "

    def unmarked(self, r, c):
        m = self.mark(r, c)
        return m is None or m[0] == SHRINK

    def enlarged_char(self, r, c):
        m = self.mark(r, c)
        if m is None or m[0] != ENLARGE or self.cells[r][c][0] == "":
            return False
        return r + 1 == self.rows or self.is_pad(r + 1, c) or self.unmarked(r + 1, c)

    def runs(self):
        """The runs, found from the grid's last row up, as the row below a run is its reserved
        row."""
        taken = set()
        found = []
        for r in reversed(range(self.rows)):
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
                if r + 1 < self.rows:
                    below = r + 1
                    span = range(start, c)
                    if all((below, x) not in taken and (self.is_pad(below, x) or self.unmarked(below, x)) for x in span) \
                            and any(self.is_pad(below, x) for x in range(self.cols)):
                        reserved = below
                        taken.update((below, x) for x in span)
                taken.update((r, x) for x in range(start, c))
                found.append(Run(r, start, c, percent, chars, reserved))
        return sorted(found, key=lambda run: (run.row, run.start))

    def clipped(self, run):
        """Whether the run has no reserved row because its window ends under it: the GUI draws it
        inside its own row."""
        r = run.row + 1
        return run.reserved is None and (r == self.rows or self.cells[r][run.start][1] in self.ends)

    def after_marker(self, run):
        """nvim's 'smoothscroll' draws its NonText marker over the start of row 0."""
        if run.row != 0:
            return False
        c = run.start - 1
        while c >= 0 and self.is_pad(0, c):
            c -= 1
        return c >= 0 and self.cells[0][c][1] in self.nontext

    @staticmethod
    def misplaced(run, w0):
        def cols(width):
            return (run.percent * width + 50) // 100
        width = w0
        for col, text, w in run.chars:
            want = run.start + cols(width) - cols(w0)
            if col != want:
                return f"{text!r} at col {col}, want {want}"
            width += w
        return None

    def audit(self, runs=None):
        """The failed audits of docs/design.md (自動のテスト) on the grid as it is, whose runs are
        runs."""
        errors = []
        runs = self.runs() if runs is None else runs
        for run in runs:
            where = f"run at row {run.row} col {run.start} ({run.percent}%, {run.text()!r})"
            if run.reserved is None and not self.clipped(run):
                errors.append(f"1: {where} has no reserved row")
            hidden = self.after_marker(run)
            phases = 100 // math.gcd(run.percent, 100) if hidden else 1
            misses = [self.misplaced(run, w0) for w0 in range(phases)]
            if all(misses):
                errors.append(f"2: {where}: {misses[0]}")
            if run.start > 0 and self.is_pad(run.row, run.start - 1) and not hidden:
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

    # The image cells of image-preview.nvim's spec.md, as its tests/run.py reads them.

    def is_image(self, r, c):
        return self.cells[r][c][1] in self.image_hl

    def placements(self):
        """The placements on the grid, by (id, row and col of their cell (0, 0)): C and the rows seen."""
        found = {}
        for y in range(self.rows):
            for x in range(self.cols):
                if self.is_image(y, x) and (d := decode(self.cells[y][x][0])):
                    id, r, c, cols = d
                    p = found.setdefault((id, y - r, x - c), {"cols": set(), "rs": set()})
                    p["cols"].add(cols)
                    p["rs"].add(r)
        return found

    def image_audit(self, held):
        """The failed audits of image-preview.nvim's docs/design.md (自動のテスト) on the grid as it
        is, where held holds the ids that the GUI holds."""
        errors = []
        for y in range(self.rows):
            for x in range(self.cols):
                text = self.cells[y][x][0]
                d = decode(text)
                if not self.is_image(y, x):
                    if d is not None:
                        errors.append(f"3: the cell at {y},{x} holds an image's string with no mark")
                    continue
                if d is None or d[2] >= d[3]:
                    errors.append(f"1: the image cell at {y},{x} holds {text!r}")
                    continue
                if d[0] not in held:
                    errors.append(f"2: the image cell at {y},{x} shows id {d[0]}, which the GUI does not hold")
                if x + 1 < self.cols and self.is_image(y, x + 1) and (n := decode(self.cells[y][x + 1][0])):
                    if (n[0], n[1], n[3]) == (d[0], d[1], d[3]) and n[2] != d[2] + 1:
                        errors.append(f"4: the image cells at {y},{x} and {y},{x + 1} have c {d[2]} and {n[2]}")
        for (id, row, col), p in self.placements().items():
            rs = sorted(p["rs"])
            if rs != list(range(rs[0], rs[-1] + 1)) or len(p["cols"]) != 1:
                errors.append(f"5: the placement of id {id} at {row},{col} shows rows {rs} and widths {sorted(p['cols'])}")
        return errors

    def row_text(self, r):
        return "".join(text for text, _ in self.cells[r]).rstrip()

    def tail(self):
        """The last rows that hold text: a prompt that waits for a key is there."""
        rows = [text for r in range(self.rows) if (text := self.row_text(r))]
        return [f"  |{text}" for text in rows[-6:]]


# ---------------------------------------------------------------- the fake GUI


class Gui:
    """Reads the messages of nvim as neovim-gui does: the image notifications, which it answers as
    image-preview.nvim's tests/run.py does, and the redraw events of one grid. Each flush gets the
    audits of this repository's docs/design.md and those of image-preview.nvim's, and their
    failures go to errors."""

    def __init__(self, hold, errors):
        self.nv = None
        # nvim's working directory as nvim's getcwd() gives it: Nvim.dir with its symlinks resolved, as
        # macOS's /var is. {dir} and the paths of the images are under it.
        self.dir = None
        self.hold = hold
        self.screen = Screen()
        self.held = {}  # id -> path
        self.loading = {}  # id -> path
        self.queue = []  # ids whose replies wait for a release
        self.loads = []  # (id, path)
        self.unloads = []
        self.replies = []  # msgids of the replies
        self.errors = errors
        self.step = 0
        self.flushes = 0

    def message(self, msg):
        if msg[0] != 2:
            return
        if msg[1] == "redraw":
            for name, *calls in msg[2]:
                for args in calls:
                    self.screen.apply(name, args)
                    if name == "flush":
                        self.flushes += 1
                        where = f"step {self.step} flush {self.flushes}: audit"
                        self.errors.extend(f"{where} {e}" for e in self.screen.audit())
                        self.errors.extend(f"{where} image {e}" for e in self.screen.image_audit(self.held))
        elif msg[1] == "neovim_gui_image_load":
            self.load(*msg[2])
        elif msg[1] == "neovim_gui_image_unload":
            self.unload(*msg[2])

    # The image notifications (image-preview.nvim's spec.md 読み込み).

    def load(self, id=None, path=None, *rest):
        if not isinstance(id, int) or not 0 <= id < LIMIT or not isinstance(path, str):
            return
        self.loads.append((id, path))
        if id in self.held or id in self.loading:
            self.reply({"id": id, "error": "the id is in use"})
        elif not os.path.isabs(path):
            self.reply({"id": id, "error": "the path is not absolute"})
        else:
            self.loading[id] = path
            if self.hold:
                self.queue.append(id)
            else:
                self.finish(id)

    def finish(self, id):
        path = self.loading.pop(id, None)
        if path is None:
            return
        size = natural_size(path)
        if isinstance(size, str):
            self.reply({"id": id, "error": size})
        else:
            self.held[id] = path
            self.reply({"id": id, "width": size[0], "height": size[1]})

    def release(self):
        queue, self.queue = self.queue, []
        for id in queue:
            self.finish(id)

    def unload(self, id=None, *rest):
        if not isinstance(id, int) or not 0 <= id < LIMIT:
            return
        self.unloads.append(id)
        self.held.pop(id, None)
        self.loading.pop(id, None)

    def reply(self, data):
        self.replies.append(self.nv.request("nvim_exec_autocmds", "User", {"pattern": "NeovimGuiImage", "data": data}))

    def file_of(self, path):
        try:
            return str(Path(path).resolve().relative_to(self.dir))
        except ValueError:
            return path

    def images(self):
        """The placements as the probe `images` writes them."""
        out = []
        for (id, row, col), p in self.screen.placements().items():
            path = self.held.get(id)
            out.append({"file": self.file_of(path) if path else None, "row": row, "col": col,
                        "cols": min(p["cols"]), "rows": len(p["rs"])})
        return sorted(out, key=lambda i: (i["row"], i["col"]))


# ---------------------------------------------------------------- probes


def check_probe(probe, gui, nv, server):
    screen = gui.screen
    errors = []
    row = probe.get("row")
    rows = [row] if row is not None else range(screen.rows)
    where = f"row {row}" if row is not None else "grid"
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
        errors.append(f"{where}: {len(on_row)} runs, probe {probe['runs']}: {[(r.row, r.percent, r.text()) for r in on_row]}")
    if "pads" in probe:
        n = sum(screen.is_pad(r, c) for r in rows for c in range(screen.cols))
        if n != probe["pads"]:
            errors.append(f"{where}: {n} pad cells, probe {probe['pads']}")
    if "marked" in probe:
        n = sum(screen.mark(r, c) is not None for r in rows for c in range(screen.cols))
        if n != probe["marked"]:
            errors.append(f"{where}: {n} marked cells, probe {probe['marked']}")
    if "image_cells" in probe:
        n = sum(screen.is_image(r, c) for r in rows for c in range(screen.cols))
        if n != probe["image_cells"]:
            errors.append(f"{where}: {n} image cells, probe {probe['image_cells']}")
    if "images" in probe:
        got = gui.images()
        want = sorted(probe["images"], key=lambda i: (i["row"], i["col"]))
        got_cmp = [{k: g[k] for k in w} for g, w in zip(got, want)]
        if len(got) != len(want) or got_cmp != want:
            errors.append(f"images {got}, probe {want}")
    if "held" in probe:
        got = sorted(gui.file_of(p) for p in gui.held.values())
        if got != sorted(probe["held"]):
            errors.append(f"held {got}, probe {sorted(probe['held'])}")
    if "loads" in probe and len(gui.loads) != probe["loads"]:
        errors.append(f"{len(gui.loads)} loads {[(i, gui.file_of(p)) for i, p in gui.loads]}, probe {probe['loads']}")
    if "ids" in probe and [i for i, _ in gui.loads] != probe["ids"]:
        errors.append(f"load ids {[i for i, _ in gui.loads]}, probe {probe['ids']}")
    if "unloads" in probe and sorted(gui.unloads) != sorted(probe["unloads"]):
        errors.append(f"unloads {gui.unloads}, probe {probe['unloads']}")
    if "requests" in probe and sorted(server.requests) != sorted(probe["requests"]):
        errors.append(f"requests {sorted(server.requests)}, probe {sorted(probe['requests'])}")
    if "concurrent" in probe and server.peak != probe["concurrent"]:
        errors.append(f"{server.peak} requests at once, probe {probe['concurrent']}")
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
        got = nv.call("nvim_exec_lua", fill(probe["lua"], gui.dir, server.url), [])
        want = fill(probe["equals"], gui.dir, server.url)
        if got != want:
            errors.append(f"lua {probe['lua']!r}: {got!r}, probe {want!r}")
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


STEP_KINDS = ("input", "command", "lua", "resize", "client_info", "focus", "release", "write", "wait", "requests", "serve")


def run_step(step, nv, gui, server):
    kind = next(iter(step), None)
    if len(step) != 1 or kind not in STEP_KINDS:
        raise Fail(f"a step needs exactly one of {', '.join(STEP_KINDS)}: {step}")
    value = step[kind]
    if isinstance(value, str):
        value = fill(value, gui.dir, server.url)
    if kind == "input":
        nv.call("nvim_input", value)
    elif kind == "command":
        nv.call("nvim_command", value)
    elif kind == "lua":
        nv.call("nvim_exec_lua", value, [])
    elif kind == "resize":
        nv.call("nvim_ui_try_resize", *value)
    elif kind == "client_info":
        nv.call("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {}, value)
    elif kind == "focus":
        nv.call("nvim_ui_set_focus", value)
    elif kind == "release":
        gui.release()
        nv.call("nvim_eval", "0")
    elif kind == "write":
        write_files(gui.dir, value, server.url)
        nv.call("nvim_eval", "0")
    elif kind == "wait":
        deadline = time.monotonic() + TIMEOUT
        while not nv.call("nvim_exec_lua", f"return {value}", []):
            if time.monotonic() >= deadline:
                raise Timeout(f"{value} stayed false for {TIMEOUT}s")
            time.sleep(0.05)
    elif kind == "requests":
        deadline = time.monotonic() + TIMEOUT
        while len(server.requests) < value:
            if time.monotonic() >= deadline:
                raise Timeout(f"the server had {len(server.requests)} requests, not {value}, after {TIMEOUT}s")
            time.sleep(0.05)
        nv.call("nvim_eval", "0")
    elif kind == "serve":
        server.serve.set()
        nv.call("nvim_eval", "0")


def show(name, step, gui):
    screen = gui.screen
    marks = {ENLARGE: "^", SHRINK: "v", PAD: "_"}
    lines = [f"== {name}", f"-- step {step}, mode {screen.mode}, cursor {list(screen.cursor)}"]
    for r in range(screen.rows):
        text = "".join("#" if screen.is_image(r, c) else (t if decode(t) is None else "?") for c, (t, _) in enumerate(screen.cells[r]))
        kinds = "".join(marks[m[0]] if (m := screen.mark(r, c)) else " " for c in range(screen.cols))
        lines.append(f"{r:2}|{text}|")
        if kinds.strip():
            lines.append(f"  |{kinds}|")
    lines += [f"  run row {run.row} col {run.start}-{run.end} {run.percent}% reserved {run.reserved} {run.text()!r}"
              for run in screen.runs()]
    for (id, row, col), p in sorted(screen.placements().items(), key=lambda item: item[0][1:]):
        rs = sorted(p["rs"])
        lines.append(f"  image id {id} row {row} col {col} cols {min(p['cols'])} rows {len(rs)} (r {rs[0]}-{rs[-1]})")
    if gui.held:
        lines.append(f"  held {sorted((id, gui.file_of(p)) for id, p in gui.held.items())}")
    return "\n".join(lines)


def run_scenario(path, image_preview, shown=None):
    """Run one scenario with the image-preview.nvim checkout image_preview. Returns (number of
    flushes, [errors])."""
    sc = tomllib.loads(path.read_text())
    cols, rows = sc["size"]
    steps = sc.get("step", [])
    probes = sc.get("probe", [])
    files = dict(sc.get("files", {}))
    if "file" in sc:
        files["test.md"] = sc["file"]
    open_name = sc.get("open", "test.md" if "file" in sc else None)
    errors = []
    gui = Gui(sc.get("hold", False), errors)
    with Nvim(image_preview=image_preview, on_message=gui.message) as nv:
        gui.nv, gui.dir = nv, nv.dir.resolve()
        server = Server(nv.dir / "www", sc.get("stall", False))

        def check(step):
            if shown is not None:
                shown.append(show(path.stem, step, gui))
            state = nv.call("nvim_exec_lua", AFTER_STEP, [])
            if state["errmsg"]:
                errors.append(f"step {step}: nvim error: {state['errmsg']}")
            errors.extend(f"step {step}: audit tree: {e}" for e in state["trees"])
            # The grid stays on the GUI's screen with no flush after it: an id unloaded since the
            # last flush must not be on it.
            errors.extend(f"step {step}: audit image at the end: {e}" for e in gui.screen.image_audit(gui.held))
            top, bottom = state["window"]
            if not gui.screen.mode.startswith("cmdline") and not top <= gui.screen.cursor[0] < bottom:
                errors.append(f"step {step}: audit window: the cursor is on grid row {gui.screen.cursor[0]}, outside the window's rows {top} to {bottom - 1}")
            for i, probe in enumerate(probes):
                if probe["step"] == step:
                    errors.extend(f"step {step} probe {i}: {e}" for e in check_probe(probe, gui, nv, server))

        step = 0
        try:
            write_files(gui.dir, files, server.url)
            nv.wait_response(nv.request("nvim_set_client_info", "neovim-gui", {}, "msgpack-rpc", {},
                                        sc.get("attributes", GUI_ATTRIBUTES)))
            nv.call("nvim_ui_attach", cols, rows, {"ext_linegrid": True, "ext_hlstate": True, "rgb": True})
            if "before" in sc:
                nv.call("nvim_exec_lua", sc["before"], [])
            nv.call("nvim_exec_lua", "require('image_preview').setup()", [])
            nv.call("nvim_exec_lua", "require('markdown_style').setup()", [])
            if open_name is not None:
                # Under HOME, which is not resolved, so that a statusline shows ~/test.md.
                nv.call("nvim_exec_lua", "vim.cmd.edit(vim.fn.fnameescape(...))", [str(nv.dir / open_name)])
            check(0)
            for step, s in enumerate(steps, 1):
                gui.step = step
                run_step(s, nv, gui, server)
                check(step)
        except Timeout as e:
            errors.append(f"step {step}: {e}. The grid ends with:")
            errors.extend(gui.screen.tail())
        except Fail as e:
            errors.append(f"step {step}: {e}")
        finally:
            server.close()
        for m in nv.msgs:
            if m[0] == 1 and m[1] in gui.replies and m[2] is not None:
                errors.append(f"a reply's autocmd failed: {m[2]}")
        errors.extend(f"nvim wrote to stderr: {line}" for line in nv._stderr().splitlines() if line != "(no stderr)")
    return gui.flushes, errors


def main():
    args = sys.argv[1:]
    shown = [] if "--show" in args else None
    names = [a for a in args if a != "--show"] or sorted(p.stem for p in SCENARIOS.glob("*.toml"))
    paths = [SCENARIOS / f"{name}.toml" for name in names]
    missing = [p.name for p in paths if not p.is_file()]
    if missing:
        sys.exit(f"no scenario {', '.join(missing)}")
    image_preview = checkout_image_preview()
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for path, (flushes, errors) in zip(paths, pool.map(lambda p: run_scenario(p, image_preview, shown), paths)):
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
