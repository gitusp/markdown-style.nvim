#!/usr/bin/env python3
"""Lay random lines in windows with random wrap options, and check lua/markdown_style/screen.lua
against what nvim draws.

    python3 tests/screenfuzz.py [--seeds N] [--first SEED] [--lines N] [--all] [--show] [--narrow]

Standard library only. Each seed sizes a window and sets random 'wrap', 'linebreak', 'breakat',
'showbreak', 'breakindent' and 'breakindentopt', 'cpoptions' n, 'number', 'relativenumber',
'numberwidth', 'signcolumn' (with signs), 'foldcolumn', 'statuscolumn', 'list' and 'listchars', 'conceallevel',
'tabstop', 'vartabstop', 'ambiwidth', 'display' uhex and 'formatlistpat'. It fills a buffer with
random lines: words, break chars, TABs, wide, ambiguous, combining and unprintable chars, and invalid
bytes, with random extmark conceal and inline virt_text. Then it asks screen.rows for whole rows at
random bytes, as the plugin's headings and blocks will, and places them too.

For each line the module's layout must give nvim_win_text_height's row count, and the grid must
hold, on each of the line's rows, the cells that the layout puts there: the line breaks where the
layout says. Each row that screen.rows made must be exactly one screen row of the line. A line whose
layout says exact = false is not compared: the run counts it by its reason, and with --all counts
too how many of those nvim drew otherwise. Each request screen.rows refuses is counted by its cause.
A seed that fails prints its options and its lines, so that `--first SEED --seeds 1 --show` plays it
again with the grid. --narrow puts the lines in a window of 1 to 6 text columns, left of another.
"""

import argparse
import collections
import random
import re
import sys

import run

HEIGHT = 200
QUIET = 0.02
LETTERS = "abcdefghijklmnopqrstuvwxyz"
WIDE = ["漢", "字", "表", "見"]
AMBIGUOUS = ["α", "①", "…", "■", "─"]
OTHER = ["e\u0301", "👍🏽", "\u00a0"]
UNPRINTABLE = ["\x01", "\x7f", "\u0085", "\u200b"]
INVALID = [b"\xff", b"\x80"]
BREAK = ["-", ".", ",", "/", " ", "  "]
# The line above each case's line, which starts with the only "=" the window shows at the start of
# its text.
SEPARATOR = "="

LUA = r"""
local api = vim.api
local screen = require("markdown_style.screen")
local F = {}
ScreenFuzz = F
local ns = api.nvim_create_namespace("screenfuzz")
local SEPARATOR = "="
local signs = api.nvim_create_namespace("screenfuzz_signs")

local function bytes(list)
	local out = {}
	for i = 1, #list, 4096 do
		out[#out + 1] = string.char(unpack(list, i, math.min(#list, i + 4095)))
	end
	return table.concat(out)
end

-- The case's lines as Lua strings, and their decor before the rows that screen.rows makes.
local function lines_of(case)
	local out = {}
	for i, l in ipairs(case.lines) do
		local inline = {}
		for _, m in ipairs(l.inline) do
			inline[#inline + 1] = { m[1], m[2] }
		end
		local conceal = {}
		for _, c in ipairs(l.conceal) do
			conceal[#conceal + 1] = { c[1], c[2], c[3] ~= vim.NIL and c[3] or nil }
		end
		out[i] = { text = bytes(l.bytes), conceal = conceal, inline = inline }
	end
	return out
end

function F.setup(case)
	-- The UI is at least 12 columns wide: a narrower window sits left of another.
	local wins = api.nvim_tabpage_list_wins(0)
	if case.narrow and #wins == 1 then
		vim.cmd("vsplit")
	elseif not case.narrow and #wins > 1 then
		vim.cmd("only")
	end
	local win = api.nvim_tabpage_list_wins(0)[1]
	api.nvim_set_current_win(win)
	local buf = api.nvim_get_current_buf()
	api.nvim_buf_clear_namespace(buf, -1, 0, -1)
	local errors = {}
	for _, o in ipairs(case.options) do
		local name, value, scope = o[1], o[2], o[3]
		local ok, err = pcall(api.nvim_set_option_value, name, value, scope == "global" and { scope = "global" } or (scope == "buf" and { buf = buf } or { win = win }))
		if not ok then
			errors[#errors + 1] = name .. "=" .. tostring(value) .. ": " .. err
		end
	end
	local text = { "top" }
	F.lines = lines_of(case)
	for i, l in ipairs(F.lines) do
		text[#text + 1] = SEPARATOR
		text[#text + 1] = l.text
	end
	for _ = 1, case.filler do
		text[#text + 1] = "x"
	end
	api.nvim_buf_set_lines(buf, 0, -1, false, text)
	for i, l in ipairs(F.lines) do
		for _, c in ipairs(l.conceal) do
			api.nvim_buf_set_extmark(buf, ns, 2 * i, c[1], { end_col = c[2], conceal = c[3] or "" })
		end
		-- One mark per byte: nvim draws several marks at one byte in an order of its own.
		for _, m in ipairs(l.inline) do
			m.id = api.nvim_buf_set_extmark(buf, ns, 2 * i, m[1], { virt_text = m[2], virt_text_pos = "inline", right_gravity = false })
		end
	end
	for _, s in ipairs(case.signs) do
		api.nvim_buf_set_extmark(buf, signs, s[1], 0, { sign_text = s[2] })
	end
	if case.narrow then
		-- Text columns, right of the number, sign and fold columns. nvim 0.13.0 runs out of memory
		-- drawing some lines in a window of none (seed 1546), with or without this plugin.
		api.nvim_win_set_width(win, vim.fn.getwininfo(win)[1].textoff + case.width)
	end
	api.nvim_win_set_cursor(win, { 1, 0 })
	vim.fn.winrestview({ topline = 1, skipcol = 0, leftcol = 0 })
	return errors
end

-- Places the rows that screen.rows makes for each request, in order, after the chunks at their
-- byte, in the mark of that byte.
function F.build(case)
	local win = api.nvim_get_current_win()
	local buf = api.nvim_get_current_buf()
	local g = screen.geo(win)
	F.built, F.refused = {}, {}
	for i, l in ipairs(F.lines) do
		F.built[i] = {}
		for _, req in ipairs(case.lines[i].build) do
			local col, rows, hl = req[1], req[2], req[3] ~= "" and req[3] or nil
			local mark, before = nil, 0
			for _, m in ipairs(l.inline) do
				if m[1] == col then
					mark = m
					for _, chunk in ipairs(m[2]) do
						before = before + api.nvim_strwidth(chunk[1])
					end
				end
			end
			local chunks = screen.rows(g, l.text, l, col, rows, hl)
			if chunks then
				local cells = 0
				for _, chunk in ipairs(chunks) do
					cells = cells + api.nvim_strwidth(chunk[1])
				end
				if #chunks > 0 then
					if not mark then
						mark = { col, {} }
						l.inline[#l.inline + 1] = mark
					end
					vim.list_extend(mark[2], chunks)
					mark.id = api.nvim_buf_set_extmark(buf, ns, 2 * i, col, { id = mark.id, virt_text = mark[2], virt_text_pos = "inline", right_gravity = false })
				end
				F.built[i][#F.built[i] + 1] = { col = col, before = before, cells = cells, rows = rows, hl = hl }
			else
				local why = not g.wrap and "nowrap" or not screen.layout(g, l.text, l).exact and "inexact line" or "no fit"
				F.built[i][#F.built[i] + 1] = false
				F.refused[why] = (F.refused[why] or 0) + 1
			end
		end
	end
end

-- The glyphs of the cells of a string: a wide char is its glyph and "".
local function cells_of(s)
	local out = {}
	for _, ch in ipairs(vim.fn.split(s, [[\zs]])) do
		out[#out + 1] = ch
		for _ = 2, api.nvim_strwidth(ch) do
			out[#out + 1] = ""
		end
	end
	return out
end

local function virt_cells(l, b)
	local s = {}
	for _, m in ipairs(l.inline) do
		if m[1] == b then
			for _, chunk in ipairs(m[2]) do
				s[#s + 1] = chunk[1]
			end
		end
	end
	return cells_of(table.concat(s))
end

-- What the grid must show for a char at byte b: its replacement when concealed, else what nvim
-- draws for it (strtrans), or false (any glyph) for a TAB.
local function char_cells(g, l, b)
	local text = l.text
	local ch = vim.fn.split(text:sub(b + 1), [[\zs]])[1]
	if g.conceallevel > 0 and g.wrap then
		for _, c in ipairs(l.conceal) do
			if c[1] <= b and b < c[2] then
				if g.conceallevel == 3 or c[1] ~= b then
					return {}
				end
				local r = c[3] or ""
				if r == "" then
					if g.conceallevel ~= 1 then
						return {}
					end
					r = vim.o.listchars:match("conceal:([^,]+)") or " "
				end
				return cells_of(r)
			end
		end
	end
	-- A TAB, and with 'list' a space or a nbsp, may show 'listchars' glyphs.
	if ch == "\t" or (vim.wo.list and (ch == " " or ch == "\194\160")) then
		return false
	end
	return cells_of(vim.fn.strtrans(ch))
end

-- Checks, in the layout, that each request's rows lie on whole rows of the line: its fill ends
-- its row, row k is on the k-th row after it from the row's first text cell, and the line goes on
-- at the start of the next row (at its end, the eol cell may end the last row).
local function check_built(g, l, L, built)
	local errors = {}
	local H = screen.head(g, l.text)
	local function width(r)
		return r == 0 and g.first or g.next
	end
	for n, req in ipairs(built) do
		if req then
			-- The cells of the request's chunks: [before, before + cells) of the chunks at its byte.
			local runs, last_i = {}, nil
			for i, s in ipairs(L.segs) do
				local lo = math.max(s.skip, req.before)
				local hi = math.min(s.skip + s.cells, req.before + req.cells)
				if s.kind == "virt" and s.byte == req.col and hi > lo then
					runs[#runs + 1] = { row = s.row, col = s.col + lo - s.skip, cells = hi - lo }
					last_i = i
				end
			end
			local k = #req.rows
			local at_eol = req.col == #l.text
			local eol = at_eol and g.eol or 0
			local first = 1
			local function fail(msg, ...)
				errors[#errors + 1] = ("request %d: " .. msg):format(n, ...)
			end
			if #runs == k + 1 then
				local fill = runs[1]
				local stop = width(fill.row) - (k == 0 and eol or 0)
				if fill.col + fill.cells ~= stop then
					fail("its fill ends at cell %d of row %d, not %d", fill.col + fill.cells, fill.row, stop)
				end
				first = 2
			elseif #runs ~= k then
				fail("%d rows on %d runs", k, #runs)
			end
			for j = first, #runs do
				local s = runs[j]
				local lead = s.row == 0 and 0 or H
				local want = width(s.row) - lead - (j == #runs and eol or 0)
				if s.col ~= lead or s.cells ~= want or (j > 1 and s.row ~= runs[j - 1].row + 1) then
					fail("row %d at row %d cell %d, %d cells", j - first + 1, s.row, s.col, s.cells)
				end
			end
			local last = runs[#runs]
			if last then
				for i = last_i + 1, #L.segs do
					local s = L.segs[i]
					if s.kind ~= "head" then
						local lead = s.row == 0 and 0 or H
						if not (s.kind == "eol" and s.row == last.row) and (s.row ~= last.row + 1 or s.col ~= lead) then
							fail("the line goes on at row %d cell %d", s.row, s.col)
						end
						break
					end
				end
			end
		end
	end
	return errors
end

function F.predict(case)
	local win = api.nvim_get_current_win()
	local g = screen.geo(win)
	local out = { refused = F.refused, lines = {}, geo = { first = g.first, next = g.next, textoff = g.textoff, numcol = g.numcol, wrap = g.wrap, width = g.width } }
	local bri_first = g.bri and g.bri.sbr
	for i, l in ipairs(F.lines) do
		local L = screen.layout(g, l.text, l)
		local height = api.nvim_win_text_height(win, { start_row = 2 * i, end_row = 2 * i }).all
		local sep = api.nvim_win_text_height(win, { start_row = 2 * i - 1, end_row = 2 * i - 1 }).all
		local H = screen.head(g, l.text)
		local head = bri_first and (g.showbreak .. string.rep(" ", H - g.sbr)) or (string.rep(" ", H - g.sbr) .. g.showbreak)
		-- nvim counts 32000 rows for a line in a window with no column for text: the grid holds
		-- fewer.
		local rows = {}
		for r = 1, math.min(L.rows, vim.o.lines) do
			rows[r] = {}
		end
		for _, s in ipairs(L.segs) do
			local src
			if s.kind == "head" then
				src = cells_of(head)
			elseif s.kind == "virt" then
				src = virt_cells(l, s.byte)
			elseif s.kind == "char" then
				src = char_cells(g, l, s.byte)
			elseif s.kind == "wrap" then
				src = { ">" }
			elseif s.kind == "tail" then
				src = l.text:byte(s.byte + 1) == 9 and false or cells_of(string.rep(" ", s.cells))
				s.skip = 0
			elseif s.kind == "eol" then
				src = cells_of(vim.o.listchars:match("eol:([^,]+)") or " ")
			end
			local row = rows[s.row + 1]
			if row then
				for k = 0, s.cells - 1 do
					row[s.col + k + 1] = src and (src[s.skip + k + 1] or "?") or false
				end
			end
		end
		for r, row in ipairs(rows) do
			local w = r == 1 and g.first or g.next
			for c = 1, w do
				if row[c] == nil then
					row[c] = " "
				end
			end
			for c = w + 1, #row do
				row[c] = nil
			end
		end
		out.lines[i] = {
			rows = L.rows,
			height = height,
			sep = sep,
			exact = L.exact,
			reason = L.reason or "",
			room = L.room or -1,
			expect = rows,
			errors = L.exact and check_built(g, l, L, F.built[i]) or {},
			built = #vim.tbl_filter(function(b) return b end, F.built[i]),
			refused = #vim.tbl_filter(function(b) return not b end, F.built[i]),
			segs = table.concat(vim.tbl_map(function(s)
				return ("%s@%d:%d,%d+%d"):format(s.kind, s.byte, s.row, s.col, s.cells)
			end, L.segs), " "),
		}
	end
	return out
end
"""


def chars(rng, words):
    """A list of chars (bytes) for one line."""
    out = []
    lead = rng.random()
    if lead < 0.15:
        out += [b" "] * rng.randint(1, 6)
    elif lead < 0.25:
        out += [b"\t"] * rng.randint(1, 2)
    marker = rng.random()
    if marker < 0.15:
        out += [b"-", b" "]
    elif marker < 0.25:
        out += [str(rng.randint(1, 12)).encode(), b".", b" "]
    elif marker < 0.3:
        out += [b">", b" "]
    for n in range(words):
        if n:
            sep = rng.random()
            if sep < 0.7:
                out.append(b" ")
            elif sep < 0.8:
                out.append(b"\t")
            else:
                out += [ch.encode() for ch in rng.choice(BREAK)]
        kind = rng.random()
        if kind < 0.55:
            out += [ch.encode() for ch in rng.choice(LETTERS) * 0 + "".join(rng.choice(LETTERS) for _ in range(rng.randint(1, 12)))]
        elif kind < 0.7:
            out += [rng.choice(WIDE).encode() for _ in range(rng.randint(1, 5))]
        elif kind < 0.78:
            out += [rng.choice(AMBIGUOUS).encode() for _ in range(rng.randint(1, 4))]
        elif kind < 0.85:
            out += [rng.choice(OTHER).encode() for _ in range(rng.randint(1, 3))]
        elif kind < 0.93:
            out += [rng.choice(UNPRINTABLE).encode() for _ in range(rng.randint(1, 2))]
        else:
            out += [rng.choice(INVALID)]
    return out


def virt_text(rng, most):
    text = []
    for _ in range(rng.randint(1, most)):
        kind = rng.random()
        if kind < 0.6:
            text.append(rng.choice(LETTERS).upper())
        elif kind < 0.75:
            text.append(" ")
        elif kind < 0.9:
            text.append(rng.choice(WIDE))
        else:
            text.append(rng.choice(AMBIGUOUS))
    return "".join(text)


def chunks(rng, most):
    return [[virt_text(rng, most), rng.choice(["", "Comment", "Pad"])] for _ in range(rng.randint(1, 3))]


def line_case(rng):
    """One line: its bytes, conceal, inline chunks, and requests for whole rows."""
    shape = rng.random()
    cs = chars(rng, rng.randint(0, 14))
    bounds = [0]
    for ch in cs:
        bounds.append(bounds[-1] + len(ch))
    data = b"".join(cs)
    end = len(data)
    conceal, inline, build = [], [], []
    row = lambda: [[rng.choice(LETTERS).upper() * rng.randint(1, 200), "Rule"]] if rng.random() < 0.5 else chunks(rng, 30)
    if shape < 0.2:
        # A heading: its marker hidden, a reserved row at the start, a rule row at the end.
        data = b"## " + data
        bounds = [0] + [b + 3 for b in bounds]
        conceal.append([0, 3, None])
        build.append([0, [[]], "Pad"])
        build.append([len(data), [row()], ""])
        return data, conceal, inline, build
    if shape < 0.35:
        # A drawn block: the line hidden whole, drawn rows at its end.
        if end:
            conceal.append([0, end, None])
        build.append([end, [row() for _ in range(rng.randint(1, 4))], ""])
        return data, conceal, inline, build
    if shape < 0.45:
        # A revealed form: the source, then blank rows.
        build.append([end, [[] for _ in range(rng.randint(0, 3))], "Pad"])
        return data, conceal, inline, build
    # Random conceal and chunks, then rows at a random byte.
    at = sorted(rng.sample(range(len(cs)), min(len(cs), rng.randint(0, 4) * 2)))
    for s, e in zip(at[::2], at[1::2]):
        if rng.random() < 0.8:
            char = rng.choice([None, None, "*", "漢", " ", "·", "─"])
            conceal.append([bounds[s], bounds[e], char])
    for col in set(rng.choice(bounds) for _ in range(rng.randint(0, 3))):
        inline.append([col, chunks(rng, 12)])
    if rng.random() < 0.6:
        build.append([rng.choice(bounds), [row() for _ in range(rng.randint(0, 3))], rng.choice(["", "Pad"])])
    return data, conceal, inline, build


def options(rng, width):
    opts = []
    win = lambda name, value: opts.append([name, value, "win"])
    glob = lambda name, value: opts.append([name, value, "global"])
    buf = lambda name, value: opts.append([name, value, "buf"])
    glob("ambiwidth", rng.choice(["single", "single", "double"]))
    glob("cpoptions", "aABceFs" + ("n" if rng.random() < 0.4 else ""))
    glob("display", rng.choice(["lastline", "lastline", "lastline,uhex"]))
    glob("breakat", rng.choice([" \t!@*-+;:,./?", " \t!@*-+;:,./?", " ", " -", ".,", "-"]))
    glob("showbreak", rng.choice(["", "", ">", "->", "+++ ", ">>>>>>>>>>"]))
    win("showbreak", rng.choice(["", "", "", "NONE", ">", ".."]))
    win("wrap", rng.random() < 0.92)
    win("number", rng.random() < 0.4)
    win("relativenumber", rng.random() < 0.25)
    win("numberwidth", rng.randint(1, 6))
    win("signcolumn", rng.choice(["no", "no", "yes", "auto", "number", "yes:2"]))
    win("foldcolumn", rng.choice(["0", "0", "0", "1", "2", "auto"]))
    win("statuscolumn", rng.choice(["%l ", "%s%l ", "%C%s%=%l "]) if rng.random() < 0.1 else "")
    win("breakindent", rng.random() < 0.5)
    parts = []
    if rng.random() < 0.4:
        parts.append(f"shift:{rng.randint(-2, 6)}")
    if rng.random() < 0.4:
        parts.append(f"min:{rng.randint(0, 30)}")
    if rng.random() < 0.3:
        parts.append("sbr")
    if rng.random() < 0.6:
        parts.append(f"list:{rng.choice([-1, -1, 2, 4])}")
    if rng.random() < 0.15:
        parts.append(f"column:{rng.randint(1, 10)}")
    win("breakindentopt", ",".join(parts))
    win("linebreak", rng.random() < 0.5)
    win("list", rng.random() < 0.35)
    win("listchars", rng.choice(["eol:$", "tab:>-,eol:$", "tab:>-", "", "conceal:*,eol:$", "tab:>-,conceal:%"]))
    win("conceallevel", rng.choice([0, 1, 2, 2, 2, 3]))
    win("concealcursor", "nvic")
    buf("tabstop", rng.choice([8, 8, 4, 2, 1, 3]))
    buf("vartabstop", rng.choice(["", "", "", "4,2,8", "3"]))
    buf("formatlistpat", rng.choice(["", r"^\s*\(\d\+[.)]\|[-*+>]\)\s\+", r"^\s*[-*]\s*"]))
    return opts


def case_of(seed, nlines, narrow=False):
    rng = random.Random(seed)
    width = rng.randint(1, 6) if narrow else rng.randint(10, 72)
    lines = []
    for _ in range(nlines):
        data, conceal, inline, build = line_case(rng)
        lines.append({"bytes": list(data), "conceal": conceal, "inline": inline, "build": build})
    signs = []
    for i in range(2 * nlines + 1):
        if rng.random() < 0.08:
            signs.append([i, rng.choice(["S", "SS", "!"])])
    return {
        "width": width,
        "options": options(rng, width),
        "lines": lines,
        "signs": signs,
        "filler": rng.choice([0, 0, 95, 995]),
        "narrow": narrow,
    }


def combo(case):
    """The settings that decide how a window wraps, as one key."""
    o = {name: value for name, value, _ in case["options"]}
    return (o["wrap"], o["number"], o["relativenumber"], o["signcolumn"], o["foldcolumn"],
            "n" in o["cpoptions"], o["showbreak"] or o.get("showbreak"), o["breakindent"],
            o["breakindentopt"] != "", o["linebreak"], o["list"], o["conceallevel"], o["ambiwidth"],
            "uhex" in o["display"], o["vartabstop"] != "", o["statuscolumn"] != "")


def fuzz(nv, screen, seed, nlines, totals, every=False, show=False, narrow=False):
    case = case_of(seed, nlines, narrow)

    def replay():
        for msg in nv.msgs[screen.consumed:]:
            if msg[0] == 2 and msg[1] == "redraw":
                for name, *calls in msg[2]:
                    for args in calls:
                        screen.apply(name, args)
        screen.consumed = len(nv.msgs)

    errors = []
    nv.call("nvim_ui_try_resize", 60 if narrow else case["width"], HEIGHT)
    setup_errors = nv.wait_response(nv.request("nvim_exec_lua", "return ScreenFuzz.setup(...)", [case]))
    totals["option errors"] += len(setup_errors)
    nv.call("nvim_command", "redraw!")
    nv.wait_response(nv.request("nvim_exec_lua", "return ScreenFuzz.build(...)", [case]))
    nv.call("nvim_command", "redraw")
    result = nv.wait_response(nv.request("nvim_exec_lua", "return ScreenFuzz.predict(...)", [case]))
    # A line that nvim draws in more rows than it counts (an inexact one) pushes the lines below it
    # down, and a plain redraw then leaves stale rows there. The separators find each line where it
    # is drawn, and a full redraw draws every row afresh.
    nv.call("nvim_command", "redraw!")
    replay()
    geo = result["geo"]
    for why, n in (result["refused"] or {}).items():
        totals["refused: " + why] += n
    # Each line starts under its separator, which takes the rows nvim counts for it: a line that
    # nvim draws otherwise than it counts moves the lines under it.
    seps = {}
    for r in range(HEIGHT - 2):
        if geo["textoff"] < geo["width"] and screen.cells[r][geo["textoff"]][0] == SEPARATOR:
            seps[len(seps) + 1] = r
    for i, got in enumerate(result["lines"], 1):
        top = seps[i] + got["sep"] if i in seps else None
        totals["lines"] += 1
        if top is None or top + got["rows"] > HEIGHT - 2:
            totals["lines off the grid"] += 1
        totals["built"] += got["built"]
        totals["refused"] += got["refused"]
        reason = re.sub(r"\d+", "N", got["reason"])
        if not got["exact"]:
            totals["inexact: " + reason] += 1
            if not every:
                continue
        before = len(errors)
        if got["rows"] != got["height"]:
            errors.append(f"line {i}: layout {got['rows']} rows, nvim_win_text_height {got['height']}")
        for e in got["errors"]:
            errors.append(f"line {i}: {e}")
        if geo["wrap"] and top is not None and top + len(got["expect"]) <= HEIGHT - 2:
            totals["exact lines on the grid"] += got["exact"]
            for r, want in enumerate(got["expect"]):
                start = geo["textoff"] if r == 0 else geo["textoff"] - geo["numcol"]
                cells = [screen.cells[top + r][start + c][0] for c in range(len(want))]
                if any(w is not False and w != c for w, c in zip(want, cells)):
                    shown = "".join(c if c else "" for c in cells)
                    wanted = "".join("?" if w is False else w for w in want)
                    errors.append(f"line {i} row {r}: screen |{shown}|, layout |{wanted}|")
        if not got["exact"]:
            # --all: a line the layout calls inexact counts by whether nvim drew it otherwise.
            totals["inexact and drawn otherwise: " + reason] += len(errors) > before
            if len(errors) > before:
                totals.examples.setdefault(reason, f"--first {seed} --seeds 1 --all --show, line {i}")
            del errors[before:]
        if top is not None:
            if show and any(e.startswith(f"line {i} ") for e in errors):
                for r in range(top - 1, top + len(got["expect"]) + 1):
                    errors.append(f"    {r:3}|{''.join(c[0] for c in screen.cells[r])}|")
                errors.append(f"    {got['segs']}")
    return errors, case


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seeds", type=int, default=300)
    parser.add_argument("--first", type=int, default=0)
    parser.add_argument("--lines", type=int, default=10)
    parser.add_argument("--all", action="store_true", help="compare the lines the layout calls inexact too")
    parser.add_argument("--show", action="store_true", help="print the grid and the layout of a line that fails")
    parser.add_argument("--narrow", action="store_true", help="lay the lines out in a window of 1 to 6 text columns")
    args = parser.parse_args()
    run.QUIET = QUIET
    totals = collections.Counter()
    totals.examples = {}
    combos = set()
    failed = 0
    screen = run.Screen()
    screen.consumed = 0
    with run.Nvim() as nv:
        nv.wait_response(nv.request("nvim_set_client_info", "screenfuzz", {}, "msgpack-rpc", {}, {}))
        nv.call("nvim_ui_attach", 40, HEIGHT, {"ext_linegrid": True, "rgb": True})
        nv.wait_response(nv.request("nvim_exec_lua", LUA, []))
        for seed in range(args.first, args.first + args.seeds):
            errors, case = fuzz(nv, screen, seed, args.lines, totals, args.all, args.show, args.narrow)
            combos.add(combo(case))
            if errors:
                failed += 1
                opts = " ".join(f"{n}={v!r}" for n, v, _ in case["options"])
                print(f"FAIL seed {seed}: {case['width']} columns, {opts}")
                for e in errors[:40]:
                    print(f"  {e}")
                for n, l in enumerate(case["lines"], 1):
                    print(f"  line {n}: {bytes(l['bytes'])!r} conceal={l['conceal']} inline={l['inline']} build={l['build']}")
    print(f"{args.seeds - failed} of {args.seeds} seeds passed: {totals['lines']} lines in {len(combos)} option combos, "
          f"{totals['built']} row requests placed, {totals['refused']} refused, "
          f"{totals['lines off the grid']} lines not on the grid")
    for key, n in sorted(totals.items()):
        if key.startswith(("exact", "inexact", "refused: ")) or key == "option errors":
            print(f"  {key}: {n}")
    for reason, example in sorted(totals.examples.items()):
        print(f"  drawn otherwise, {reason}: {example}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
