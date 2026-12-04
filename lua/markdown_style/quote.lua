-- Finds the > of block quotes with treesitter (design.md 折り返した引用).
local M = {}

local query ---@type vim.treesitter.Query?

-- The bytes of the > that mark block quotes on rows [first, last), by row. A > in a code block
-- that no quote holds is text.
---@return table<integer, integer[]>
function M.find(buf, first, last)
	local found = {}
	local parser = vim.treesitter.get_parser(buf, "markdown", { error = false })
	if not parser then
		return found
	end
	query = query or vim.treesitter.query.parse("markdown", "[(block_quote_marker) (block_continuation)] @prefix")
	for _, node in query:iter_captures(parser:parse()[1]:root(), buf, first, last) do
		local row, col = node:start()
		if row >= first and row < last then
			local cols = found[row] or {}
			found[row] = cols
			-- A continuation holds the > of every quote that goes on, and the indent of a list item.
			for at in vim.treesitter.get_node_text(node, buf):gmatch("()>") do
				cols[#cols + 1] = col + at - 1
			end
		end
	end
	return found
end

return M
