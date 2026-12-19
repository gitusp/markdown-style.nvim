-- How nvim 0.13 lays one buffer line on the screen rows of a window, and the inline chunks that
-- make whole rows of it (docs/design.md 折り返し). Pure but for reading the window in `geo`.
--
-- A wrapped line is a run of cells. Row 0 holds `first` cells and each later row `next` cells, of
-- which nvim fills the first `head` with 'breakindent' and 'showbreak'. `layout` follows nvim's
-- charsize_regular() (plines.c), which counts the rows, and places the cells as win_line()
-- (drawline.c) draws them. Where the two part ways the layout says `exact = false`.
local api = vim.api

local M = {}

-- True while nvim measures a row and runs rows.lua's _on_conceal handler.
M.measuring = false

---@class markdown_style.ScreenGeo What a window's wrapping depends on.
---@field wrap boolean
---@field width integer The window's width.
---@field textoff integer The columns before the text of row 0: number, sign and fold columns.
---@field first integer The cells of row 0.
---@field next integer The cells of a later row, 'breakindent' and 'showbreak' included.
---@field numcol integer The columns of the number column that later rows take with 'cpoptions' n.
---@field showbreak string
---@field sbr integer The cells of 'showbreak'.
---@field bri { shift: integer, min: integer, sbr: boolean, column: integer, list: integer }|false
---@field breakat table<integer, true>|false The bytes of 'breakat', with 'linebreak'.
---@field eol integer 1 when 'list' draws an eol cell.
---@field tabs boolean Whether a TAB reaches the next tab stop; else 'list' draws it as ^I.
---@field ts integer
---@field vts integer[]|false
---@field escape integer The cells of ^I: 2, or 4 with 'display' uhex.
---@field conceallevel integer
---@field concealchar string What 'conceallevel' 1 shows for a range with no char of its own.
---@field flp string The 'formatlistpat' that 'breakindentopt' list matches.
---@field exact boolean False when this module cannot predict the window: a 'breakat' byte above
---127.
---@field key string Equal keys lay every line out alike.
---@field height integer The window's text rows. Not in the key: no line's wrap depends on it.
---@field ambi string What gives each char its cells (cells_key).

-- What gives each char its cells, as nvim_strwidth() counts them: 'ambiwidth', 'emoji', 'display'
-- (uhex draws ^I and <80> in 4 cells) and setcellwidths(). Every memo of cells keys on it.
-- 'isprint' takes no other value in nvim 0.13.
function M.cells_key()
	local parts = { vim.o.ambiwidth, tostring(vim.o.emoji), vim.o.display }
	for _, r in ipairs(vim.fn.getcellwidths()) do
		parts[#parts + 1] = r[1] .. "-" .. r[2] .. ":" .. r[3]
	end
	return table.concat(parts, "|") .. "\0"
end

local function wopt(win, name)
	return api.nvim_get_option_value(name, { win = win })
end

-- nvim's number_width(): the digits of the largest number, at least 'numberwidth' - 1, and 2
-- when a sign takes the number column (#148).
local function number_width(win, buf, height)
	local lnum = (wopt(win, "relativenumber") and not wopt(win, "number")) and height or api.nvim_buf_line_count(buf)
	local n = math.max(#tostring(lnum), wopt(win, "numberwidth") - 1)
	if n < 2 and wopt(win, "signcolumn") == "number" then
		if #api.nvim_buf_get_extmarks(buf, -1, 0, -1, { type = "sign", limit = 1 }) > 0 then
			n = 2
		end
	end
	return n
end

---@return markdown_style.ScreenGeo
function M.geo(win)
	-- getwininfo() measures rows. Inside nvim's measure of a row (rows.lua's _on_conceal handler)
	-- it runs the handler again, and nvim exits.
	assert(not M.measuring, "markdown_style: screen.geo() while nvim measures a row")
	win = win == 0 and api.nvim_get_current_win() or win
	local info = vim.fn.getwininfo(win)[1]
	local buf = api.nvim_win_get_buf(win)
	local exact = true
	local numcol = 0
	local nu = wopt(win, "number") or wopt(win, "relativenumber")
	local stc = wopt(win, "statuscolumn")
	if vim.o.cpoptions:find("n", 1, true) and (nu or stc ~= "") then
		if stc ~= "" then
			-- nvim's win_col_off2(): the columns of 'statuscolumn' less the fold and sign columns,
			-- which nvim keeps drawing on later rows. nvim grows the number part as it draws the
			-- 'statuscolumn', and gives the widths of 'foldcolumn' auto and 'signcolumn' auto only to
			-- its own items.
			local cols = api.nvim_eval_statusline("%C%s", { winid = win, use_statuscol_lnum = 1 }).width
			numcol = info.textoff - cols
		else
			numcol = number_width(win, buf, info.height) + 1
		end
	end
	local showbreak = wopt(win, "showbreak")
	showbreak = showbreak == "NONE" and "" or showbreak
	local bri = false
	if wopt(win, "breakindent") then
		bri = { shift = 0, min = 20, sbr = false, column = 0, list = 0 }
		for item in wopt(win, "breakindentopt"):gmatch("[^,]+") do
			local name, value = item:match("^(%a+):?(-?%d*)$")
			if name and bri[name] ~= nil then
				bri[name] = tonumber(value) or true
			end
		end
	end
	local breakat = false
	if wopt(win, "linebreak") then
		breakat = {}
		for i = 1, #vim.o.breakat do
			local byte = vim.o.breakat:byte(i)
			breakat[byte] = true
			exact = exact and byte < 128
		end
	end
	local list, listchars = wopt(win, "list"), wopt(win, "listchars")
	local vts = {}
	for n in vim.bo[buf].vartabstop:gmatch("%d+") do
		vts[#vts + 1] = tonumber(n)
	end
	local flp = vim.bo[buf].formatlistpat
	local ts = vim.bo[buf].tabstop
	local g = {
		wrap = wopt(win, "wrap"),
		width = info.width,
		textoff = info.textoff,
		first = info.width - info.textoff,
		next = info.width - info.textoff + numcol,
		numcol = numcol,
		showbreak = showbreak,
		sbr = api.nvim_strwidth(showbreak),
		bri = bri,
		breakat = breakat,
		eol = (list and listchars:find("eol:", 1, true)) and 1 or 0,
		tabs = not list or listchars:find("tab:", 1, true) ~= nil,
		ts = ts == 0 and 8 or ts,
		vts = #vts > 0 and vts,
		escape = vim.o.display:find("uhex", 1, true) and 4 or 2,
		conceallevel = wopt(win, "conceallevel"),
		concealchar = listchars:match("conceal:([^,]+)") or " ",
		flp = flp ~= "" and flp or vim.go.formatlistpat,
		exact = exact,
		height = info.height,
		ambi = M.cells_key(),
	}
	g.key = table.concat({
		tostring(g.wrap),
		g.width,
		g.textoff,
		g.numcol,
		showbreak,
		bri and ("%s,%s,%s,%s,%s"):format(bri.shift, bri.min, bri.sbr, bri.column, bri.list) or "",
		tostring(breakat and vim.o.breakat),
		g.eol,
		tostring(g.tabs),
		g.ts,
		vim.bo[buf].vartabstop,
		g.ambi,
		g.conceallevel,
		g.concealchar,
		g.flp,
		tostring(exact),
	}, "|")
	return g
end

-- ------------------------------------------------------------------ cells

-- nvim's tabstop_padding(): the cells of a TAB at vcol.
local function tabpad(g, vcol)
	local vts = g.vts
	if not vts then
		return g.ts - vcol % g.ts
	end
	local tabcol = 0
	for t = 1, #vts do
		tabcol = tabcol + vts[t]
		if tabcol > vcol then
			return tabcol - vcol
		end
	end
	return vts[#vts] - (vcol - tabcol) % vts[#vts]
end

local function strwidth(s)
	-- A printable ASCII char takes a cell.
	if not s:find("[^\32-\126]") then
		return #s
	end
	return api.nvim_strwidth(s)
end

---@class markdown_style.ScreenChar A grapheme cluster of the line, as nvim iterates it.
---@field b integer Its first byte, 0-based.
---@field len integer
---@field w integer Its cells: ^A is 2, <80> 4, a wide char 2. A TAB is sized at its vcol.
---@field w1 integer The cells of its first codepoint (nvim's ptr2cells).
---@field byte integer Its first byte.
---@field tab boolean

---@return markdown_style.ScreenChar[]
local function chars_of(line)
	local out, b = {}, 0
	for _, s in ipairs(vim.fn.split(line, [[\zs]])) do
		local w = strwidth(s)
		local w1 = w
		local first = vim.str_utf_end(s, 1) + 1
		if first < #s then
			w1 = strwidth(s:sub(1, first))
		end
		out[#out + 1] = { b = b, len = #s, w = w, w1 = w1, byte = s:byte(), tab = s == "\t" }
		b = b + #s
	end
	return out
end

-- The chars of each line, by what gives chars their cells (g.ambi) and the line, in two generations of CHARS: a
-- line is laid out again with each candidate of its rows.
---@type table<string, markdown_style.ScreenChar[]>
local chars_memo, chars_old, chars_fresh, CHARS = {}, {}, 0, 2048

---@param g markdown_style.ScreenGeo
---@return markdown_style.ScreenChar[]
local function chars_in(g, line)
	local key = g.ambi .. line
	local found = chars_memo[key] or chars_old[key]
	if not found then
		found = chars_of(line)
		if chars_fresh >= CHARS then
			chars_memo, chars_old, chars_fresh = {}, chars_memo, 0
		end
		chars_fresh = chars_fresh + 1
	end
	chars_memo[key] = found
	return found
end

-- The cells that text takes from the start of a row that does not wrap.
function M.cells(g, text)
	local vcol = 0
	for _, c in ipairs(chars_in(g, text)) do
		vcol = vcol + ((c.tab and g.tabs) and tabpad(g, vcol) or c.w)
	end
	return vcol
end

-- nvim's win_chartabsize(): a char's cells at vcol, as 'linebreak' measures a word.
local function chartabsize(g, c, vcol)
	if c.tab and g.tabs then
		return tabpad(g, vcol)
	end
	return c.w1
end

-- The cells of the indent of `line`, by nvim's indent_size_ts() and indent_size_no_ts().
local function indent_width(g, line)
	local vcol = 0
	for i = 1, #line do
		local byte = line:byte(i)
		if byte == 32 then
			vcol = vcol + 1
		elseif byte == 9 then
			vcol = vcol + (g.tabs and tabpad(g, vcol) or g.escape)
		else
			break
		end
	end
	return vcol
end

-- Each 'formatlistpat' compiled, or false when it does not compile: nvim then adds no list indent.
---@type table<string, vim.regex|false>
local list_patterns = {}

-- nvim's get_breakindent_win(): the 'breakindent' cells of the later rows of `line`.
local function breakindent(g, line)
	local b = g.bri
	if not b then
		return 0
	end
	local bri
	if b.column ~= 0 then
		bri = b.column
	else
		local indent, list = indent_width(g, line), 0
		if b.list ~= 0 then
			local regex = list_patterns[g.flp]
			if regex == nil then
				local ok, compiled = pcall(vim.regex, g.flp)
				regex = ok and compiled
				list_patterns[g.flp] = regex
			end
			local start, stop = false, nil
			if regex then
				start, stop = regex:match_str(line)
			end
			if start then
				if b.list > 0 then
					list = b.list
				else
					-- The width of the match, measured from vcol 0 at its start.
					indent = 0
					for _, c in ipairs(chars_of(line:sub(start + 1, stop))) do
						indent = indent + chartabsize(g, c, indent)
					end
				end
			end
		end
		bri = indent + b.shift + list
	end
	bri = bri + g.numcol
	if b.sbr then
		bri = bri - g.sbr
	end
	if bri < 0 then
		return 0
	end
	return math.min(bri, math.max(0, g.next - b.min))
end

-- The cells that nvim puts at the start of each later row of `line`: 'breakindent' and
-- 'showbreak'.
function M.head(g, line)
	if not g.wrap or (g.sbr == 0 and not g.bri) then
		return 0
	end
	return g.sbr + breakindent(g, line)
end

-- The cells that the text of screen row `row` (0-based) of `line` can take.
function M.width(g, line, row)
	if row == 0 then
		return g.first
	end
	return g.next - M.head(g, line)
end

-- ------------------------------------------------------------------ layout

---@class markdown_style.ScreenDecor What nvim draws on the line besides its text.
---@field conceal? { [1]: integer, [2]: integer, [3]: string? }[] Byte ranges [start, stop) that
---extmarks conceal, each with its replacement char or nil. Disjoint, on char boundaries.
---@field inline? { [1]: integer, [2]: [string, any][] }[] Inline virt_text: the byte it sits at
---and its chunks. Printable text, no TAB. Entries at one byte are drawn in list order, which nvim
---does only for one extmark: it draws several marks at one byte first created first, then the
---rest newest first. So keep one mark per byte and add chunks to it.

---@class markdown_style.ScreenSeg A run of cells of one source on one screen row.
---@field row integer The line's screen row, 0-based.
---@field col integer The cell of that row, 0-based: row 0 starts at `textoff`, later rows at
---`textoff - numcol`.
---@field cells integer
---@field kind "head"|"virt"|"char"|"wrap"|"tail"|"eol" head: 'breakindent' and 'showbreak'.
---virt: inline chunks at `byte`. wrap: the `>` of a wide char that does not fit. tail: the cells
---that 'linebreak' leaves blank.
---@field byte integer The byte of the char, or that the inline chunks sit at.
---@field skip integer The cells of the same source on earlier segments.

---@class markdown_style.ScreenLayout
---@field rows integer nvim's count: nvim_win_text_height of the line.
---@field room integer? The cells left on the last row; nil without 'wrap' or in a narrow window.
---@field segs markdown_style.ScreenSeg[] In screen order. Empty without 'wrap' or in a narrow
---window.
---@field exact boolean False when nvim may draw the line otherwise than it counts it, or the
---window is one this module cannot predict: `rows` is still nvim's count, but the segs may not be
---where nvim draws. See `reason`.
---@field reason string?
---@field after table<integer, integer> The cell at which each char's own cells (after its inline
---chunks) start, counting `first` cells for row 0 and `next` for each later row. Empty without
---'wrap'.

-- Conceal ranges { s, e, char } (inline.lua's Hidden) as `layout` reads them: sorted, disjoint,
-- within the line, nil for no char.
---@param hidden markdown_style.Hidden[]
---@return { [1]: integer, [2]: integer, [3]: string? }[]
function M.conceal(hidden, len)
	local list = {}
	for _, r in ipairs(hidden) do
		local e = math.min(r.e, len)
		if e > r.s then
			list[#list + 1] = { r.s, e, r.char ~= "" and r.char or nil }
		end
	end
	table.sort(list, function(a, b)
		return a[1] < b[1]
	end)
	local out, last = {}, 0
	for _, r in ipairs(list) do
		if r[1] >= last then
			out[#out + 1] = r
			last = r[2]
		end
	end
	return out
end

-- The replacement that nvim shows for the char at byte b of a conceal span (conceal_replacement).
local function replacement(g, span, b)
	if span[1] ~= b or g.conceallevel == 3 then
		return nil
	end
	local char = span[3]
	if char == nil or char == "" then
		if g.conceallevel ~= 1 then
			return nil
		end
		char = g.concealchar
	end
	return { s = char, w = strwidth(char), cp = vim.fn.char2nr(char), byte = char:byte() }
end

local function in_win_border(g, vcol)
	if g.width == 0 then
		return false
	end
	local w1 = g.first
	if vcol < w1 - 1 then
		return false
	end
	if vcol == w1 - 1 then
		return true
	end
	if g.next <= 0 then
		return false
	end
	return (vcol - w1) % g.next == g.next - 1
end

-- A line made ready for the walk: its chars, the conceal and inline chunks of each byte.
local function prepare(g, line, decor)
	local chars = chars_in(g, line)
	local P = { g = g, line = line, chars = chars, V = {}, has_virt = false, span = {}, spans = false }
	for _, m in ipairs(decor.inline or {}) do
		local w = 0
		for _, chunk in ipairs(m[2]) do
			w = w + strwidth(chunk[1])
		end
		P.V[m[1]] = (P.V[m[1]] or 0) + w
		P.has_virt = true
	end
	-- has_extconceal(): conceal changes the wrap only with 'wrap' and a 'conceallevel'.
	if g.wrap and g.conceallevel > 0 and decor.conceal and #decor.conceal > 0 then
		local spans = vim.deepcopy(decor.conceal)
		table.sort(spans, function(a, b)
			return a[1] < b[1]
		end)
		local k = 1
		for _, c in ipairs(chars) do
			while spans[k] and spans[k][2] <= c.b do
				k = k + 1
			end
			if spans[k] and spans[k][1] <= c.b then
				P.span[c.b] = spans[k]
				P.spans = true
			end
		end
	end
	return P
end

-- The cells of the char's own width that conceal hides (conceal_span_hidden), and its replacement.
local function hidden_of(P, c, own)
	local span = P.span[c.b]
	if not span then
		return 0, nil, false
	end
	local repl = replacement(P.g, span, c.b)
	if repl == nil then
		return own, nil, true
	end
	return own - repl.w, repl, true
end

-- The first byte that nvim draws at or after char index i (conceal_next_byte): 0 at the end.
local function next_byte(P, i)
	for k = i, #P.chars do
		local c = P.chars[k]
		local span = P.span[c.b]
		if not span then
			return c.byte
		end
		local repl = replacement(P.g, span, c.b)
		if repl then
			return repl.byte
		end
	end
	return 0
end

-- nvim's charsize_regular() for char i (or the end of the line, i = #chars + 1) at raw vcol, with
-- `off` cells hidden before it: its size, body, tail, the cells conceal hides, the replacement,
-- whether it is a wide char, the cells of the inline chunks before it, whether 'linebreak' measures
-- it and whether that measure met a TAB. Values, not a table: layout asks once per char.
local function charsize(P, i, vcol, off)
	local g = P.g
	local c = P.chars[i]
	local b = c and c.b or #P.line
	local tab = c and c.tab and g.tabs
	local size, double = 0, false
	if tab then
		size = tabpad(g, vcol)
	elseif not c then
		size = g.eol
	else
		size = c.w
		double = size == 2 and c.byte >= 0x80
	end
	local V = P.V[b] or 0
	if V > 0 then
		size = tab and V + tabpad(g, vcol + V) or size + V
	end
	local body = size
	local hidden, repl, lbr_char = 0, nil, c and c.byte or 0
	if P.spans and c then
		local own = body - V
		local concealed
		hidden, repl, concealed = hidden_of(P, c, own)
		if concealed then
			double = repl ~= nil and repl.w == 2
			lbr_char = repl and repl.cp or 0
		elseif tab then
			hidden = math.min(-off, own - 1)
		end
	end
	size = size - hidden
	local disp = vcol - off
	if double and g.wrap and in_win_border(g, disp + size - 2) then
		size = size + 1
	end
	if size > 0 and g.wrap and (g.sbr > 0 or g.bri) then
		local col_off = g.textoff
		local width2 = g.next
		local wcol = disp + col_off
		local added = 0
		if wcol >= g.width then
			wcol = wcol - g.width
			col_off = g.width - width2
			if wcol >= width2 and width2 > 0 then
				wcol = wcol % width2
			end
			local head_prev = P.head
			if wcol < head_prev then
				head_prev = head_prev - wcol
				wcol = wcol + head_prev
				added = added + head_prev
			end
			wcol = wcol + col_off
		end
		if wcol + size > g.width and P.head > 0 then
			local prev_rem = g.width - wcol
			local width = math.max(width2 - P.head, 1)
			local cnt = math.floor((size - prev_rem + width - 1) / width)
			added = added + cnt * P.head
		end
		size = size + added
	end
	local size_before_lbr = size
	local need = false
	if g.breakat and g.wrap and g.width ~= 0 and lbr_char > 0 and lbr_char < 256 and g.breakat[lbr_char] then
		need = not g.breakat[next_byte(P, i + 1)] and b >= P.lead_breaks
		if need then
			P.measured_tab = false
			size = P.lookahead(i, vcol, off, disp, size, body, hidden)
		end
	end
	return size, body, size - size_before_lbr, hidden, repl, double, V, need, need and P.measured_tab
end

-- The 'linebreak' word measure of charsize_regular(): the size of break char i, with the cells
-- that fill its row when the word after it does not fit.
local function lookahead(P, i, vcol, off, disp, size, body, hidden)
	local g = P.g
	local col_adj = size - 1
	local colmax = g.width - g.textoff - col_adj
	if disp >= colmax then
		colmax = colmax + col_adj
		local n = colmax + g.numcol
		if n > 0 then
			colmax = colmax + (math.floor((disp + col_adj - colmax) / n) + 1) * n - col_adj
		end
	end
	local lbr_off = off + hidden
	local use_raw = lbr_off ~= 0
	local raw_vcol2 = vcol + body
	local vcol2 = disp
	local prev_break = true
	for k = i + 1, #P.chars do
		local c = P.chars[k]
		local vw = P.V[c.b] or 0
		local tab = c.tab and g.tabs
		local raw_w = 0
		if P.spans then
			raw_w = tab and tabpad(g, raw_vcol2 + vw) or chartabsize(g, c, raw_vcol2)
		end
		local w = use_raw and raw_w or chartabsize(g, c, vcol2 + vw)
		P.measured_tab = P.measured_tab or tab
		local span = P.span[c.b]
		local la_hidden = 0
		if span then
			local repl = replacement(g, span, c.b)
			la_hidden = repl and w - repl.w or w
		end
		if not use_raw and la_hidden ~= 0 then
			use_raw = true
			if tab then
				la_hidden = la_hidden + raw_w - w
				w = raw_w
			end
		end
		if use_raw and tab and not span then
			la_hidden = math.min(-lbr_off, w - 1)
		end
		lbr_off = lbr_off + la_hidden
		raw_vcol2 = raw_vcol2 + raw_w + vw
		if not (w == la_hidden and vw == 0) then
			local byte = c.byte
			local repl = span and replacement(g, span, c.b)
			if repl then
				byte = repl.cp
			end
			local is_break = byte < 256 and g.breakat[byte] or false
			if not is_break and prev_break and vcol2 ~= disp then
				break
			end
			prev_break = is_break
			vcol2 = vcol2 + w + vw - la_hidden
			if vcol2 >= colmax then
				return colmax - disp + col_adj
			end
		end
	end
	return size
end

-- The cells of a chunk's text, char by char and as strwidth() counts the whole, and those where a
-- wide char starts, by what gives chars their cells (cells_key) and the text: the rows of a drawing come back in each
-- layout that places them. Two generations.
---@type table<string, { cells: integer, whole: integer, wide: integer[] }>
local spans, spans_old, spans_fresh = {}, {}, 0

local function span(text, widths)
	local key = widths .. text
	local found = spans[key] or spans_old[key]
	if not found then
		found = { cells = 0, whole = strwidth(text), wide = {} }
		for _, s in ipairs(vim.fn.split(text, [[\zs]])) do
			local w = strwidth(s)
			if w == 2 then
				found.wide[#found.wide + 1] = found.cells
			end
			found.cells = found.cells + w
		end
		if spans_fresh > 20000 then
			spans, spans_old, spans_fresh = {}, spans, 0
		end
		spans_fresh = spans_fresh + 1
	end
	spans[key] = found
	return found
end

-- The cells of the inline chunks at byte b where a wide char starts, counted from their start.
local function wide_starts(g, decor, b)
	local set, cell = {}, 0
	local widths = g.ambi
	for _, m in ipairs(decor.inline or {}) do
		if m[1] == b then
			for _, chunk in ipairs(m[2]) do
				local text = chunk[1]
				-- A printable ASCII char takes a cell, as strwidth counts it.
				if text:find("[^\32-\126]") then
					local found = span(text, widths)
					for _, w in ipairs(found.wide) do
						set[cell + w] = true
					end
					cell = cell + found.cells
				else
					cell = cell + #text
				end
			end
		end
	end
	return set
end

---@param g markdown_style.ScreenGeo
---@param line string
---@param decor markdown_style.ScreenDecor
---@return markdown_style.ScreenLayout
local function layout(g, line, decor)
	if not g.wrap then
		return { rows = 1, segs = {}, exact = g.exact, reason = not g.exact and "window" or nil, after = {} }
	end
	local P = prepare(g, line, decor)
	P.head = M.head(g, line)
	P.lead_breaks = 0
	if g.breakat then
		while g.breakat[line:byte(P.lead_breaks + 1) or 0] do
			P.lead_breaks = P.lead_breaks + 1
		end
	end
	P.lookahead = function(...)
		return lookahead(P, ...)
	end
	local H = P.head
	local W1, W2 = g.first, g.next
	local L = { segs = {}, exact = g.exact, after = {} }
	-- A row that holds no cell of text: count the line, but place no cells.
	local narrow = W1 < 1 or W2 - H < 1
	if not g.exact then
		L.reason = "window"
	elseif narrow then
		L.exact, L.reason = false, "narrow"
	end
	local function flag(reason)
		if L.exact then
			L.exact, L.reason = false, reason
		end
	end
	-- nvim draws a wide char on a row of 1 cell otherwise than it counts it.
	local thin = W1 < 2 or W2 - H < 2
	local function rowcol(p)
		if p < W1 then
			return 0, p
		end
		return 1 + math.floor((p - W1) / W2), (p - W1) % W2
	end
	local function rowwidth(r)
		return r == 0 and W1 or W2
	end

	-- The walk places cells as win_line() draws them: a later row starts with its head, a wide
	-- char that would take the last cell of a row draws `>` there and moves to the next row.
	local p = 0
	local function put(kind, b, n, skip)
		if narrow then
			p = p + n
			return
		end
		local r, c = rowcol(p)
		L.segs[#L.segs + 1] = { row = r, col = c, cells = n, kind = kind, byte = b, skip = skip }
		p = p + n
	end
	local function headed()
		if narrow then
			return
		end
		local r, c = rowcol(p)
		if r > 0 and c < H then
			put("head", -1, H - c, c)
		end
	end
	local wide = {}
	local function advance(kind, b, n)
		if narrow then
			p = p + n
			return
		end
		local skip = 0
		while n > 0 do
			headed()
			local r, c = rowcol(p)
			local take = math.min(n, rowwidth(r) - c)
			if kind == "virt" and take < n then
				-- win_line() draws `>` for an inline wide char on the last cell; nvim does not count it.
				wide[b] = wide[b] or wide_starts(g, decor, b)
				if wide[b][skip + take - 1] then
					flag("wide virt_text at a row end")
				end
			end
			put(kind, b, take, skip)
			n, skip = n - take, skip + take
		end
	end

	local vcol, off, total = 0, 0, 0
	for i = 1, #P.chars + 1 do
		local c = P.chars[i]
		local b = c and c.b or #line
		local cs_size, cs_body, cs_tail, cs_hidden, cs_repl, cs_double, cs_V, cs_lbr, cs_measured_tab =
			charsize(P, i, vcol, off)
		local start = p
		if c or P.has_virt then
			total = total + cs_size
		end
		local heads = #L.segs
		advance("virt", b, cs_V)
		L.after[b] = p
		local own = c and cs_body - cs_V - cs_hidden or g.eol
		if c and c.tab and g.tabs then
			-- win_line() sizes a TAB at the vcol it reaches after the wrap prefix of a row its own
			-- inline chunks start, charsize_regular() before it.
			for k = heads + 1, #L.segs do
				if L.segs[k].kind == "head" then
					flag("TAB after its chunks wrap")
				end
			end
		end
		local tab_segs = #L.segs
		if cs_double and thin then
			flag("wide char in a row of 1 cell")
		end
		if cs_double and not narrow then
			headed()
			local r, col = rowcol(p)
			if col == rowwidth(r) - 1 then
				put("wrap", b, 1, 0)
				if cs_repl and (c.tab or vim.fn.strtrans(line:sub(b + 1, b + c.len)) ~= line:sub(b + 1, b + c.len)) then
					-- win_line() draws the rest of the source's ^X or <xx> after the `>` of its wide
					-- replacement.
					flag("wide conceal char of an unprintable at a row end")
				end
			end
		end
		if cs_measured_tab then
			-- 'linebreak' sizes a TAB of the word after a break char at the vcol where the break
			-- char's cells start; win_line() starts them after its inline chunks and its wrap
			-- prefix, so a TAB there can end the word at another cell.
			local r, col = rowcol(p)
			if p > start or (r > 0 and col < H) then
				flag("TAB in a word that linebreak measures")
			end
		end
		advance(c and "char" or "eol", b, own)
		-- Whether the char's own cells take more than one row.
		local pieces = 0
		for k = tab_segs + 1, #L.segs do
			pieces = pieces + (L.segs[k].kind == "head" and 0 or 1)
		end
		local wraps = pieces > 1
		if c and c.tab and g.tabs and cs_lbr and (cs_tail > 0 or #L.segs - tab_segs > 1) then
			-- win_line() draws a TAB that 'linebreak' measures its own way when the TAB starts a
			-- later row, wraps or has a tail.
			flag("TAB that linebreak measures")
		end
		if c and c.tab and not g.tabs and cs_lbr and wraps then
			-- win_line() draws a ^I that 'linebreak' measures and that wraps short.
			flag("^I that linebreak measures across a row end")
		end
		if cs_tail > 0 then
			local r, col = rowcol(p)
			if cs_tail > rowwidth(r) - col then
				flag("linebreak tail across a row end")
			end
			put("tail", b, cs_tail, 0)
		end
		if c and p - start ~= cs_size then
			-- charsize_regular() decides on the `>` of a wide char before it adds the wrap prefix of
			-- the rows its inline chunks take, so it can count a cell more or less than nvim draws.
			flag("charsize " .. cs_size .. " drawn " .. (p - start) .. " at byte " .. b)
		end
		vcol = vcol + cs_size + cs_hidden
		off = off + cs_hidden
	end
	if not P.has_virt then
		total = total + g.eol
	end
	-- plines_win_nofold(): rows from the cells of the line.
	if line == "" and not P.has_virt then
		L.rows = 1
	elseif W1 <= 0 then
		L.rows = 32000
	elseif total <= W1 then
		L.rows = 1
	else
		L.rows = math.ceil((total - W1) / W2) + 1
	end
	if narrow then
		return L
	end
	local last = 0
	if p > 0 then
		last = rowcol(p - 1)
	end
	if last + 1 ~= L.rows then
		flag("drawn " .. (last + 1) .. " rows, counted " .. L.rows)
	end
	local r, c = rowcol(p)
	if p > 0 and c == 0 and r > 0 then
		r, c = r - 1, rowwidth(r - 1)
	end
	L.room = rowwidth(r) - c
	return L
end

-- Adds to parts what a layout reads of a line besides the window and the widths of chars (g.key):
-- the line, its conceal and the text of its inline chunks. Each text goes with its length, so
-- that no two inputs make one key.
---@param decor markdown_style.ScreenDecor
local function decor_key(parts, line, decor)
	local conceal, inline = decor.conceal or {}, decor.inline or {}
	parts[#parts + 1] = #conceal
	parts[#parts + 1] = #inline
	parts[#parts + 1] = #line
	parts[#parts + 1] = line
	for _, c in ipairs(conceal) do
		parts[#parts + 1] = c[1] .. "," .. c[2] .. "," .. (c[3] or "")
	end
	for _, m in ipairs(inline) do
		parts[#parts + 1] = m[1] .. "," .. #m[2]
		for _, chunk in ipairs(m[2]) do
			parts[#parts + 1] = #chunk[1] .. "," .. chunk[1]
		end
	end
	return table.concat(parts, "\0")
end

-- Layouts by every input, in two generations of LAYOUTS: a block lays a line out for its source,
-- and again under the slots of its rows. The caller must not change one.
---@type table<string, markdown_style.ScreenLayout>
local layouts, layouts_old, layouts_fresh, LAYOUTS = {}, {}, 0, 512

-- How nvim lays the line out in the window, with its conceal and inline chunks: where each cell
-- goes, and whether that is exact. The caller must not change it.
---@param g markdown_style.ScreenGeo
---@param line string
---@param decor markdown_style.ScreenDecor
---@return markdown_style.ScreenLayout
function M.layout(g, line, decor)
	if not g.wrap then
		return layout(g, line, decor)
	end
	local key = decor_key({ g.key }, line, decor)
	local found = layouts[key] or layouts_old[key]
	if not found then
		found = layout(g, line, decor)
		if layouts_fresh >= LAYOUTS then
			layouts, layouts_old, layouts_fresh = {}, layouts, 0
		end
		layouts_fresh = layouts_fresh + 1
	end
	layouts[key] = found
	return found
end

-- ------------------------------------------------------------------ rows

-- `chunks` made exactly `width` cells: cut where the next char does not fit, padded with spaces
-- in `hl`.
---@return [string, any][]
local function cut(chunks, width, hl, widths, out)
	local used = 0
	for _, chunk in ipairs(chunks) do
		local text = chunk[1]
		-- A printable ASCII char takes a cell, as strwidth counts it.
		local w = text:find("[^\32-\126]") and span(text, widths).whole or #text
		if used + w <= width then
			out[#out + 1] = chunk
			used = used + w
		else
			local text = {}
			for _, s in ipairs(vim.fn.split(chunk[1], [[\zs]])) do
				local cw = strwidth(s)
				if used + cw > width then
					break
				end
				text[#text + 1] = s
				used = used + cw
			end
			if #text > 0 then
				out[#out + 1] = { table.concat(text), chunk[2] }
			end
			break
		end
	end
	if used < width then
		out[#out + 1] = { string.rep(" ", width - used), hl }
	end
	return out
end

---@class markdown_style.Slots Where whole rows of inline chunks go after a byte of a line.
---@field fill integer The cells of spaces that end the row the line has reached there.
---@field widths integer[] The cells of each row.
---@field ambi string The g.ambi they were found with, as `span` keys widths.

-- The slots of `count` rows, or false when no candidate lands. Each candidate is checked by laying
-- the line out with blank rows. What a row shows moves no cell: `layout` reads inline chunks only
-- for their cells and for a wide char that crosses a row's end, and `cut` makes each row as wide as
-- its slot, so that no wide char crosses one.
local function find(g, line, decor, col, count, rest)
	local H = M.head(g, line)
	local W1, W2 = g.first, g.next
	local function rowcol(p)
		if p < W1 then
			return 0, p
		end
		return 1 + math.floor((p - W1) / W2), (p - W1) % W2
	end
	local base = M.layout(g, line, decor)
	if not base.exact or not base.after[col] then
		return false
	end
	local eol = col == #line and g.eol or 0
	local before = 0
	for _, s in ipairs(base.segs) do
		if s.kind == "virt" and s.byte == col then
			before = before + s.cells
		end
	end
	local r0, c0 = rowcol(base.after[col])
	if c0 == 0 and count == 0 then
		return { fill = 0, widths = {} }
	end
	-- On a row that holds text, the first row takes the rest of it with `rest`. Else fill it; with
	-- 'linebreak' nvim may fill it itself.
	local candidates = { "row" }
	if c0 > 0 then
		candidates = (rest and count > 0) and { "rest" } or { "fill", "row" }
	end
	for _, how in ipairs(candidates) do
		local first = (c0 > 0 and how ~= "rest") and r0 + 1 or r0
		local chunks, want, widths, fill = {}, {}, {}, 0
		if how == "fill" then
			local n = (r0 == 0 and W1 or W2) - c0 - (count == 0 and eol or 0)
			if n > 0 then
				chunks[1] = { string.rep(" ", n) }
				want[1] = { r0, c0, n }
				fill = n
			end
		end
		for k = 1, count do
			local r = first + k - 1
			local lead = (how == "rest" and k == 1) and c0 or r == 0 and 0 or H
			local w = (r == 0 and W1 or W2) - lead - (k == count and eol or 0)
			cut({}, w, nil, g.ambi, chunks)
			-- What is left of a row before the 'list' eol cell can be no cell.
			if w > 0 or not (how == "rest" and k == 1) then
				want[#want + 1] = { r, lead, w }
			end
			widths[k] = w
		end
		local placed = { conceal = decor.conceal, inline = vim.list_slice(decor.inline or {}) }
		placed.inline[#placed.inline + 1] = { col, chunks }
		local L = layout(g, line, placed)
		-- The cells of the new chunks: those of the inline chunks at `col` from `before` on.
		local got = {}
		for _, s in ipairs(L.segs) do
			local lo = math.max(s.skip, before)
			if s.kind == "virt" and s.byte == col and s.skip + s.cells > lo then
				got[#got + 1] = { s.row, s.col + lo - s.skip, s.skip + s.cells - lo }
			end
		end
		local next_row = count > 0 and first + count or r0 + 1
		local ends = col == #line and L.rows == next_row
			or col < #line and L.after[col] == W1 + (next_row - 1) * W2
		if L.exact and ends and vim.deep_equal(got, want) then
			return { fill = fill, widths = widths }
		end
	end
	return false
end

-- Slots by every input of the layouts that check them. Two generations.
---@type table<string, markdown_style.Slots|false>
local slot_memo, slot_old, slot_fresh = {}, {}, 0

-- Where `rows` puts `count` rows at byte `col` of `line`, after its chunks at `col` in `decor`. Nil
-- when no candidate lands.
---@param g markdown_style.ScreenGeo
---@param line string
---@param decor markdown_style.ScreenDecor
---@param rest boolean?
---@return markdown_style.Slots?
function M.slots(g, line, decor, col, count, rest)
	if not g.wrap then
		return count == 0 and { fill = 0, widths = {}, ambi = "" } or nil
	end
	-- What the layouts read: the window and the widths of chars (g.key), and the line with its
	-- decor.
	local key = decor_key({ g.key, col, count, tostring(rest == true) }, line, decor)
	local s = slot_memo[key]
	if s == nil then
		s = slot_old[key]
		if s == nil then
			s = find(g, line, decor, col, count, rest)
			if s then
				s.ambi = g.ambi
			end
			if slot_fresh > 20000 then
				slot_memo, slot_old, slot_fresh = {}, slot_memo, 0
			end
			slot_fresh = slot_fresh + 1
		end
		slot_memo[key] = s
	end
	return s or nil
end

-- The row of the line, by its layout L, that whole rows of chunks at byte col start on: the row
-- after its text, or the row its text ends on when the text fills that row. A line that shows no
-- cell before col starts them on row 0, though nvim counts that row as one of the line's.
---@param L markdown_style.ScreenLayout
function M.start_row(g, L, col)
	local p = L.after[col]
	if p < g.first then
		return p > 0 and 1 or 0
	end
	return 1 + math.floor((p - g.first) / g.next) + ((p - g.first) % g.next > 0 and 1 or 0)
end

-- The chunks that put `rows` in `slots`: each row cut or padded to its slot's width in `hl`.
---@param slots markdown_style.Slots
---@param rows [string, any][][]
---@return [string, any][]
function M.fill(slots, rows, hl)
	local chunks = {}
	if slots.fill > 0 then
		chunks[1] = { string.rep(" ", slots.fill), hl }
	end
	for k, row in ipairs(rows) do
		cut(row, slots.widths[k], hl, slots.ambi, chunks)
	end
	return chunks
end

-- The inline chunks to put at byte `col` of `line`, after its chunks at `col` in `decor`, that end
-- the screen row the line has reached there and then take one whole screen row for each entry of
-- `rows` (a list of chunks, cut or padded to the row's width in `hl`). The first entry takes the
-- row the line has reached when nothing is drawn on it yet, and with `rest` what is left of it
-- when something is. At the end of the line, the last row leaves the 'list' eol cell free. The
-- text after `col` starts the next row. Returns nil when no candidate lands so (slots): without
-- 'wrap', on a line `layout` cannot predict, where 'linebreak' carries the word at `col` along
-- with the chunks, or where the chunks would push a later wide char or TAB where nvim draws it
-- otherwise.
---@param g markdown_style.ScreenGeo
---@param line string
---@param decor markdown_style.ScreenDecor
---@param rows [string, any][][]
---@param rest boolean?
---@return [string, any][]?
function M.rows(g, line, decor, col, rows, hl, rest)
	local slots = M.slots(g, line, decor, col, #rows, rest)
	return slots and M.fill(slots, rows, hl)
end

-- The inline chunks at the end of `line`, after its chunks there in `decor`, that make it take n
-- screen rows, blank ones after its text, and then one whole row for each entry of `under` (as in
-- `rows`). {} when the line takes n rows and nothing goes under it. Nil where `rows` is nil.
---@param g markdown_style.ScreenGeo
---@param line string
---@param decor markdown_style.ScreenDecor
---@param under [string, any][][]
---@return [string, any][]?
function M.pad(g, line, decor, n, under)
	local L = M.layout(g, line, decor)
	if L.rows == n and #under == 0 then
		return {}
	end
	local rows = {}
	for _ = M.start_row(g, L, #line) + 1, n do
		rows[#rows + 1] = {}
	end
	return M.rows(g, line, decor, #line, vim.list_extend(rows, under), nil)
end

return M
