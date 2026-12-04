-- Finds the markers of `-` and `*` list items with treesitter (design.md リストの記号).
local M = {}

---@class markdown_style.Bullet The marker of a `-` or `*` list item that is not a task item.
---@field row integer
---@field col integer The byte of the marker char.
---@field depth integer The lists that hold the item, its own included: 1 for a top-level list.

local query ---@type vim.treesitter.Query?

-- The bullets on rows [first, last).
---@return markdown_style.Bullet[]
function M.find(buf, first, last)
	local found = {}
	local parser = vim.treesitter.get_parser(buf, "markdown", { error = false })
	if not parser then
		return found
	end
	query = query or vim.treesitter.query.parse("markdown", "[(list_marker_minus) (list_marker_star)] @marker")
	for _, node in query:iter_captures(parser:parse()[1]:root(), buf, first, last) do
		local row, col = node:start()
		-- GitHub draws no bullet on a task item.
		local task = node:next_sibling()
		if row >= first and row < last and not (task and task:type():match("^task_list_marker_")) then
			local depth = 0
			local parent = node:parent()
			while parent do
				depth = depth + (parent:type() == "list" and 1 or 0)
				parent = parent:parent()
			end
			-- The marker node holds the spaces after the marker char, and can hold the indent before
			-- it (design.md リストの記号).
			col = col + vim.treesitter.get_node_text(node, buf):find("%S") - 1
			found[#found + 1] = { row = row, col = col, depth = depth }
		end
	end
	return found
end

return M
