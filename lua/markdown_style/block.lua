-- The blocks that the plugin draws in place of their rows: how each kind draws, which rows reveal
-- it, and the row that carries it (design.md 描くブロック).
local inline = require("markdown_style.inline")
local mermaid = require("markdown_style.mermaid")
local pipe_table = require("markdown_style.pipe_table")
local reveal = require("markdown_style.reveal")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.BlockSpan
---@field kind "table"|"mermaid"|"rule" Its key in kinds.
---@field first integer
---@field last integer The last row, inclusive.
---@field cols integer[] By row from first: the byte where the block starts on the row, after the
---`> ` or the indent of the block quote or list item that holds the block.

---@alias markdown_style.VirtLines {[1]: string, [2]: (string|string[])?}[][]

---@class markdown_style.BlockRoom What a block's drawing may take in a window.
---@field width integer The window's text width.
---@field height integer The rows that an image in a table cell may take (design.md 表).
---@field refs table<integer, markdown_style.ImageRef[]>? The buffer's images by row, nil when the
---buffer holds none.

---@class markdown_style.BlockKind
---@field reveal fun(win: integer, span: markdown_style.BlockSpan, ctx: markdown_style.Reveal): boolean
---Whether the window reveals the block: it shows as source there.
---@field draw fun(buf: integer, span: markdown_style.BlockSpan, room: markdown_style.BlockRoom): markdown_style.VirtLines?
---The block as virt_lines, or nil when it shows as source. A table fits in the room's width, its
---cells' images included. A diagram wraps its texts to fit, and nvim cuts at the window's right edge
---one that does not fit even so (design.md mermaid).

---@type table<string, markdown_style.BlockKind>
M.kinds = {
	table = {
		-- In insert mode, the row right below a table counts as one of its rows: what is typed there
		-- joins the table (design.md 表).
		reveal = function(win, span, ctx)
			return reveal.conceal_lines(win, span.first, ctx.letter == "i" and span.last + 1 or span.last, ctx)
		end,
		draw = function(buf, span, room)
			return pipe_table.draw(pipe_table.read(buf, span, room.refs), room.width, room.height)
		end,
	},
	-- The closing fence ends the block: nothing typed below it joins the block (design.md mermaid).
	mermaid = {
		reveal = function(win, span, ctx)
			return reveal.conceal_lines(win, span.first, span.last, ctx)
		end,
		draw = function(buf, span, room)
			return mermaid.draw(mermaid.rows(buf, span), room.width)
		end,
	},
	-- A thematic break draws as a rule across the window's text width, after the `> ` or the indent
	-- that the row keeps (design.md 区切り線).
	rule = {
		reveal = function(win, span, ctx)
			return reveal.conceal_lines(win, span.first, span.last, ctx)
		end,
		draw = function(buf, span, room)
			local prefix = vim.api.nvim_buf_get_text(buf, span.first, 0, span.first, span.cols[1], {})[1]
			local line = {}
			for i, text in ipairs(vim.split(prefix, ">", { plain = true })) do
				if i > 1 then
					line[#line + 1] = { ">", style.quote_mark }
				end
				if text ~= "" then
					line[#line + 1] = { text }
				end
			end
			-- Read at each draw: 'ambiwidth' double or setcellwidths() can widen ─ (design.md 区切り線).
			local dash = vim.api.nvim_strwidth("─")
			local n = math.floor((room.width - vim.fn.strdisplaywidth(prefix)) / dash)
			line[#line + 1] = { string.rep("─", math.max(n, 0)), style.rule }
			return { line }
		end,
	},
}

-- The row that carries the drawn block (design.md 描くブロック). nvim draws no virt_lines of a
-- hidden row, so the carrier is never a row that the markdown highlights hide, as they hide the
-- rows of a code fence. The first of these rows that qualifies carries the block:
-- 1. The block's own row, when the block is one row that nvim draws in one screen row of the
--    window. The drawing lays over the row and hides no row, as a thematic break's rule does
--    (design.md 区切り線).
-- 2. Else the row right below the block, when it is not taken. The drawing hangs above the row.
-- 3. Else the lowest of the block's rows after its first that nvim draws in one screen row of the
--    window, its hidden text left out. The plugin hides the block's other rows, hangs the drawing
--    above this row, and lays its last line over the row to cover the row's text. The lowest row
--    leaves the fewest hidden rows below the drawing, and a topline on one of them can go back on
--    <C-e>.
-- 4. Else the row right above the block, when it is not taken. The drawing hangs below the row, as
--    filler of the block's hidden first row, which <C-e> mishandles (#69). It keeps drawn a block
--    that no row can carry otherwise, such as an aligned table wider than the window that ends the
--    buffer.
-- Nil when none qualifies: the block shows as source.
---@param span markdown_style.BlockSpan
---@param taken fun(row: integer): boolean Whether the row is a row of another block, which the
---plugin hides when it draws that block, or a row in a closed fold of the window, whose virt_lines
---nvim does not draw.
---@param win integer The window that draws the block.
---@return integer?
function M.carrier(buf, span, taken, win)
	local parsed = tree.parse(buf)
	local function shown(row)
		local found = { conceal = {}, hl = {} }
		if vim.treesitter.highlighter.active[buf] then
			inline.add(found, parsed, "markdown", buf, row)
		end
		return not found.lines
	end
	local function one_screen_row(row)
		return shown(row) and vim.api.nvim_win_text_height(win, { start_row = row, end_row = row, start_vcol = 0 }).all == 1
	end
	if span.first == span.last and one_screen_row(span.first) then
		return span.first
	end
	local below = span.last + 1
	if below < vim.api.nvim_buf_line_count(buf) and not taken(below) and shown(below) then
		return below
	end
	for row = span.last, span.first + 1, -1 do
		if one_screen_row(row) then
			return row
		end
	end
	local above = span.first - 1
	if above >= 0 and not taken(above) and shown(above) then
		return above
	end
end

return M
