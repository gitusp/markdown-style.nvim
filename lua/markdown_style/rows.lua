-- The screen rows of markdown buffers (design.md 折り返し, 配置し直す時機). Every row the plugin
-- adds is a wrapped row of its own buffer line, made of inline virt_text: it puts no virt_lines,
-- hides no line, and never writes a window's view. A line takes as many rows whether nvim
-- conceals it or reveals its source.
--
-- Data:
--   Doc  (per buffer): the units of the text, by first row. on_lines moves the units below an edit
--        and marks the edited rows dirty; the next read scans the dirty rows again, widened to whole
--        units and to the rows treesitter reports changed.
--   View (per window): a namespace scoped to the window, the geometry and the revealed rows it laid
--        out with. Its marks are a pure function of (unit text, geometry, revealed), placed by a
--        diff of each mark's position and options, so that marks that still hold stay.
-- Triggers: the text changes (TextChanged*, the next redraw when nvim draws first, or the next
-- measure of a row once the cursor has moved to another line); the geometry changes (OptionSet,
-- WinResized, VimResized, BufWinEnter, WinNew, or the end of a redraw when a width changed with no
-- event); the rows nvim reveals change (each measure of a row, and each window's redraw). A scroll
-- changes none of them.
local api = vim.api
local block = require("markdown_style.block")
local float = require("markdown_style.float")
local heading = require("markdown_style.heading")
local image = require("markdown_style.image")
local text = require("markdown_style.text")
local link = require("markdown_style.link")
local options = require("markdown_style.options")
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false
local group = api.nvim_create_augroup("markdown_style", { clear = true })

---@class markdown_style.DocUnit What the plugin lays out on rows [first, last] of a buffer: a
---heading, or a block that block.lua draws.
---@field kind "heading"|"table"|"rule"|"mermaid"
---@field first integer
---@field last integer
---@field h markdown_style.Heading? A heading's.
---@field cols integer[]? A block's: by row from first, the byte where the block starts on the row,
---after the `> ` or the indent of the quote or list item that holds it.
---@field bullets markdown_style.Bullet[]? A block's: the bullets before it on its first row.
---@field blank string? A table's: the text of the row right above it, when that row is blank
---(tree.blank_above). The table's top border goes there, so the row is laid out with the table. No
---other unit holds it.

---@class markdown_style.Doc
---@field units table<integer, markdown_style.DocUnit> By first row.
---@field items table<integer, markdown_style.Items> The bullets, task boxes and quote `>` of each
---row that holds any, whatever unit holds the row.
---@field texts table<integer, markdown_style.Text> The links and the conceal of each row of inline
---text that holds any.
---@field images markdown_style.Images? Nil until the buffer may hold images (design.md 画像). A
---drawn table shows those of its cells.
---@field dirty integer[]? The rows [first, last) of the text as it is now that changed and are not
---read yet.
---@field highlighted boolean? Whether a treesitter highlighter conceals its rows (highlight).

---@type table<integer, markdown_style.Doc>
local docs = {}

---@class markdown_style.View
---@field win integer
---@field buf integer
---@field ns integer Scoped to the window.
---@field geo markdown_style.ScreenGeo? The geometry it laid out with.
---@field height integer? The window's text rows it laid out a table cell's image with.
---@field span markdown_style.Span The rows it laid out as revealed.
---@field folded table<markdown_style.DocUnit, "block"|"top"|false> What a closed fold held of each
---block it laid out (folded).
---@field marks table<integer, table<integer, markdown_style.Mark>> What its marks hold, by row and
---by id, as placed under the cells of chars of geo. Nothing for a row that an edit changed: nvim
---moves the end of a mark with the text in it, and deletes the marks of deleted text.

---@class markdown_style.Span The rows [first, last) that nvim shows unconcealed in a window.
---@field [1] integer
---@field [2] integer
---@field insert boolean? Whether they are the cursor's row in insert mode.

---@type table<integer, markdown_style.View>
local views = {}

-- The namespaces of forgotten views: nvim keeps a namespace for the session.
---@type integer[]
local spare = {}
local made = 0

-- ------------------------------------------------------------------ the fence lines

-- nvim's markdown highlights query hides the lines of a code fence with conceal_lines. The plugin
-- hides no line: each markdown buffer gets a highlighter of its own whose markdown query is the
-- runtime's without conceal_lines, so a fence line is a row, blank as nvim conceals its text
-- (design.md conceal と見せる行).
---@type table<vim.treesitter.highlighter, true>
local own = setmetatable({}, { __mode = "k" })
local fence_query ---@type string?

local function query_text()
	if not fence_query then
		local parts = {}
		for _, file in ipairs(vim.treesitter.query.get_files("markdown", "highlights")) do
			local f = io.open(file)
			if f then
				parts[#parts + 1] = f:read("*a")
				f:close()
			end
		end
		fence_query = table.concat(parts, "\n"):gsub('%(#set!%s+"?conceal_lines"?%s+""%s*%)', "")
	end
	return fence_query
end

-- Gives buf the plugin's highlighter in place of one that the ftplugin, :edit or
-- vim.treesitter.start() made. vim.treesitter.start() and stop() fire no event once the highlighter
-- changed, so this runs at the buffer's events and before each redraw (on_start). Every row waits
-- to be read when a highlighter came or went: nvim conceals other ranges under none.
local function highlight(buf)
	local d = docs[buf]
	local highlighter = vim.treesitter.highlighter.active[buf]
	if highlighter and not own[highlighter] and highlighter.tree:lang() == "markdown" then
		local parser = highlighter.tree
		vim.treesitter.stop(buf)
		highlighter = vim.treesitter.highlighter.new(parser, { queries = { markdown = query_text() } })
		own[highlighter] = true
	end
	if d.highlighted ~= (highlighter ~= nil) then
		d.highlighted, d.dirty = highlighter ~= nil, { 0, api.nvim_buf_line_count(buf) }
	end
end

-- ------------------------------------------------------------------ the doc

-- The rows of buf that wait to be read, nil when none do. After :cd, :saveas or :file, relative
-- paths start from another directory: every row waits, so that the text, the drawn tables and
-- show_image() name the same files (design.md 画像).
---@return integer[]?
local function pending(buf)
	local d = docs[buf]
	if d.images and d.images.dir ~= image.dir_of(buf) then
		d.dirty = { 0, api.nvim_buf_line_count(buf) }
	end
	return d.dirty
end

-- Reads the dirty rows of buf again. Returns the rows [first, last) whose units may have changed,
-- or nil when none did.
---@return integer?, integer?
local function read(buf)
	local d = docs[buf]
	local dirty = d and pending(buf)
	if not dirty then
		return nil
	end
	d.dirty = nil
	local first, last = dirty[1], dirty[2]
	local changed_first, changed_last = tree.take_changed(buf)
	if changed_first then
		first, last = math.min(first, changed_first), math.max(last, changed_last)
	end
	local count = api.nvim_buf_line_count(buf)
	first, last = math.max(first, 0), math.min(last, count)
	local changed = { first, last }
	-- The images of the changed rows, and of the row above them (image.find). What a row names
	-- depends on its text and on the node that holds it, whose rows treesitter reports changed: the
	-- other rows of a unit keep theirs.
	if d.images and last > first then
		local lo, hi = image.read(buf, d.images, first, last)
		first, last = math.min(first, lo), math.max(last, hi)
	end
	-- The first row to lay out again for the top borders. A table that goes, or whose row above is no
	-- longer blank for it, leaves its border on that row, which no change need reach.
	local top = count
	-- Widen to whole units: a unit is laid out from all its rows. A block found in the rows can
	-- reach out of them, and is read again whole.
	while true do
		for _, u in pairs(d.units) do
			if u.first < last and u.last >= first then
				first, last = math.min(first, u.first), math.max(last, u.last + 1)
			end
		end
		for row = first, last - 1 do
			local u = d.units[row]
			if u and u.blank then
				top = math.min(top, row - 1)
			end
			d.units[row] = nil
		end
		if last <= first then
			return first, last
		end
		-- A drawn block holds no other unit: no heading or block starts on the rows of a table, a
		-- fence or a rule. When one holds the changed rows, the tree is walked on the rows around it,
		-- and a node that two walks meet is read once. A row that no walk meets keeps what it held.
		local seen = {}
		local found = tree.scan(buf, changed[1], changed[2], seen)
		local walked = { changed }
		local holder
		for _, span in pairs(found.blocks) do
			if block.kinds[span.kind] and span.first <= changed[1] and span.last >= changed[2] - 1 then
				holder = span
			end
		end
		if holder then
			for _, around in ipairs({ { first, holder.first }, { holder.last + 1, last } }) do
				if around[2] > around[1] then
					local more = tree.scan(buf, around[1], around[2], seen)
					for _, kind in ipairs({ "blocks", "heads", "items" }) do
						for row, x in pairs(more[kind]) do
							found[kind][row] = x
						end
					end
					walked[#walked + 1] = around
				end
			end
		elseif first ~= changed[1] or last ~= changed[2] then
			found = tree.scan(buf, first, last, seen)
			walked = { { first, last } }
		end
		local wider = false
		for _, span in pairs(found.blocks) do
			if block.kinds[span.kind] and span.first < last and span.last >= first then
				wider = wider or span.first < first or span.last >= last
				first, last = math.min(first, span.first), math.max(last, span.last + 1)
			end
		end
		if not wider then
			for _, w in ipairs(walked) do
				for row = w[1], w[2] - 1 do
					d.items[row] = found.items[row]
				end
				-- The links and the conceal of whole (inline) nodes: an edit on one row of a paragraph
				-- can make or end a link that starts on another (design.md リンク).
				local lo, hi, texts = link.find(buf, w[1], w[2])
				for row = lo, hi - 1 do
					d.texts[row] = texts[row]
				end
				first, last = math.min(first, lo), math.max(last, hi)
			end
			for row, span in pairs(found.blocks) do
				if block.kinds[span.kind] and span.first < last and span.last >= first then
					local items = d.items[span.first]
					d.units[row] = {
						kind = span.kind,
						first = span.first,
						last = span.last,
						cols = span.cols,
						bullets = items and items.bullets,
					}
				end
			end
			for row, h in pairs(found.heads) do
				d.units[row] = { kind = "heading", first = row, last = row, h = h }
			end
			-- A change of the row above a table is none of the table's: the table keeps what it holds.
			for row = first, last do
				local u = d.units[row]
				if u and not u.h and block.kinds[u.kind].top then
					u.blank = tree.blank_above(buf, u.first, u.cols[1])
				end
			end
			return math.min(first, top), last
		end
	end
end

-- Rows [first, last) of the text became rows [first, last_new): move what lies below them.
local function on_lines(buf, first, last_old, last_new)
	local d = docs[buf]
	local delta = last_new - last_old
	-- What rows [first, last_old) held goes: they wait to be read.
	local function shift(by_row)
		local rows = {}
		for row, x in pairs(by_row) do
			if row < first then
				rows[row] = x
			elseif row >= last_old then
				rows[row + delta] = x
			end
		end
		return rows
	end
	if delta ~= 0 then
		d.items, d.texts = shift(d.items), shift(d.texts)
		if d.images then
			d.images.rows = shift(d.images.rows)
		end
	end
	if delta ~= 0 then
		local units = {}
		for row, u in pairs(d.units) do
			if row < first then
				-- A block that the change is in: its rows wait to be read, and this keeps all of
				-- them in the rows that are laid out again.
				if u.last >= first then
					u.last = math.max(first, u.last + delta)
				end
				units[row] = u
			elseif row >= last_old then
				u.first, u.last = u.first + delta, u.last + delta
				if u.h then
					u.h.row = u.h.row + delta
				end
				units[row + delta] = u
			end
		end
		d.units = units
	end
	local function moved(row, inside)
		return row <= first and row or row >= last_old and row + delta or inside
	end
	-- Rows that come or go can change a node that holds the rows on either side of them, though
	-- neither row changed: `dd` on the first row of a two-row image leaves a row that names no
	-- image (#156). Those two rows are read again too. The readers widen them to whole nodes.
	local lo, hi = first, last_new
	if delta ~= 0 then
		lo, hi = math.max(first - 1, 0), last_new + 1
	end
	local dirty = d.dirty or { lo, hi }
	d.dirty = { math.min(moved(dirty[1], first), lo), math.max(moved(dirty[2], last_new), hi) }
	for _, v in pairs(views) do
		if v.buf == buf then
			v.span = { moved(v.span[1], first), moved(v.span[2], last_new), insert = v.span.insert }
			if delta ~= 0 then
				v.marks = shift(v.marks)
			else
				for row = first, last_old - 1 do
					v.marks[row] = nil
				end
			end
		end
	end
end

-- ------------------------------------------------------------------ revealing

-- The letter of each mode in 'concealcursor', by the first char of nvim_get_mode().mode.
local LETTERS = { n = "n", s = "n", S = "n", ["\19"] = "n", r = "n", v = "v", V = "v", ["\22"] = "v", i = "i", R = "i", c = "c" }
local VISUAL = { v = true, V = true, ["\22"] = true, s = true, S = true, ["\19"] = true }

-- The rows [first, last) that nvim shows unconcealed in the window, as one range: the cursor's row
-- of the current window, unless 'concealcursor' holds the mode's letter, and the Visual area in
-- every window of the current buffer, unless its 'concealcursor' holds v. Every row at
-- 'conceallevel' 0 (nvim 0.13.0 conceal_cursor_reveals_line).
---@return markdown_style.Span
local function revealed(win)
	local cole = api.nvim_get_option_value("conceallevel", { win = win })
	local cocu = api.nvim_get_option_value("concealcursor", { win = win })
	if cole == 0 then
		return { 0, math.huge }
	end
	local cur = api.nvim_get_current_win()
	local mode = api.nvim_get_mode().mode:sub(1, 1)
	local row = api.nvim_win_get_cursor(cur)[1] - 1
	if VISUAL[mode] and api.nvim_win_get_buf(win) == api.nvim_win_get_buf(cur) and not cocu:find("v", 1, true) then
		local other = vim.fn.line("v") - 1
		return { math.min(other, row), math.max(other, row) + 1 }
	end
	if win == cur and not (LETTERS[mode] and cocu:find(LETTERS[mode], 1, true)) then
		return { row, row + 1, insert = LETTERS[mode] == "i" }
	end
	return { 0, 0 }
end

-- ------------------------------------------------------------------ drawing

-- Drawings by unit text and geometry: a drawing does not depend on where the unit is.
---@type table<string, markdown_style.Drawing>
local drawings = {}
local drawn_count = 0

---@param u markdown_style.DocUnit
---@param shown markdown_style.Shown? The rows of the heading's images.
---@return markdown_style.Drawing
local function drawing(buf, u, g, shown)
	local h = u.h
	local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
	local active = vim.treesitter.highlighter.active[buf] ~= nil
	-- The bullets before the heading draw as on any row, and take their glyphs' cells.
	local items = docs[buf].items[h.row]
	local bullets = items and items.bullets and { bullets = items.bullets }
	local parts = { line, h.level, h.start, h.content, h.stop, g.key, tostring(scale), tostring(active), shown and shown.key or "" }
	for _, b in ipairs(bullets and bullets.bullets or {}) do
		parts[#parts + 1] = b.col .. ":" .. b.depth
	end
	local key = table.concat(parts, "\0")
	local d = drawings[key]
	if not d then
		local links = heading.links(line, h)
		local hidden, marks = text.conceal(bullets, nil)
		d = heading.draw(line, h, links, vim.list_extend(heading.hidden(buf, h, links), hidden), g, scale, shown and shown.rows)
		if #marks > 0 then
			d = {
				drawn = vim.list_extend(vim.list_slice(marks), d.drawn),
				revealed = vim.list_extend(vim.list_slice(marks), d.revealed),
				rows = d.rows,
				form = d.form,
			}
		end
		if drawn_count > 4000 then
			drawings, drawn_count = {}, 0
		end
		drawings[key], drawn_count = d, drawn_count + 1
	end
	return d
end

-- Whether two values of mark options are the same: a table there is a list, as virt_text, a chunk
-- and a list of highlight groups.
local function same(x, y)
	if x == y then
		return true
	elseif type(x) ~= "table" or type(y) ~= "table" or #x ~= #y then
		return false
	end
	for k = 1, #x do
		if not same(x[k], y[k]) then
			return false
		end
	end
	return true
end

-- Whether mark a holds what mark b holds, at one position: every option the same.
---@param a markdown_style.Mark
---@param b markdown_style.Mark
local function alike(a, b)
	if a == b then
		return true
	end
	for k, x in pairs(a.opts) do
		if not same(x, b.opts[k]) then
			return false
		end
	end
	for k in pairs(b.opts) do
		if a.opts[k] == nil then
			return false
		end
	end
	return true
end

-- Whether the view reveals the block u: nvim shows a row of it unconcealed, or the row right below
-- a table in insert mode (design.md 表). A block with a row in a closed fold of the window shows as
-- source there too (design.md 描くブロック). The span of a view whose revealed rows an edit
-- deleted is empty, and reveals no row of a block that holds its place.
---@param v markdown_style.View
---@param u markdown_style.DocUnit
local function reveals(v, u)
	local span = v.span
	local last = u.last + ((span.insert and block.kinds[u.kind].below) and 1 or 0)
	return v.folded[u] == "block" or math.max(u.first, span[1]) < math.min(last + 1, span[2])
end

-- What a closed fold of the window holds of the block u: "block" with a row of it, "top" with only
-- the blank row above it, whose summary row nvim would draw the table's top border over.
---@param u markdown_style.DocUnit
---@return "block"|"top"|false
local function folded(win, u)
	if not vim.wo[win].foldenable then
		return false
	end
	return api.nvim_win_call(win, function()
		for row = u.first + 1, u.last + 1 do
			if vim.fn.foldclosed(row) ~= -1 then
				return "block"
			end
		end
		return u.blank and vim.fn.foldclosed(u.first) ~= -1 and "top" or false
	end)
end

-- What block.lua draws a block with in the view, by itself: the buffer's images when a row of the
-- block names one. An image in a table cell takes at most the window's text rows - 3, as it did
-- under a table drawn as filler (design.md D15): a cell's line holds its text row and the bottom
-- border too. A diagram's share of a line takes at most as many, so that the line fits in the
-- window with the row below it.
---@param v markdown_style.View
---@return markdown_style.BlockRoom
local function room(v, u)
	local imgs, refs = docs[v.buf].images, nil
	if imgs then
		for row = u.first, u.last do
			if imgs.rows[row] then
				refs = imgs.rows
				break
			end
		end
	end
	if refs or block.kinds[u.kind].fits then
		v.height = v.geo.height
		return { width = 0, height = math.max(1, v.height - 3), window = v.height, wrap = v.geo.wrap, refs = refs }
	end
	return { width = 0, height = 0, window = 0, wrap = v.geo.wrap }
end

-- What the line on `row` counts for next to a line of images (block.pair): a line of images counts
-- for its share (block.shared), any other line for its rows, a block's line as its block takes
-- them by itself. So what a line counts for depends on no line next to it, and no two lines ask
-- each other. A line above counts only when it holds no char on its rows after its first, as a
-- heading and a block line do; a row out of the buffer counts for none.
---@param v markdown_style.View
local function beside(v, row, above)
	local d, g = docs[v.buf], v.geo
	if row < 0 or row >= api.nvim_buf_line_count(v.buf) then
		return 0
	end
	v.height = g.height
	if d.images and d.images.rows[row] then
		return block.shared(g.height)
	end
	local u = d.units[row]
	if not u and above then
		for _, w in pairs(d.units) do
			if w.last == row then
				u = w
			end
		end
	end
	if u and u.h then
		return drawing(v.buf, u, g).rows
	end
	local layout = u and block.layout(v.buf, u, g, room(v, u))
	if layout then
		return layout.lines[row - u.first + 1].rows
	end
	if above then
		return 0
	end
	local s = api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1]
	local active = vim.treesitter.highlighter.active[v.buf] ~= nil
	return text.form(g, s, d.items[row], d.texts[row], active).rows
end

-- The rows of the images of the line on `row` in the view, under the n rows of the line that come
-- before them: as wide as a later row of the line, and as tall as the window's text rows less those
-- n, so that the whole line fits in the window (design.md 画像), and with the lines next to it
-- (block.pair). Nil when none of them has cells yet, and without 'wrap', where a line takes one row.
---@param v markdown_style.View
---@param refs markdown_style.ImageRef[]
---@return markdown_style.Shown?
local function shown_of(v, row, line, refs, n)
	local g = v.geo
	if not g.wrap then
		return nil
	end
	v.height = g.height
	local most = math.min(g.height, block.pair(g.height, math.max(beside(v, row - 1, true), beside(v, row + 1, false))))
	local rows, key = image.rows(refs, g.next - screen.head(g, line) - g.eol, math.max(1, most - n))
	return rows and { rows = rows, key = key }
end

-- Puts the marks of the unit u in the view in out, each with the row it goes on. Returns whether
-- it laid u out: a block that shows as source is rows of text.
---@param v markdown_style.View
---@param u markdown_style.DocUnit
---@return boolean
local function marks_of(v, u, out)
	if u.h then
		local form = drawing(v.buf, u, v.geo)
		local imgs = docs[v.buf].images
		local refs = imgs and imgs.rows[u.first]
		if refs then
			local line = api.nvim_buf_get_lines(v.buf, u.first, u.first + 1, false)[1]
			local shown = shown_of(v, u.first, line, refs, form.rows)
			if shown then
				form = drawing(v.buf, u, v.geo, shown)
			end
		end
		for _, m in ipairs((u.first < v.span[2] and u.last >= v.span[1]) and form.revealed or form.drawn) do
			out[#out + 1] = { u.first, m }
		end
		return true
	end
	v.folded[u] = folded(v.win, u)
	-- A block of images takes rows by the lines right above and below it.
	local r = room(v, u)
	if r.refs then
		r.above, r.below = beside(v, u.first - 1, true), beside(v, u.last + 1, false)
	end
	local layout = block.layout(v.buf, u, v.geo, r)
	if not layout then
		return false
	end
	local shown = reveals(v, u)
	local top = u.blank and not shown and not v.folded[u] and block.top(v.geo, layout, u.blank)
	if top then
		out[#out + 1] = { u.first - 1, top }
	end
	for i, form in ipairs(layout.lines) do
		local row = u.first + i - 1
		local open = row >= v.span[1] and row < v.span[2]
		for _, m in ipairs(not shown and block.drawn(form) or open and form.open or form.closed) do
			out[#out + 1] = { row, m }
		end
	end
	return true
end

-- The rows [first, last) widened to the units that reach into them, each with the blank row that its
-- top border goes on, to a table right above them, which the row below reveals in insert mode, and
-- to the lines of images and the blocks that hold one right next to them, which take rows by the
-- lines next to them (block.pair).
local function whole(d, first, last)
	local refs = d.images and d.images.rows or {}
	local function holds(u)
		for row = u.first, u.last do
			if refs[row] then
				return true
			end
		end
		return false
	end
	first, last = refs[first - 1] and first - 1 or first, refs[last] and last + 1 or last
	for _, u in pairs(d.units) do
		local top = u.blank and u.first - 1 or u.first
		local below = not u.h and block.kinds[u.kind].below and 1 or 0
		local next_to = (u.last + 1 == first or u.first == last) and holds(u)
		if top < last and u.last + below >= first or next_to then
			first, last = math.min(first, top), math.max(last, u.last + 1)
		end
	end
	return first, last
end

-- Lays out the units on rows [first, last) of the view's buffer, and those that reach into them.
-- Each mark that holds already stays; nvim deletes the marks of a deleted row and brings none back
-- on undo, as the rows that come back are laid out again (design.md 配置し直す時機).
---@param v markdown_style.View
local function place(v, first, last)
	-- A change of the cells of chars with no event, as setcellwidths(), leaves the view's geometry
	-- behind: laid out with it, a memo would keep cells of the new widths under the old key. The
	-- end of the next redraw lays the window out again with its new geometry (on_end).
	if v.geo.ambi ~= screen.cells_key() then
		return
	end
	local d = docs[v.buf]
	local count = api.nvim_buf_line_count(v.buf)
	first, last = whole(d, math.max(first, 0), math.min(last, count))
	last = math.min(last, count)
	if last <= first then
		return
	end
	local marks = {}
	local active = vim.treesitter.highlighter.active[v.buf] ~= nil
	local refs_of = d.images and d.images.rows or {}
	-- The last row of the unit at hand: a row of a heading or a block draws as the unit does.
	local inside = -1
	for row = first, last - 1 do
		local u = d.units[row]
		if u and marks_of(v, u, marks) then
			inside = u.last
		end
		local items, t, refs = d.items[row], d.texts[row], refs_of[row]
		if items or t or refs then
			local s = api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1]
			if row > inside then
				local f = text.form(v.geo, s, items, t, active)
				local shown = refs and shown_of(v, row, s, refs, f.rows)
				if shown then
					f = text.form(v.geo, s, items, t, active, shown)
				end
				for _, m in ipairs((row >= v.span[1] and row < v.span[2]) and f.revealed or f.drawn) do
					marks[#marks + 1] = { row, m }
				end
			end
			for _, m in ipairs(text.quotes(v.geo, s, items and items.quotes)) do
				marks[#marks + 1] = { row, m }
			end
		end
	end
	-- The marks each row wants. A row holds a few.
	local want = {}
	for _, rm in ipairs(marks) do
		local m = rm[2]
		local list = want[rm[1]]
		if not list then
			list = {}
			want[rm[1]] = list
		end
		list[#list + 1] = m
	end
	for _, mark in ipairs(api.nvim_buf_get_extmarks(v.buf, v.ns, { first, 0 }, { last - 1, -1 }, {})) do
		local id, row = mark[1], mark[2]
		local on_row, list, kept = v.marks[row] or {}, want[row], false
		for i, m in ipairs(on_row[id] and list or {}) do
			if m.col == mark[3] and alike(m, on_row[id]) then
				table.remove(list, i)
				kept = true
				break
			end
		end
		if not kept then
			api.nvim_buf_del_extmark(v.buf, v.ns, id)
			on_row[id] = nil
		end
	end
	for row, list in pairs(want) do
		local on_row = v.marks[row] or {}
		v.marks[row] = on_row
		for _, m in ipairs(list) do
			local opts = { invalidate = true, undo_restore = false }
			for k, value in pairs(m.opts) do
				opts[k] = value
			end
			local id = api.nvim_buf_set_extmark(v.buf, v.ns, row, m.col, opts)
			on_row[id] = m
		end
	end
end

-- ------------------------------------------------------------------ views

local function forget(win)
	local v = views[win]
	if v then
		if api.nvim_buf_is_valid(v.buf) then
			api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
		end
		spare[#spare + 1] = v.ns
	end
	views[win] = nil
end

-- The window's view, laid out for its buffer and geometry as they are now, or nil when the window
-- shows no attached buffer. Returns as a second value whether it laid out every row.
---@return markdown_style.View?, boolean?
local function view_of(win)
	local buf = api.nvim_win_get_buf(win)
	local v = views[win]
	if v and v.buf ~= buf then
		forget(win)
		v = nil
	end
	if not docs[buf] then
		return nil
	end
	if not v then
		local ns = table.remove(spare)
		if not ns then
			made = made + 1
			ns = api.nvim_create_namespace("markdown_style.win" .. made)
		end
		api.nvim__ns_set(ns, { wins = { win } })
		v = { win = win, buf = buf, ns = ns, span = { 0, 0 }, marks = {}, folded = setmetatable({}, { __mode = "k" }) }
		views[win] = v
	end
	local g = screen.geo(win)
	if v.geo and v.geo.key == g.key then
		-- A table cell's image fits the window's text rows.
		if v.height and v.height ~= g.height then
			v.geo, v.height = g, nil
			place(v, 0, api.nvim_buf_line_count(buf))
		end
		return v, false
	end
	-- nvim fixes the cells of an inline virt_text when it sets the mark. Under other cells of chars,
	-- no mark of the view holds what it was placed for: the diff keeps none of them (place).
	if v.geo and v.geo.ambi ~= g.ambi then
		v.marks = {}
	end
	v.geo, v.span = g, revealed(win)
	place(v, 0, api.nvim_buf_line_count(buf))
	return v, true
end

-- Lays out again the units that the window reveals now and did not when it laid them out, and
-- those it revealed then and does not now. Reads no geometry: a reveal changes no row's height.
-- The rows [first, last) that an edit changed, when given, are laid out with what it reveals now.
---@param v markdown_style.View
---@param first integer?
---@param last integer?
local function sync_reveal(v, first, last)
	local span = revealed(v.win)
	local was = v.span
	if span[1] == was[1] and span[2] == was[2] and span.insert == was.insert then
		return
	end
	v.span = span
	if first then
		place(v, first, last)
	end
	for _, s in ipairs({ was, span }) do
		if s[2] > s[1] then
			place(v, s[1], math.min(s[2], api.nvim_buf_line_count(v.buf)))
		end
	end
end

-- Lays out again the blocks on rows [top, bottom] of the view whose rows went into a closed fold of
-- the window, or came out of one. nvim draws them next, and a fold changes no row's height but its
-- own. The window can draw a table's top border on its last row, and none of the table's own.
---@param v markdown_style.View
local function sync_folds(v, top, bottom)
	for _, u in pairs(docs[v.buf].units) do
		local first = u.blank and u.first - 1 or u.first
		if not u.h and first <= bottom and u.last >= top and folded(v.win, u) ~= v.folded[u] then
			place(v, u.first, u.last + 1)
		end
	end
end

-- Reads the changed rows of buf and lays them out in every window that shows it. A typed key adds
-- rows to its line only below the text row it types on, so the cursor's row stays in the window;
-- when a segment break moves the cursor into the new rows, nvim scrolls them in as it draws
-- (design.md 空きセルと予約行, the insertrows scenario).
local function update(buf)
	local first, last = read(buf)
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		local v, whole = view_of(win)
		if v and not whole and first then
			place(v, first, last)
		end
	end
end

-- Lays the view out for nvim's next measure of its rows, which comes before the plugin's events:
-- update_topline runs before CursorMoved and TextChanged, and H, L and <C-e> measure in the middle
-- of the command. nvim calls the provider before it measures a row concealed (_on_conceal), and for
-- the cursor's line once the cursor has moved to another line, before it computes the view
-- (_on_conceal_line, from check_cursor_moved). It calls neither for a row it reveals.
-- A reveal changes no row's height, so it is laid out at once, wherever nvim is in its computation.
-- An edit changes heights. Laid out after nvim has measured some rows, it can put the cursor under
-- the window (the insertrows scenario), so it waits for TextChanged. When the revealed rows changed
-- too, nvim is about to compute the view for the cursor's new line, and the edit is laid out with
-- the reveal (the lastrow scenario). Each view keeps the geometry it laid out with, as getwininfo()
-- measures rows.
---@param v markdown_style.View
local function measure(v)
	local first, last
	if docs[v.buf].dirty then
		local span, was = revealed(v.win), v.span
		if span[1] == was[1] and span[2] == was[2] and span.insert == was.insert then
			return
		end
		first, last = read(v.buf)
		for _, win in ipairs(first and vim.fn.win_findbuf(v.buf) or {}) do
			local w = views[win]
			if w and w ~= v and w.buf == v.buf and w.geo then
				place(w, first, last)
			end
		end
	end
	sync_reveal(v, first, last)
end

-- Gives the window a view that is laid out as it is now: its buffer's text, its geometry, and the
-- rows it reveals.
local function sync(win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local buf = api.nvim_win_get_buf(win)
	if docs[buf] and pending(buf) then
		update(buf)
	end
	local v = view_of(win)
	if v then
		sync_reveal(v)
	elseif views[win] then
		forget(win)
	end
end

local function sync_all()
	for _, win in ipairs(api.nvim_list_wins()) do
		sync(win)
	end
end

-- ------------------------------------------------------------------ gj and gk

-- nvim's gj and gk step over the screen rows of a line in cells of its virtual columns, and leave
-- the cursor on the line's chars when a row holds only chunks: a heading's reserved row, its rule,
-- the blank rows that keep a line's rows, the rows of a diagram under its closing fence. There each
-- press moves the cursor along its row, or not at all. The motion repeats until the cursor reaches
-- another line or screen row, at most once for each row of the cursor's line (design.md 折り返し).
-- In Operator-pending mode, the cursor's move is the motion, exclusive as nvim's own. With fewer rows
-- left than its count, it drops the operator, as nvim's own does.
local function screen_move(keys)
	local function at()
		local view = vim.fn.winsaveview()
		return table.concat({ view.lnum, vim.fn.winline(), view.topline, view.skipcol }, ":")
	end
	local pending = api.nvim_get_mode().mode:find("^no")
	for _ = 1, vim.v.count1 do
		local before = at()
		local row = api.nvim_win_get_cursor(0)[1] - 1
		for _ = 1, api.nvim_win_text_height(0, { start_row = row, end_row = row }).all + 1 do
			vim.cmd("normal! " .. keys)
			if at() ~= before then
				break
			end
		end
		if pending and at() == before then
			-- nvim drops the operator of a mapping whose function gives an error. An empty one shows
			-- nothing.
			api.nvim_echo({ { "" } }, false, { err = true })
			return
		end
	end
end

local MOVES, MODES = { "gj", "gk" }, { "n", "x", "o" }

-- Whether the plugin maps gj and gk in the buffers it lays out (setup's keymaps).
local keymaps = true

local function map_moves(buf)
	if not keymaps then
		return
	end
	for _, keys in ipairs(MOVES) do
		vim.keymap.set(MODES, keys, function()
			screen_move(keys)
		end, { buffer = buf, desc = "markdown_style: " .. keys .. " over the rows the plugin adds" })
	end
end

local function unmap_moves(buf)
	if not keymaps then
		return
	end
	for _, keys in ipairs(MOVES) do
		for _, mode in ipairs(MODES) do
			pcall(vim.keymap.del, mode, keys, { buffer = buf })
		end
	end
end

-- ------------------------------------------------------------------ buffers

-- Lets a buffer that a window shows hold images, once image-preview.nvim's API is there. Not a
-- buffer with a 'buftype', as LSP hover and completion docs: they come up at each key, and the GUI
-- would load their images and fetch their URLs each time. Nor one that no window showed: bufload()
-- alone loads no image (design.md 画像). Every row waits to be read.
local function start_images(buf)
	local d = docs[buf]
	if d.images or not image.api() or vim.bo[buf].buftype ~= "" or #vim.fn.win_findbuf(buf) == 0 then
		return
	end
	d.images = { rows = {}, held = {} }
	d.dirty = { 0, api.nvim_buf_line_count(buf) }
end

-- Rows [first, last) of buf take other rows with no change of their text: an image's cells
-- changed, or the buffer let its images go. They wait to be read with the rows an edit changed, and
-- the next redraw reads them and lays them out in every window (on_start), as a doc is laid out
-- only as read. An image can change in the middle of a read, while nvim measures a row: the read
-- holds the image again and image-preview.nvim finds its file gone (imagefloatmeasure).
-- flush = false: drawing now would measure rows inside that read.
local function relay(buf, first, last)
	local d = docs[buf]
	local dirty = d.dirty or { first, last }
	d.dirty = { math.min(dirty[1], first), math.max(dirty[2], last) }
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		api.nvim__redraw({ win = win, valid = true, flush = false })
	end
end

-- Shows the image whose syntax holds the cursor in a float, and returns whether the cursor is on an
-- image (design.md 画像を自然な大きさで見る).
function M.show_image()
	local win = api.nvim_get_current_win()
	local buf = api.nvim_win_get_buf(win)
	local d = docs[buf]
	if not d or not d.images then
		return false
	end
	if pending(buf) then
		update(buf)
	end
	local cursor = api.nvim_win_get_cursor(win)
	local t, src, img = image.at(buf, d.images, cursor[1] - 1, cursor[2])
	if not t then
		return false
	end
	float.show(win, t.dest, src, img)
	return true
end

local function detach(buf)
	local d = docs[buf]
	if d and d.images then
		image.release_all(buf, d.images)
	end
	docs[buf] = nil
	api.nvim_clear_autocmds({ group = group, buffer = buf })
	if api.nvim_buf_is_valid(buf) then
		unmap_moves(buf)
	end
	for win, v in pairs(views) do
		if v.buf == buf then
			forget(win)
		end
	end
	options.detach(buf)
	if api.nvim_buf_is_valid(buf) then
		api.nvim__buf_set_conceal_provider(buf, false)
	end
end

local function attach(buf)
	if docs[buf] or not tree.supports(buf) then
		return
	end
	local d = { units = {}, items = {}, texts = {}, dirty = { 0, api.nvim_buf_line_count(buf) } }
	docs[buf] = d
	start_images(buf)
	options.attach(buf)
	api.nvim__buf_set_conceal_provider(buf, true)
	map_moves(buf)
	highlight(buf)
	api.nvim_buf_attach(buf, false, {
		on_lines = function(_, _, _, first, last_old, last_new)
			-- A detached buffer, or one attached again since, stops this callback.
			if docs[buf] ~= d then
				return true
			end
			on_lines(buf, first, last_old, last_new)
		end,
		on_reload = function()
			-- nvim replaced every row, and left the marks of the old rows where they were.
			if docs[buf] == d then
				for win, v in pairs(views) do
					if v.buf == buf then
						forget(win)
					end
				end
				d.units, d.items, d.texts, d.dirty = {}, {}, {}, { 0, api.nvim_buf_line_count(buf) }
				if d.images then
					d.images.rows = {}
				end
				update(buf)
			end
		end,
		-- nvim calls this before it unloads the buffer, which is still valid.
		on_detach = function()
			if docs[buf] == d then
				detach(buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
		group = group,
		buffer = buf,
		callback = function()
			update(buf)
		end,
	})
	update(buf)
end

-- oil.nvim's preview starts treesitter on a buffer with no filetype. The one event that the start
-- fires, Syntax, comes before the highlighter is active (design.md 見出しを見つける).
local function highlighted_markdown(buf)
	local highlighter = vim.treesitter.highlighter.active[buf]
	return vim.bo[buf].filetype == "" and highlighter ~= nil and highlighter.tree:lang() == "markdown"
end

-- The options that change how a window wraps or reveals a line (screen.geo, revealed).
local OPTIONS = {
	"number",
	"relativenumber",
	"signcolumn",
	"foldcolumn",
	"showbreak",
	"breakindent",
	"breakindentopt",
	"linebreak",
	"wrap",
	"numberwidth",
	"breakat",
	"cpoptions",
	"statuscolumn",
	"conceallevel",
	"concealcursor",
	"formatlistpat",
	"tabstop",
	"vartabstop",
	"ambiwidth",
	"emoji",
	"listchars",
	"list",
	"display",
}

---@param opts { scale: boolean, keymaps: boolean }
function M.start(opts)
	scale, keymaps = opts.scale, opts.keymaps
	style.define(scale)
	api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = function()
			style.define(scale)
		end,
	})
	api.nvim_create_autocmd("FileType", {
		group = group,
		callback = function(args)
			if args.match == "markdown" then
				attach(args.buf)
				if docs[args.buf] then
					options.add_quote(args.buf)
					highlight(args.buf)
				end
			elseif docs[args.buf] then
				detach(args.buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
		group = group,
		callback = function(args)
			local win = api.nvim_get_current_win()
			local buf = api.nvim_win_get_buf(win)
			if docs[buf] then
				-- In WinNew, the previous window is the one that the new window came from.
				options.window(win, args.event == "WinNew" and vim.fn.win_getid(vim.fn.winnr("#")) or nil)
				highlight(buf)
				start_images(buf)
			elseif highlighted_markdown(buf) then
				attach(buf)
			end
			sync(win)
		end,
	})
	api.nvim_create_autocmd({ "WinResized", "VimResized", "WinEnter" }, {
		group = group,
		callback = sync_all,
	})
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = OPTIONS,
		callback = sync_all,
	})
	-- In insert mode, the row right below a table reveals it (design.md 表), but nvim redraws
	-- nothing when only the mode changes.
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		callback = function()
			local v = views[api.nvim_get_current_win()]
			if v and v.geo and v.buf == api.nvim_get_current_buf() then
				-- Keys typed ahead change the text with no TextChangedI. A unit laid out before it
				-- is read again can take other rows than it will: read it first, before nvim puts
				-- the cursor in view.
				if docs[v.buf].dirty then
					update(v.buf)
				end
				sync_reveal(v)
			end
		end,
	})
	-- A buffer that gets a 'buftype' lets its images go and lays out every row without them, as one
	-- that has it from the start holds none. Back to none, it may hold them (design.md 画像).
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = "buftype",
		callback = function()
			local buf = api.nvim_get_current_buf()
			local d = docs[buf]
			if d and d.images and vim.bo[buf].buftype ~= "" then
				image.release_all(buf, d.images)
				d.images = nil
				relay(buf, 0, api.nvim_buf_line_count(buf))
			elseif d then
				start_images(buf)
			end
		end,
	})
	-- A URL read while typing waits for normal mode: the commands that <C-o> and <C-r> run come back
	-- to insert mode. The rows typed last are read first, so that a URL typed halfway is let go of,
	-- not fetched. Not InsertLeave: <C-c> leaves insert mode without it (design.md 画像).
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		pattern = "*:n",
		callback = function()
			for buf, d in pairs(docs) do
				if d.images then
					update(buf)
					if image.hold_waiting(buf, d.images) then
						relay(buf, 0, api.nvim_buf_line_count(buf))
					end
				end
			end
		end,
	})
	-- :cd draws nothing, and a buffer with no name reads its relative paths from the new directory.
	api.nvim_create_autocmd("DirChanged", {
		group = group,
		callback = function()
			for buf in pairs(docs) do
				update(buf)
			end
		end,
	})
	-- image-preview.nvim tells that an image's cells changed: the GUI answered, the file changed, or
	-- the cell size did. The tables whose rows name it are placed again before the old id goes.
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = "ImagePreviewChanged",
		callback = function(args)
			local src = type(args.data) == "table" and args.data.src
			for buf, d in pairs(docs) do
				local first, last = math.huge, -1
				for row, refs in pairs(d.images and d.images.rows or {}) do
					if image.names(refs, src) then
						first, last = math.min(first, row), math.max(last, row + 1)
					end
				end
				if last >= 0 then
					relay(buf, first, last)
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			forget(tonumber(args.match))
		end,
	})
	-- nvim calls these for the rows of a buffer that attach() enabled (nvim__buf_set_conceal_provider).
	local function on_conceal(_, win, buf)
		local v = views[win]
		if v and v.buf == buf and v.geo then
			screen.measuring = true
			local ok, err = pcall(measure, v)
			screen.measuring = false
			if not ok then
				error(err, 0)
			end
		end
	end
	api.nvim_set_decoration_provider(api.nvim_create_namespace("markdown_style.provider"), {
		-- nvim can draw before TextChanged: after an API change to a buffer that is not the current
		-- one, `:normal! x | redraw`, the completion menu. And a highlighter can change with no event.
		on_start = function()
			for buf in pairs(docs) do
				highlight(buf)
				if pending(buf) then
					update(buf)
				end
			end
		end,
		_on_conceal = on_conceal,
		_on_conceal_line = on_conceal,
		-- The rows nvim reveals follow the cursor, the mode, the Visual area and the window, and
		-- 'incsearch' moves the cursor to a match only while nvim draws. A reveal changes no row's
		-- height, so laying it out here moves no row.
		on_win = function(_, win, _, top, bottom)
			local v = views[win]
			if v and v.buf == api.nvim_win_get_buf(win) and v.geo then
				sync_reveal(v)
				sync_folds(v, top, bottom)
			end
		end,
		-- A window's width can change with no event, as when 'signcolumn' is auto and a sign comes,
		-- and so can the cells of chars (setcellwidths()). Laid out here, the rows are drawn again
		-- before the flush. A window can close with no event too (:noautocmd close): the views of
		-- the windows that are gone are forgotten here, and their marks with them.
		on_end = function()
			for win in pairs(views) do
				if not api.nvim_win_is_valid(win) then
					forget(win)
				end
			end
			for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
				if views[win] or docs[api.nvim_win_get_buf(win)] then
					view_of(win)
				end
			end
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
