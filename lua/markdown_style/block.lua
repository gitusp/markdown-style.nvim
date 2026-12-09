-- The blocks that the plugin draws in place of their rows: how each kind draws, which rows reveal
-- it, and the row that carries it (design.md 描くブロック).
local inline = require("markdown_style.inline")
local mermaid = require("markdown_style.mermaid")
local pipe_table = require("markdown_style.pipe_table")
local reveal = require("markdown_style.reveal")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.BlockSpan
---@field kind "table"|"mermaid" Its key in kinds.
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
			return reveal.rows(win, span.first, ctx.letter == "i" and span.last + 1 or span.last, ctx)
		end,
		draw = function(buf, span, room)
			return pipe_table.draw(pipe_table.read(buf, span, room.refs), room.width, room.height)
		end,
	},
	-- The closing fence ends the block: nothing typed below it joins the block (design.md mermaid).
	mermaid = {
		reveal = function(win, span, ctx)
			return reveal.rows(win, span.first, span.last, ctx)
		end,
		draw = function(buf, span, room)
			return mermaid.draw(mermaid.rows(buf, span), room.width)
		end,
	},
}

-- The row that carries the drawn block (design.md 描くブロック). nvim draws no virt_lines of a
-- hidden row, so the carrier is never a row that the markdown highlights hide, as they hide the
-- rows of a code fence. The first of these rows that qualifies carries the block:
-- 1. The row right below the block, when it is not another block's row, which the plugin hides
--    when it draws that block. The drawing hangs above the row.
-- 2. Else the lowest of the block's rows after its first that fits one screen row of `width`
--    cells. The fit is judged before conceal, because nvim counts a row's height from its
--    unconcealed width. The plugin hides the block's other rows, hangs the drawing above this row,
--    and lays its last line over the row to cover the row's text. The lowest row leaves the fewest
--    hidden rows below the drawing, and a topline on one of them can go back on <C-e>.
-- 3. Else the row right above the block, when it is not another block's row. The drawing hangs
--    below the row, as filler of the block's hidden first row, which <C-e> mishandles (#69). It
--    keeps drawn a block that no row can carry otherwise, such as an aligned table wider than the
--    window that ends the buffer.
-- Nil when none qualifies: the block shows as source.
---@param span markdown_style.BlockSpan
---@param taken fun(row: integer): boolean Whether the row is a row of another block.
---@param width number The cells of a screen row: math.huge when the window does not wrap.
---@return integer?
function M.carrier(buf, span, taken, width)
	local parsed = tree.parse(buf)
	local function shown(row)
		local found = { conceal = {}, hl = {} }
		if parsed and vim.treesitter.highlighter.active[buf] then
			inline.add(found, parsed, "markdown", buf, row)
		end
		return not found.lines
	end
	local below = span.last + 1
	if below < vim.api.nvim_buf_line_count(buf) and not taken(below) and shown(below) then
		return below
	end
	for row = span.last, span.first + 1, -1 do
		local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
		if vim.fn.strdisplaywidth(line) <= width and shown(row) then
			return row
		end
	end
	local above = span.first - 1
	if above >= 0 and not taken(above) and shown(above) then
		return above
	end
end

return M
