-- The blocks that the plugin draws in place of their source: tables, mermaid diagrams and thematic
-- breaks (design.md 描くブロック). A block is rows of its own lines. Each line keeps the `> ` or the
-- indent of the quote or list item that holds the block, conceals its source after them, and draws
-- its share of the drawing at its end, in whole wrapped rows (screen.lua): nothing sits before a
-- char of the line. Revealed, a line is its source, then its images, then blank rows. Either way
-- the line takes the most rows of its drawn form, of its source as nvim conceals it, and of its
-- source as nvim shows it on the cursor's row, so that no row moves when the cursor enters or leaves
-- the block.
local api = vim.api
local mermaid = require("markdown_style.mermaid")
local pipe_table = require("markdown_style.pipe_table")
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")

local M = {}

---@class markdown_style.BlockSpan The rows of a block, as tree.scan finds them.
---@field kind "table"|"mermaid"|"rule" Its key in kinds.
---@field first integer
---@field last integer The last row, inclusive.
---@field cols integer[] By row from first: the byte where the block starts on the row, after the
---`> ` or the indent of the block quote or list item that holds the block.

---@class markdown_style.BlockRoom What a block's drawing may take in a window.
---@field width integer The cells of each row.
---@field height integer The most rows of a table cell's image, and of a diagram's share of a line;
---0 for a kind that does not fit its drawing to the window.
---@field window integer The window's text rows; 0 for a kind that does not fit its drawing to it.
---@field wrap boolean
---@field refs table<integer, markdown_style.ImageRef[]>? The buffer's images by row.
---@field rows fun(i: integer): integer The rows of line i's source, as nvim shows it and as it
---conceals it.
---@field aligned fun(i: integer): boolean Whether line i starts its later rows at or left of the
---drawing's edge, so that rows it takes after its first move no row of the drawing.

---@class markdown_style.BlockKind
---@field draw fun(buf: integer, u: markdown_style.BlockSpan, room: markdown_style.BlockRoom): markdown_style.BlockLine[]
---One entry per line of the block.
---@field hidden fun(text: string, i: integer, n: integer): markdown_style.Hidden[] What nvim's
---highlighter conceals of the text of line i of n after the block's prefix, at bytes of that text.
---@field below boolean? Whether the row right below the block reveals it in insert mode.
---@field fits boolean? Whether each line takes at most room.height rows of the drawing.

---@type table<string, markdown_style.BlockKind>
M.kinds = {
	-- In insert mode, the row right below a table counts as one of its rows: what is typed there
	-- joins the table (design.md 表).
	table = {
		draw = function(buf, u, room)
			return pipe_table.draw(pipe_table.read(buf, u, room.refs), room.width, room.height, room.wrap)
		end,
		hidden = function(text, i)
			return pipe_table.hidden(text, i == 1)
		end,
		below = true,
	},
	-- A diagram flows down the block's lines from the opening fence. Each line takes as many of its
	-- rows as the line's source takes, so that no blank row cuts the drawing. The rows left go
	-- first to the lines above the closing fence whose later rows start at the drawing's edge, from
	-- the bottom up, so that the drawing needs no shift for 'breakindent' and the statements stay
	-- together when the cursor shows them; then to the closing fence; then to the other lines, from
	-- the bottom up. A line takes at most room.height rows, so that without 'smoothscroll' the
	-- window holds it with the closing fence and the row below. Two lines next to each other take
	-- at most the window's rows + 1: under 'smoothscroll', nvim keeps the cursor's line in the
	-- window and puts the cursor on no row that holds no char, so <C-y> brings a line's rows after
	-- its first into view only with the whole line below it (the mermaidsmooth scenario). The
	-- closing fence comes after the lines above it, as the line below it is not the block's, and it
	-- takes what no line has room for. A line has no row to spare without 'wrap': the block shows
	-- as source, as a part of a diagram is a wrong one (design.md mermaid).
	mermaid = {
		draw = function(buf, u, room)
			local drawing = room.wrap and mermaid.draw(mermaid.rows(buf, u), room.width)
			if not drawing then
				return nil
			end
			local n = u.last - u.first + 1
			local take, rest, order = {}, #drawing, {}
			for i = 1, n do
				take[i] = room.rows(i)
				rest = rest - take[i]
			end
			for i = n - 1, 1, -1 do
				if room.aligned(i) then
					order[#order + 1] = i
				end
			end
			order[#order + 1] = n
			for i = n - 1, 1, -1 do
				if not room.aligned(i) then
					order[#order + 1] = i
				end
			end
			for _, i in ipairs(order) do
				local beside = math.max(take[i - 1] or 0, take[i + 1] or 0)
				local more = math.max(0, math.min(rest, room.height - take[i], room.window + 1 - take[i] - beside))
				take[i], rest = take[i] + more, rest - more
			end
			take[n] = take[n] + math.max(0, rest)
			local out, k = {}, 1
			for i = 1, n do
				out[i] = { rows = vim.list_slice(drawing, k, k + take[i] - 1) }
				k = k + take[i]
			end
			return out
		end,
		fits = true,
		-- nvim's markdown highlights conceal the fences' delimiters and the language.
		hidden = function(text, i, n)
			if i ~= 1 and i ~= n then
				return {}
			end
			local s, e = text:match("^%s*()[`~]+()")
			if not s then
				return {}
			end
			local found = { { s = s - 1, e = e - 1, char = "" } }
			local language = i == 1 and text:lower():find("mermaid", e, true)
			if language then
				found[2] = { s = language - 1, e = language + 6, char = "" }
			end
			return found
		end,
	},
	-- A thematic break draws as a rule to the right edge of the window's text (design.md 区切り線).
	rule = {
		draw = function(_, _, room)
			-- Read at each draw: 'ambiwidth' double or setcellwidths() can widen ─.
			local n = math.floor(room.width / api.nvim_strwidth("─"))
			return { { rows = { { { string.rep("─", n), style.rule } } } } }
		end,
		hidden = function()
			return {}
		end,
	},
}

---@class markdown_style.BlockForm The marks of one line of a block in a window, at bytes of the
---line.
---@field drawn markdown_style.Mark[] While the block is drawn.
---@field open markdown_style.Mark[] While the block is revealed and nvim shows the line's source:
---the cursor's row, the Visual area.
---@field closed markdown_style.Mark[] While the block is revealed and nvim conceals the line.
---@field rows integer The line's screen rows in each form.

-- The `>` of a quote, as treesitter colors the source's (design.md 折り返した引用).
local QUOTE = { ">", style.quote_mark }

-- Chunks that take the cells [from, to) of a line's first row, where `quotes` holds the cells of
-- its prefix's > (a cell below 0 is in the number column, with 'cpoptions' n).
local function lead(from, to, quotes)
	local chunks = {}
	for x = from, to - 1 do
		local chunk = quotes[x] and QUOTE or { " " }
		local last = chunks[#chunks]
		if last and last[2] == nil and chunk[2] == nil then
			last[1] = last[1] .. " "
		else
			chunks[#chunks + 1] = { chunk[1], chunk[2] }
		end
	end
	return chunks
end

local function concat(...)
	local out = {}
	for _, list in ipairs({ ... }) do
		vim.list_extend(out, list)
	end
	return out
end

-- The row of the line that the first chunk at its end starts: the row after its text, or the row
-- its text ends on when the text fills that row (an empty line: row 0).
local function start_row(g, L, len)
	local p = L.after[len]
	if p < g.first then
		return p > 0 and 1 or 0
	end
	return 1 + math.floor((p - g.first) / g.next) + ((p - g.first) % g.next > 0 and 1 or 0)
end

-- The chunks at the line's end. They follow the text typed there, as a heading's do.
local function inline(len, chunks)
	return { col = len, opts = { virt_text = chunks, virt_text_pos = "inline", right_gravity = true } }
end

-- Each row of chunks as a string, by the row: a drawing's rows come back while it stays the same.
local serialized = setmetatable({}, { __mode = "k" })

local function serialize(rows, out)
	for _, row in ipairs(rows or {}) do
		local found = serialized[row]
		if not found then
			local parts = {}
			for _, chunk in ipairs(row) do
				local hl = chunk[2]
				parts[#parts + 1] = chunk[1] .. "\1" .. (type(hl) == "table" and table.concat(hl, ",") or hl or "")
			end
			found = table.concat(parts, "\0") .. "\2"
			serialized[row] = found
		end
		out[#out + 1] = found
	end
	out[#out + 1] = "\3"
end

-- The forms of each line, by its text, its prefix, its share of the drawing and the geometry. A
-- table's lines keep theirs when a row above them changes. Two generations.
---@type table<string, markdown_style.BlockForm|false>
local lines_memo, lines_old, lines_fresh = {}, {}, 0

-- The forms of line i of a block with wrapped rows: s is its text, p the byte where the block
-- starts on it, pre the cells of its prefix, A the cell where the drawing starts on every row.
-- False when screen.lua cannot promise the rows.
---@param D markdown_style.BlockLine
---@return markdown_style.BlockForm|false
local function wrapped(g, s, p, pre, A, quotes, D, hidden)
	local head = screen.head(g, s)
	-- A later row starts with nvim's 'breakindent' and 'showbreak' cells, left of the number column
	-- with 'cpoptions' n: the prefix's > that fall right of them, and blanks, take it to A.
	local into = lead(head - g.numcol, A, quotes)
	local function entry(row)
		return concat(into, row)
	end
	local shown = D.shown or {}
	local open_L = screen.layout(g, s, {})
	local closed_L = #hidden > 0 and screen.layout(g, s, { conceal = hidden }) or open_L
	if not open_L.exact or not closed_L.exact then
		return false
	end
	local open_at, closed_at = start_row(g, open_L, #s), start_row(g, closed_L, #s)
	local tail = D.tail or {}
	local n = math.max(#D.rows + #tail, open_L.rows, closed_L.rows, open_at + #shown, closed_at + #shown)
	-- Drawn: the line's rows of the drawing, rows that pad it, then its tail.
	local rows = vim.list_slice(D.rows)
	for _ = #D.rows + #tail + 1, n do
		rows[#rows + 1] = D.fill or {}
	end
	vim.list_extend(rows, tail)
	local conceal = p < #s and { { p, #s } } or {}
	local first = screen.cut(concat(lead(pre, A, {}), rows[1]), g.first - pre - (n == 1 and g.eol or 0))
	local later = {}
	for k = 2, n do
		later[k - 1] = entry(rows[k])
	end
	local rest = screen.rows(g, s, { conceal = conceal, inline = { { #s, first } } }, #s, later)
	if not rest then
		return false
	end
	local chunks = concat(first, rest)
	local L = screen.layout(g, s, { conceal = conceal, inline = { { #s, chunks } } })
	if not L.exact or L.rows ~= n then
		return false
	end
	local drawn = { inline(#s, chunks) }
	if p < #s then
		table.insert(drawn, 1, { col = p, opts = { end_col = #s, conceal = "" } })
	end
	-- Revealed: the source, the images under it, then blank rows.
	local function revealed(decor, at)
		local entries = {}
		for _, row in ipairs(shown) do
			entries[#entries + 1] = entry(row)
		end
		for _ = at + #shown + 1, n do
			entries[#entries + 1] = {}
		end
		local pad = screen.rows(g, s, decor, #s, entries)
		return pad and (#pad > 0 and { inline(#s, pad) } or {})
	end
	local open = revealed({}, open_at)
	local closed = #hidden > 0 and revealed({ conceal = hidden }, closed_at) or open
	if not open or not closed then
		return false
	end
	return { drawn = drawn, open = open, closed = closed, rows = n }
end

-- What lay measures of a line, by the geometry, the line's text, its prefix and what nvim conceals
-- of it: a line keeps them when another line of its block changes. Two generations.
---@type table<string, table|false>
local measures, measures_old, measures_fresh = {}, {}, 0

-- Of line s, whose prefix ends at byte p: the cells of the prefix, the cells of its >, and nvim's
-- cells at the start of its later rows. The rows of its source fill in when lay asks for them.
-- False when the prefix fills the row, or when screen.lua cannot promise it.
local function measure(g, s, p, hidden)
	local parts = { g.key, p, s }
	for _, r in ipairs(hidden) do
		parts[#parts + 1] = r[1] .. "," .. r[2] .. "," .. (r[3] or "")
	end
	local key = table.concat(parts, "\0")
	local m = measures[key]
	if m == nil then
		m = measures_old[key]
	end
	if m == nil then
		local L = screen.layout(g, s, { conceal = p < #s and { { p, #s } } or {} })
		local pre = L.exact and (g.wrap and L.after[#s] or vim.fn.strdisplaywidth(s:sub(1, p)))
		m = false
		if pre and not (g.wrap and pre >= g.first) then
			m = { pre = pre, quotes = {}, head = g.wrap and screen.head(g, s) - g.numcol or 0 }
			for at in s:sub(1, p):gmatch("()>") do
				m.quotes[g.wrap and L.after[at - 1] or vim.fn.strdisplaywidth(s:sub(1, at - 1))] = true
			end
		end
		if measures_fresh > 20000 then
			measures, measures_old, measures_fresh = {}, measures, 0
		end
		measures_fresh = measures_fresh + 1
	end
	measures[key] = m
	return m
end

---@param kind markdown_style.BlockKind
---@return markdown_style.BlockLayout?
local function lay(buf, u, g, room, kind, lines, active)
	-- What nvim conceals of each line, nothing without a highlighter; where its prefix ends, the
	-- cells of its >, and nvim's cells at the start of its later rows. The drawing starts on every
	-- row at A: right of every prefix, and right of those cells of each line that takes more than
	-- one row.
	local hidden, pres, quotes, heads, ms, A, widest = {}, {}, {}, {}, {}, 0, 0
	for i, s in ipairs(lines) do
		local p = u.cols[i]
		hidden[i] = active and screen.conceal(vim.tbl_map(function(r)
			return { s = r.s + p, e = r.e + p, char = r.char }
		end, kind.hidden(s:sub(p + 1), i, #lines)), #s) or {}
		ms[i] = measure(g, s, p, hidden[i])
		if not ms[i] then
			return nil
		end
		pres[i], quotes[i], heads[i] = ms[i].pre, ms[i].quotes, ms[i].head
		A, widest = math.max(A, pres[i]), math.max(widest, pres[i], heads[i])
	end
	local function source_rows(i)
		local m = ms[i]
		if not m.rows then
			local s = lines[i]
			local open = screen.layout(g, s, {}).rows
			m.rows = #hidden[i] > 0 and math.max(open, screen.layout(g, s, { conceal = hidden[i] }).rows) or open
		end
		return m.rows
	end
	local function draw(at)
		local width = g.first - at - g.eol
		local drawing = width >= 1
			and kind.draw(buf, u, {
				width = width,
				height = room.height,
				window = room.window,
				wrap = g.wrap,
				refs = room.refs,
				rows = source_rows,
				aligned = function(i)
					return heads[i] <= at
				end,
			})
		return drawing and #drawing == #lines and drawing or nil
	end
	-- The cell where a drawing must start: a line of one row has no later row to align, as a
	-- thematic break in a list item, or an indented line of a diagram's source.
	local function start(drawing)
		local at = A
		for i, D in ipairs(drawing) do
			local tall = #D.rows + #(D.tail or {}) + #(D.shown or {}) > 1
			if heads[i] > at and (tall or source_rows(i) > 1) then
				at = heads[i]
			end
		end
		return at
	end
	-- Drawn at A, the drawing is as wide as it gets. When it makes a line tall whose head is right
	-- of A, it draws again right of those heads, and right of every head when that narrower
	-- drawing makes another line tall.
	local drawing = draw(A)
	local at = drawing and start(drawing)
	if at and at > A then
		local narrower = draw(at)
		if narrower and start(narrower) <= at then
			drawing, A = narrower, at
		else
			drawing, A = draw(widest), widest
		end
	end
	if not drawing then
		return nil
	end
	local layout = { lines = {} }
	for i, s in ipairs(lines) do
		local p, D = u.cols[i], drawing[i]
		local form
		if not g.wrap then
			-- One row: the line's first row of the drawing, uncut.
			local chunks = concat(lead(pres[i], A, {}), D.rows[1] or (D.tail or {})[1] or {})
			local drawn = { inline(#s, chunks) }
			if p < #s then
				table.insert(drawn, 1, { col = p, opts = { end_col = #s, conceal = "" } })
			end
			form = { drawn = drawn, open = {}, closed = {}, rows = 1 }
		else
			local parts = { s, p, A, u.kind, tostring(i == 1), g.key, tostring(active) }
			serialize(D.rows, parts)
			serialize(D.tail, parts)
			serialize({ D.fill }, parts)
			serialize(D.shown, parts)
			local key = table.concat(parts, "\0")
			form = lines_memo[key]
			if form == nil then
				form = lines_old[key]
			end
			if form == nil then
				form = wrapped(g, s, p, pres[i], A, quotes[i], D, hidden[i])
				if lines_fresh > 20000 then
					lines_memo, lines_old, lines_fresh = {}, lines_memo, 0
				end
				lines_fresh = lines_fresh + 1
			end
			lines_memo[key] = form
			if not form then
				return nil
			end
		end
		layout.lines[i] = form
	end
	return layout
end

---@class markdown_style.BlockLayout The marks of a block in a window: one form per line.
---@field lines markdown_style.BlockForm[]

-- Layouts by the block's text and the geometry: a layout does not depend on where the block is.
---@type table<string, markdown_style.BlockLayout|false>
local memo, old, fresh = {}, {}, 0

-- The marks of the block u in a window with geometry g, line by line, or nil when the block shows
-- as source there: at 'conceallevel' 0 and 1, where nvim shows the source of the rows it does not
-- conceal (design.md 描くブロック), and where screen.lua cannot promise the rows. Without 'wrap', a
-- line takes one row, and shows its first row of the drawing. `room` gives the rows that a part of
-- the drawing may take and the buffer's images; its width is the cells right of the prefix.
---@param u markdown_style.BlockSpan
---@param room markdown_style.BlockRoom
---@return markdown_style.BlockLayout?
function M.layout(buf, u, g, room)
	if g.conceallevel < 2 or not g.exact then
		return nil
	end
	local kind = M.kinds[u.kind]
	local lines = api.nvim_buf_get_lines(buf, u.first, u.last + 1, false)
	local active = vim.treesitter.highlighter.active[buf] ~= nil
	local key
	if not room.refs then
		local text, cols = table.concat(lines, "\n"), table.concat(u.cols, ",")
		key = table.concat({ u.kind, text, cols, g.key, room.height, room.window, tostring(active) }, "\0")
		local found = memo[key]
		if found == nil then
			found = old[key]
		end
		if found ~= nil then
			memo[key] = found
			return found or nil
		end
	end
	local found = lay(buf, u, g, room, kind, lines, active) or false
	if key then
		if fresh > 2000 then
			memo, old, fresh = {}, memo, 0
		end
		memo[key], fresh = found, fresh + 1
	end
	return found or nil
end

return M
