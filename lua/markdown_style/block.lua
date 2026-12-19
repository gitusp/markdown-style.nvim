-- The blocks that the plugin draws in place of their source: tables, mermaid diagrams and thematic
-- breaks (design.md 描くブロック). A block is rows of its own lines. Each line keeps the `> ` or the
-- indent of the quote or list item that holds the block, conceals its source after them, and draws
-- its share of the drawing at its end, in whole wrapped rows (screen.lua): nothing sits before a
-- char of the line. Revealed, a line is its source, then its images, then blank rows. Either way
-- the line takes the most rows of its drawn form, of its source as nvim conceals it, and of its
-- source as nvim shows it on the cursor's row, so that no row moves when the cursor enters or leaves
-- the block. A table draws its top border over the blank line right above it (M.top).
local api = vim.api
local mermaid = require("markdown_style.mermaid")
local pipe_table = require("markdown_style.pipe_table")
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")
local text = require("markdown_style.text")

local M = {}

-- The most rows a line takes next to a line of `beside` rows, when the upper of the two holds no
-- char on its rows after its first: the window's rows + 1 for the two. Under 'smoothscroll', nvim
-- keeps the cursor's line in the window and puts the cursor on no row that holds no char, so
-- <C-y> brings the upper line's later rows into view only with the whole line below them (the
-- mermaidsmooth and tableimagesmooth scenarios). A diagram's lines and the lines of images keep it.
function M.pair(window, beside)
	return window + 1 - beside
end

-- What a line of images counts for next to another line of images: half of the rows the two may
-- take (M.pair), as each yields to the other.
function M.shared(window)
	return math.ceil((window + 1) / 2)
end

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
---@field above integer? With refs: what the line right above the block counts for (M.pair).
---@field below integer? With refs: what the line right below the block counts for.
---@field rows fun(i: integer): integer The rows of line i's source, as nvim shows it and as it
---conceals it.
---@field aligned fun(i: integer): boolean Whether line i starts its later rows at or left of the
---drawing's edge, so that rows it takes after its first move no row of the drawing.

---@class markdown_style.BlockKind
---@field draw fun(buf: integer, u: markdown_style.BlockSpan, room: markdown_style.BlockRoom): markdown_style.BlockLine[]
---One entry per line of the block.
---@field hidden fun(text: string, first: boolean, last: boolean): markdown_style.Hidden[] What nvim's
---highlighter conceals of the text of a line after the block's prefix, at bytes of that text, by
---whether the line is the block's first and its last.
---@field below boolean? Whether the row right below the block reveals it in insert mode.
---@field top boolean? Whether the drawing has a row for the blank line right above the block.
---@field fits boolean? Whether each line takes at most room.height rows of the drawing.

---@type table<string, markdown_style.BlockKind>
M.kinds = {
	-- In insert mode, the row right below a table counts as one of its rows: what is typed there
	-- joins the table (design.md 表).
	-- A line of images takes rows by the lines next to it (M.pair): a line that takes more draws
	-- again with its images that many rows shorter.
	table = {
		draw = function(buf, u, room)
			local model = pipe_table.read(buf, u, room.refs)
			local most = {}
			local function height(r)
				return most[r] or room.height
			end
			local drawing = pipe_table.draw(model, room.width, height, room.wrap)
			if not room.refs or not room.wrap then
				return drawing
			end
			local function rows(i)
				local D = drawing[i]
				return math.max(#D.rows + #(D.tail or {}), room.rows(i) + #(D.shown or {}))
			end
			local function counts(i)
				local D = drawing[i]
				if i < 1 then
					return room.above or 0
				elseif not D then
					return room.below or 0
				end
				return D.shown and M.shared(room.window) or rows(i)
			end
			local again = false
			for i, D in ipairs(drawing) do
				local over = D.shown and rows(i) - M.pair(room.window, math.max(counts(i - 1), counts(i + 1))) or 0
				if over > 0 then
					-- The header's line is the model's first row, and the delimiter row's line has none.
					local r = i == 1 and 1 or i - 1
					most[r], again = math.max(1, math.min(height(r), #D.shown) - over), true
				end
			end
			return again and pipe_table.draw(model, room.width, height, room.wrap) or drawing
		end,
		hidden = function(text, first)
			return pipe_table.hidden(text, first)
		end,
		below = true,
		top = true,
	},
	-- A diagram flows down the block's lines from the opening fence. Each line takes as many of its
	-- rows as the line's source takes, so that no blank row cuts the drawing. The rows left go
	-- first to the lines above the closing fence whose later rows start at the drawing's edge, from
	-- the bottom up, so that the drawing needs no shift for 'breakindent' and the statements stay
	-- together when the cursor shows them; then to the closing fence; then to the other lines, from
	-- the bottom up. A line takes at most room.height rows, so that without 'smoothscroll' the
	-- window holds it with the closing fence and the row below, and two lines next to each other
	-- keep M.pair. The closing fence comes after the lines above it, as the line below it is not
	-- the block's, and it takes what no line has room for. A line has no row to spare without 'wrap': the block shows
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
				local more = math.max(0, math.min(rest, room.height - take[i], M.pair(room.window, beside) - take[i]))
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
		hidden = function(text, first, last)
			if not first and not last then
				return {}
			end
			local s, e = text:match("^%s*()[`~]+()")
			if not s then
				return {}
			end
			local found = { { s = s - 1, e = e - 1, char = "" } }
			local language = first and text:lower():find("mermaid", e, true)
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
---@field drawn markdown_style.Mark[]? While the block is drawn: M.drawn makes them when a window
---first draws the block.
---@field pending table? What M.drawn makes them from.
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

-- The chunks at the line's end. They follow the text typed there, as a heading's do.
local function inline(len, chunks)
	return { col = len, opts = { virt_text = chunks, virt_text_pos = "inline", right_gravity = true } }
end

-- A number for each row of chunks that names what it holds, by the row's text and groups in two
-- generations of IDS: a key of a form names its rows by number. A number goes to one text only;
-- a text that comes back after two generations gets a new one.
local ids, ids_old, ids_fresh, last_id, IDS = {}, {}, 0, 0, 20000

-- Each row's number, by the row: a drawing's rows come back while it stays the same.
local numbered = setmetatable({}, { __mode = "k" })

-- Adds the number of each row to out, then a mark that ends the list.
local function name_rows(rows, out)
	for _, row in ipairs(rows or {}) do
		local id = numbered[row]
		if not id then
			-- Each text goes with its length, so that no two rows make one string.
			local parts = {}
			for _, chunk in ipairs(row) do
				local hl = chunk[2]
				parts[#parts + 1] = #chunk[1]
				parts[#parts + 1] = chunk[1]
				parts[#parts + 1] = type(hl) == "table" and table.concat(hl, ",") or hl or ""
			end
			local text = table.concat(parts, "\1")
			id = ids[text] or ids_old[text]
			if not id then
				last_id = last_id + 1
				id = last_id
				if ids_fresh >= IDS then
					ids, ids_old, ids_fresh = {}, ids, 0
				end
				ids_fresh = ids_fresh + 1
			end
			ids[text] = id
			numbered[row] = id
		end
		out[#out + 1] = id
	end
	out[#out + 1] = "|"
end

-- A line's marks while its block is revealed: its source, the images under it, then blank rows up
-- to n rows. Its source takes `at` rows before chunks at its end start, and `into` starts each
-- later row of the images. Nil when screen.lua cannot promise the rows.
local function revealed(g, s, decor, at, n, into, shown)
	local entries = {}
	for _, row in ipairs(shown) do
		entries[#entries + 1] = concat(into, row)
	end
	for _ = at + #shown + 1, n do
		entries[#entries + 1] = {}
	end
	local pad = screen.rows(g, s, decor, #s, entries)
	return pad and (#pad > 0 and { inline(#s, pad) } or {})
end

---@class markdown_style.BlockSource A line of a block in a geometry, but for its share of the
---drawing.
---@field hidden { [1]: integer, [2]: integer, [3]: string? }[] What nvim conceals of it when it
---conceals the line: its prefix's bullet, and what the highlighter conceals.
---@field pre integer The cells of its prefix.
---@field quotes table<integer, true> The cells of its prefix's >.
---@field head integer nvim's cells at the start of its later rows, left of the number column.
---@field rows integer The rows of its source, as nvim shows it and as it conceals it.
---@field exact boolean Whether screen.lua can promise those rows.
---@field open_at integer? With 'wrap', the row that chunks at its end start on as nvim shows it.
---@field closed_at integer? And as nvim conceals it.
---@field hide markdown_style.Mark? The mark that hides its source after the prefix.
---@field pre_conceal { [1]: integer, [2]: integer, [3]: string? }[] What the plugin hides of its
---prefix: a bullet, in every form but where nvim shows the source.
---@field pre_marks markdown_style.Mark[] And its marks, in every form.
---@field slots table<integer, markdown_style.Slots|false> Its drawn rows' slots, by their count.
---@field revealed table<string, table|false> Its revealed forms, by where the drawing starts, its
---rows and its images.
---@field forms table<string, markdown_style.Mark[]> Its drawn marks, by where the drawing starts,
---its rows and its share of the drawing, in two generations of FORMS.
---@field forms_old table<string, markdown_style.Mark[]>
---@field forms_fresh integer
---@field last { A: integer, n: integer, rows: table[], drawn: markdown_style.Mark[] }? The drawn
---marks it gave last, with the rows it gave them for.

-- Each line's source, by the geometry, the block's kind, whether a highlighter conceals, the
-- line's prefix, whether it is the block's first and last line, and its text: a line keeps it when
-- another line of its block changes, or what the drawing shows. Two generations.
---@type table<string, markdown_style.BlockSource|false>
local sources, sources_old, sources_fresh = {}, {}, 0

-- The ranges of a and b, which are each sorted and disjoint, and do not overlap each other.
local function merge(a, b)
	local out = vim.list_extend(vim.list_slice(a), b)
	table.sort(out, function(x, y)
		return x[1] < y[1]
	end)
	return out
end

-- The source of line s of the block u, whose prefix ends at byte p and holds the bullets `bullets`.
-- False when the prefix fills the row, or when screen.lua cannot promise it.
---@param u markdown_style.BlockSpan
---@param bullets markdown_style.Bullet[]?
---@return markdown_style.BlockSource|false
local function source(g, u, s, p, first, last, active, bullets)
	local parts = { g.key, u.kind, active and "a" or "", (first and "f" or "") .. (last and "l" or ""), p, s }
	for _, b in ipairs(bullets or {}) do
		parts[#parts + 1] = b.col .. ":" .. b.depth
	end
	local key = table.concat(parts, "\0")
	local m = sources[key]
	if m == nil then
		m = sources_old[key]
	end
	if m == nil then
		local bullet, pre_marks = text.conceal(bullets and { bullets = bullets }, nil)
		local marked = screen.conceal(bullet, p)
		local hidden = marked
		if active then
			hidden = {}
			for _, r in ipairs(M.kinds[u.kind].hidden(s:sub(p + 1), first, last)) do
				hidden[#hidden + 1] = { s = r.s + p, e = r.e + p, char = r.char }
			end
			hidden = merge(marked, screen.conceal(hidden, #s))
		end
		local L = screen.layout(g, s, { conceal = merge(marked, p < #s and { { p, #s } } or {}) })
		local pre = L.exact and (g.wrap and L.after[#s] or screen.cells(g, s:sub(1, p)))
		m = false
		if pre and not (g.wrap and pre >= g.first) then
			m = { hidden = hidden, pre = pre, quotes = {}, head = g.wrap and screen.head(g, s) - g.numcol or 0 }
			for at in s:sub(1, p):gmatch("()>") do
				m.quotes[g.wrap and L.after[at - 1] or screen.cells(g, s:sub(1, at - 1))] = true
			end
			local open = screen.layout(g, s, {})
			local closed = #hidden > 0 and screen.layout(g, s, { conceal = hidden }) or open
			m.pre_conceal, m.pre_marks = marked, pre_marks
			m.rows, m.exact = math.max(open.rows, closed.rows), open.exact and closed.exact
			if g.wrap then
				m.open_at, m.closed_at = screen.start_row(g, open, #s), screen.start_row(g, closed, #s)
			end
			m.slots, m.revealed, m.forms, m.forms_old, m.forms_fresh = {}, {}, {}, {}, 0
			-- The source after the prefix, hidden while the block is drawn.
			m.hide = p < #s and { col = p, opts = { end_col = #s, conceal = "" } } or nil
		end
		if sources_fresh > 20000 then
			sources, sources_old, sources_fresh = {}, sources, 0
		end
		sources_fresh = sources_fresh + 1
	end
	sources[key] = m
	return m
end

-- A line's marks while its block is drawn, that M.drawn finds no memo of: its prefix's, the mark
-- that hides its source after the prefix, and its n rows of the drawing in its slots. Each later
-- row starts with `into`, and the first takes the rest of the line's first row, right of its prefix.
---@param m markdown_style.BlockSource
---@return markdown_style.Mark[]
local function drawn_of(s, m, A, n, rows, slots, into)
	local entries = { A > m.pre and concat(lead(m.pre, A, {}), rows[1]) or rows[1] }
	for k = 2, n do
		entries[k] = #into > 0 and concat(into, rows[k]) or rows[k]
	end
	local drawn = vim.list_extend(vim.list_slice(m.pre_marks), { inline(#s, screen.fill(slots, entries)) })
	if m.hide then
		table.insert(drawn, 1, m.hide)
	end
	return drawn
end

-- A blank row of a drawing.
local NONE = {}

-- Whether two lists hold the same rows, row by row.
local function same(a, b)
	if #a ~= #b then
		return false
	end
	for k = 1, #a do
		if a[k] ~= b[k] then
			return false
		end
	end
	return true
end

-- The forms each line keeps, in each generation.
local FORMS = 8

-- The forms of a line of a block with wrapped rows: s is its text, p the byte where the block starts
-- on it, m its source, A the cell where the drawing starts on every row, D its share of the
-- drawing. Its drawn marks wait for a window that draws the block (M.drawn): a window that reveals
-- it needs the rows only. False when screen.lua cannot promise the rows.
---@param m markdown_style.BlockSource
---@param D markdown_style.BlockLine
---@return markdown_style.BlockForm|false
local function wrapped(g, s, p, m, A, D)
	if not m.exact then
		return false
	end
	local shown = D.shown or {}
	local n = math.max(#D.rows + #(D.tail or {}), m.rows, m.open_at + #shown, m.closed_at + #shown)
	local slots = m.slots[n]
	if slots == nil then
		slots = screen.slots(g, s, { conceal = merge(m.pre_conceal, p < #s and { { p, #s } } or {}) }, #s, n, true) or false
		m.slots[n] = slots
	end
	if not slots then
		return false
	end
	-- A later row starts with nvim's 'breakindent' and 'showbreak' cells, left of the number column
	-- with 'cpoptions' n: the prefix's > that fall right of them, and blanks, take it to A.
	local into = lead(m.head, A, m.quotes)
	-- Revealed, as nvim shows the line and as it conceals it, by where the drawing starts, n and the
	-- images the line shows.
	local parts = { A, n }
	name_rows(shown, parts)
	local key = table.concat(parts, ",")
	local forms = m.revealed[key]
	if forms == nil then
		local open = revealed(g, s, {}, m.open_at, n, into, shown)
		local closed = #m.hidden > 0 and revealed(g, s, { conceal = m.hidden }, m.closed_at, n, into, shown) or open
		forms = open
				and closed
				and {
					open = vim.list_extend(vim.list_slice(m.pre_marks), open),
					closed = vim.list_extend(vim.list_slice(m.pre_marks), closed),
				}
			or false
		m.revealed[key] = forms
	end
	if not forms then
		return false
	end
	return {
		open = forms.open,
		closed = forms.closed,
		rows = n,
		pending = { s = s, m = m, A = A, D = D, slots = slots, into = into },
	}
end

-- The marks of a line of a block while a window draws the block, made the first time one does. They
-- come back while where the drawing starts and what the line shows of it stay the same: in another
-- window, and at the next key for a line whose share did not change.
---@param form markdown_style.BlockForm
---@return markdown_style.Mark[]
function M.drawn(form)
	local w = form.pending
	if not w then
		return form.drawn
	end
	local m, D, A, n = w.m, w.D, w.A, form.rows
	local tail = D.tail or {}
	-- The line's rows of the drawing, rows that pad it, then its tail.
	local rows = vim.list_slice(D.rows)
	for _ = #D.rows + #tail + 1, n do
		rows[#rows + 1] = D.fill or NONE
	end
	vim.list_extend(rows, tail)
	local drawn
	-- Another window that draws the same drawing comes with the same rows.
	local last = m.last
	if last and last.A == A and last.n == n and same(last.rows, rows) then
		drawn = last.drawn
	else
		local parts = { A, n }
		name_rows(rows, parts)
		local key = table.concat(parts, ",")
		drawn = m.forms[key]
		if drawn == nil then
			drawn = m.forms_old[key]
		end
		if drawn == nil then
			if m.forms_fresh >= FORMS then
				m.forms, m.forms_old, m.forms_fresh = {}, m.forms, 0
			end
			m.forms_fresh = m.forms_fresh + 1
			drawn = drawn_of(w.s, m, A, n, rows, w.slots, w.into)
		end
		m.forms[key] = drawn
		m.last = { A = A, n = n, rows = rows, drawn = drawn }
	end
	form.drawn, form.pending = drawn, nil
	return drawn
end

---@param kind markdown_style.BlockKind
---@return markdown_style.BlockLayout?
local function lay(buf, u, g, room, kind, lines, active)
	-- Each line's source: where its prefix ends, the cells of its >, and nvim's cells at the start of
	-- its later rows. The drawing starts on every row at A: right of every prefix, and right of those
	-- cells of each line that takes more than one row.
	local ms, heads, A, widest = {}, {}, 0, 0
	for i, s in ipairs(lines) do
		ms[i] = source(g, u, s, u.cols[i], i == 1, i == #lines, active, i == 1 and u.bullets or nil)
		if not ms[i] then
			return nil
		end
		heads[i] = ms[i].head
		A, widest = math.max(A, ms[i].pre), math.max(widest, ms[i].pre, heads[i])
	end
	local function source_rows(i)
		return ms[i].rows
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
				above = room.above,
				below = room.below,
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
	local top = drawing[1].top
	local layout = {
		lines = {},
		top = top and { col = 0, opts = { virt_text = top, virt_text_win_col = A, hl_mode = "combine" } },
	}
	for i, s in ipairs(lines) do
		local p, D = u.cols[i], drawing[i]
		local form
		if not g.wrap then
			-- One row: the line's first row of the drawing, uncut.
			local chunks = concat(lead(ms[i].pre, A, {}), D.rows[1] or (D.tail or {})[1] or {})
			local drawn = vim.list_extend(vim.list_slice(ms[i].pre_marks), { inline(#s, chunks) })
			if ms[i].hide then
				table.insert(drawn, 1, ms[i].hide)
			end
			form = { drawn = drawn, open = ms[i].pre_marks, closed = ms[i].pre_marks, rows = 1 }
		else
			form = wrapped(g, s, p, ms[i], A, D)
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
---@field top markdown_style.Mark? What the drawing puts on the blank line right above the block.

-- The mark that puts the layout's top row on s, the blank line right above the block: at the cell
-- where the drawing starts, over the line, so that it takes no cell of it and the line keeps its one
-- row. Nil when the drawing has no such row, or when s leaves it no room: s wraps, or holds a `>` at
-- that cell or right of it.
---@param layout markdown_style.BlockLayout
---@param s string
---@return markdown_style.Mark?
function M.top(g, layout, s)
	local top, quote = layout.top, s:match(".*()>")
	local L = top and screen.layout(g, s, {})
	if not L or L.rows > 1 or quote and L.after[quote] > top.opts.virt_text_win_col then
		return nil
	end
	return top
end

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
		local cols, bullets = table.concat(u.cols, ","), {}
		for _, b in ipairs(u.bullets or {}) do
			bullets[#bullets + 1] = b.col .. ":" .. b.depth
		end
		local parts = { u.kind, table.concat(lines, "\n"), cols, table.concat(bullets, ","), g.key, room.height, room.window }
		key = table.concat(parts, "\0") .. tostring(active)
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
