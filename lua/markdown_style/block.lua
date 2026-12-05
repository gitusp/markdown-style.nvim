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

---@class markdown_style.BlockKind
---@field reveal fun(wins: integer[], span: markdown_style.BlockSpan, ctx: markdown_style.Reveal): boolean
---Whether one of the windows reveals the block: it shows as source there.
---@field draw fun(buf: integer, span: markdown_style.BlockSpan, width: integer): markdown_style.VirtLines?
---The block as virt_lines, or nil when it shows as source. A table fits in `width` cells. A diagram
---wraps its texts to fit, and nvim cuts at the window's right edge one that does not fit even so
---(design.md mermaid).

---@type table<string, markdown_style.BlockKind>
M.kinds = {
	table = {
		-- In insert mode, the row right below a table counts as one of its rows: what is typed there
		-- joins the table (design.md 表).
		reveal = function(wins, span, ctx)
			return reveal.rows(wins, span.first, ctx.letter == "i" and span.last + 1 or span.last, ctx)
		end,
		draw = function(buf, span, width)
			local model = pipe_table.read(buf, span, width)
			return model and pipe_table.draw(model, width)
		end,
	},
	-- The closing fence ends the block: nothing typed below it joins the block (design.md mermaid).
	mermaid = {
		reveal = function(wins, span, ctx)
			return reveal.rows(wins, span.first, span.last, ctx)
		end,
		draw = function(buf, span, width)
			return mermaid.draw(mermaid.rows(buf, span), width)
		end,
	},
}

-- The row that carries the drawn block's virt_lines, and whether they go above it: the row below
-- the block, else the row above (design.md 描くブロック). nvim draws no virt_lines of a row it
-- hides: the markdown highlights hide the rows of a code fence, and the plugin hides the rows of
-- the blocks it draws. Nil when neither row is there and free.
---@param span markdown_style.BlockSpan
---@param taken fun(row: integer): boolean Whether the row is a row of another block.
---@return integer?, boolean?
function M.anchor(buf, span, taken)
	local parsed = tree.parse(buf)
	local count = vim.api.nvim_buf_line_count(buf)
	for _, a in ipairs({ { span.last + 1, true }, { span.first - 1, false } }) do
		local row = a[1]
		if row >= 0 and row < count and not taken(row) then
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

return M
