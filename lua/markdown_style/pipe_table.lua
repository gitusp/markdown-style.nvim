-- Finds pipe tables with treesitter, reads their cells, picks the row that carries a drawn table,
-- and draws tables framed by box-drawing lines (design.md 表).
local inline = require("markdown_style.inline")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.TableSpan
---@field first integer
---@field last integer The last row, inclusive.

---@class markdown_style.Glyph A grapheme as the drawn table shows it, after conceal.
---@field text string
---@field w integer The cells it takes.
---@field hl string[] The groups nvim's highlighter gives it, stacked, the highest last.

---@alias markdown_style.Align "left"|"right"|"center"

---@class markdown_style.TableModel
---@field align markdown_style.Align[] One per cell of the delimiter row: the columns.
---@field rows markdown_style.Glyph[][][] Rows, then cells, then glyphs. The header row comes
---first, and the delimiter row is left out. Every row has one cell per column.

-- The markdown tree's capture on a header cell. nvim stacks it below the cell's inline captures.
local HEADER = "@markup.heading.markdown"

local query ---@type vim.treesitter.Query?

---@return fun(): integer, TSNode
local function tables(root, buf, first, last)
	query = query or vim.treesitter.query.parse("markdown", "(pipe_table) @table")
	return query:iter_captures(root, buf, first, last)
end

-- The tables that reach into rows [first, last), by first row.
---@return table<integer, markdown_style.TableSpan>
function M.find(buf, first, last)
	local found = {}
	local parsed = tree.parse(buf)
	if not parsed then
		return found
	end
	for _, node in tables(parsed:root(), buf, math.max(first, 0), last) do
		local top, _, bottom, col = node:range()
		-- A table ends at column 0 of the row after its last row.
		local span = { first = top, last = col == 0 and bottom - 1 or bottom }
		if span.first < last and span.last >= first then
			found[span.first] = span
		end
	end
	return found
end

-- In `x || y`, treesitter puts the second `|` under the first, or under an ERROR node, so the whole
-- subtree counts, but not a cell's text.
local function bars(node, found)
	for child in node:iter_children() do
		if child:type() == "|" and not child:named() then
			found[#found + 1] = select(2, child:start())
		end
		if child:type() ~= "pipe_table_cell" then
			bars(child, found)
		end
	end
	return found
end

---@return string[]
local function cell_texts(line, node)
	local _, from, _, to = node:range()
	local cols = bars(node, {})
	table.sort(cols)
	local edges = { from - 1 }
	vim.list_extend(edges, cols)
	edges[#edges + 1] = to
	local texts = {}
	for i = 1, #edges - 1 do
		local text = vim.trim(line:sub(edges[i] + 2, edges[i + 1]))
		local edge = i == 1 or i == #edges - 1
		if text ~= "" or not edge then
			texts[#texts + 1] = text
		end
	end
	return texts
end

---@type table<string, markdown_style.Glyph[]>
local memo, memoized, MEMO = {}, 0, 4096

---@param under string[] Groups that stack below the text's own.
---@return markdown_style.Glyph[]
local function glyphs(text, under)
	local key = table.concat(under, ",") .. "|" .. text
	if memo[key] then
		return memo[key]
	end
	local read = inline.read(text)
	local found = {}
	local s = 0
	for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
		local hidden
		for _, r in ipairs(read.conceal) do
			if s >= r.s and s < r.e then
				hidden = r
			end
		end
		local drawn = not hidden and ch or hidden.char ~= "" and s == hidden.s and hidden.char
		if drawn then
			local hl = vim.list_extend({}, under)
			for _, c in ipairs(read.hl) do
				if s >= c.s and s < c.e then
					hl[#hl + 1] = c.hl
				end
			end
			found[#found + 1] = { text = drawn, w = vim.api.nvim_strwidth(drawn), hl = hl }
		end
		s = s + #ch
	end
	if memoized >= MEMO then
		memo, memoized = {}, 0
	end
	memo[key], memoized = found, memoized + 1
	return found
end

-- The cells of the table on span, or nil when no table starts on its first row.
---@param span markdown_style.TableSpan
---@return markdown_style.TableModel?
function M.read(buf, span)
	local parsed = tree.parse(buf)
	local node
	if parsed then
		for _, n in tables(parsed:root(), buf, span.first, span.first + 1) do
			if n:start() == span.first then
				node = n
			end
		end
	end
	if not node then
		return nil
	end
	local lines = vim.api.nvim_buf_get_lines(buf, span.first, span.last + 1, false)
	local model = { align = {}, rows = {} }
	local rows = {}
	for child in node:iter_children() do
		local kind = child:type()
		if kind == "pipe_table_delimiter_row" then
			for cell in child:iter_children() do
				if cell:type() == "pipe_table_delimiter_cell" then
					local left, right = false, false
					for c in cell:iter_children() do
						left = left or c:type() == "pipe_table_align_left"
						right = right or c:type() == "pipe_table_align_right"
					end
					model.align[#model.align + 1] = left and right and "center" or right and "right" or "left"
				end
			end
		elseif kind == "pipe_table_header" or kind == "pipe_table_row" then
			local under = kind == "pipe_table_header" and { HEADER } or {}
			rows[#rows + 1] = { texts = cell_texts(lines[child:start() - span.first + 1], child), under = under }
		end
	end
	for _, r in ipairs(rows) do
		local cells = {}
		for c = 1, #model.align do
			cells[c] = glyphs(r.texts[c] or "", r.under)
		end
		model.rows[#model.rows + 1] = cells
	end
	return model
end

-- The row that carries the drawn table's virt_lines, and whether they go above it: the row below
-- the table, else the row above (design.md 表). nvim draws no virt_lines of a row it hides, and
-- the markdown highlights hide the rows of a code fence. Nil when neither row is there and drawn.
---@param span markdown_style.TableSpan
---@return integer?, boolean?
function M.anchor(buf, span)
	local parsed = tree.parse(buf)
	local count = vim.api.nvim_buf_line_count(buf)
	for _, a in ipairs({ { span.last + 1, true }, { span.first - 1, false } }) do
		local row = a[1]
		if row >= 0 and row < count then
			local found = { conceal = {}, hl = {} }
			if parsed and vim.treesitter.highlighter.active[buf] then
				inline.add(found, parsed, "markdown", buf, row)
			end
			if not found.lines then
				return row, a[2]
			end
		end
	end
end

---@param model markdown_style.TableModel
---@return integer[]?
local function fit(model, width)
	local widths, floors = {}, {}
	local total = 1
	for c = 1, #model.align do
		widths[c], floors[c] = 1, 1
		for _, row in ipairs(model.rows) do
			local w = 0
			for _, g in ipairs(row[c]) do
				w = w + g.w
				floors[c] = math.max(floors[c], g.w)
			end
			widths[c] = math.max(widths[c], w)
		end
		total = total + widths[c] + 3
	end
	while total > width do
		local widest
		for c = 1, #widths do
			if widths[c] > floors[c] and (not widest or widths[c] > widths[widest]) then
				widest = c
			end
		end
		if not widest then
			return nil
		end
		widths[widest] = widths[widest] - 1
		total = total - 1
	end
	return widths
end

---@param cell markdown_style.Glyph[]
---@return { glyphs: markdown_style.Glyph[], w: integer }[]
local function wrap(cell, width)
	local lines = { { glyphs = {}, w = 0 } }
	for _, g in ipairs(cell) do
		local line = lines[#lines]
		if line.w + g.w > width and #line.glyphs > 0 then
			line = { glyphs = {}, w = 0 }
			lines[#lines + 1] = line
		end
		line.glyphs[#line.glyphs + 1] = g
		line.w = line.w + g.w
	end
	return lines
end

local function push(chunks, text, hl)
	local last = chunks[#chunks]
	if last and vim.deep_equal(last[2], hl) then
		last[1] = last[1] .. text
	else
		chunks[#chunks + 1] = { text, hl }
	end
end

local function border(widths, left, middle, right)
	local parts = {}
	for c, w in ipairs(widths) do
		parts[c] = string.rep("─", w + 2)
	end
	return { { left .. table.concat(parts, middle) .. right, style.rule } }
end

-- The table as virt_lines that take at most `width` cells, or nil when it cannot fit.
---@param model markdown_style.TableModel
---@return {[1]: string, [2]: (string|string[])?}[][]?
function M.draw(model, width)
	local widths = fit(model, width)
	if not widths then
		return nil
	end
	local lines = { border(widths, "┌", "┬", "┐") }
	for r, row in ipairs(model.rows) do
		local wrapped, height = {}, 1
		for c, cell in ipairs(row) do
			wrapped[c] = wrap(cell, widths[c])
			height = math.max(height, #wrapped[c])
		end
		for k = 1, height do
			local chunks = { { "│", style.rule } }
			for c, w in ipairs(widths) do
				local line = wrapped[c][k] or { glyphs = {}, w = 0 }
				local extra = w - line.w
				local before = model.align[c] == "right" and extra
					or model.align[c] == "center" and math.floor(extra / 2)
					or 0
				push(chunks, string.rep(" ", 1 + before))
				for _, g in ipairs(line.glyphs) do
					push(chunks, g.text, #g.hl > 0 and g.hl or nil)
				end
				push(chunks, string.rep(" ", extra - before + 1))
				push(chunks, "│", style.rule)
			end
			lines[#lines + 1] = chunks
		end
		if r < #model.rows then
			lines[#lines + 1] = border(widths, "├", "┼", "┤")
		end
	end
	lines[#lines + 1] = border(widths, "└", "┴", "┘")
	return lines
end

return M
