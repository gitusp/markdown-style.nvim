-- The links of markdown buffers: where each starts, the icon it draws, and the < and > of an
-- autolink (design.md リンク).
local style = require("markdown_style.style")

local M = {}

---@class markdown_style.Link
---@field row integer
---@field col integer The byte where the link starts. The icon goes before it.
---@field icon string The icon and its space, from style.links.
---@field brackets integer[]? For an autolink, the bytes of its `<` and `>` on `row`, which the plugin hides.

local link_query ---@type vim.treesitter.Query?

-- The kind of a link's icon: by its node, then by its destination, as render-markdown.nvim reads
-- `^http`. A reference link names no destination of its own.
---@param node TSNode
---@return "email"|"web"|"link"
local function kind(node, text)
	if node:type() == "email_autolink" then
		return "email"
	end
	local dest
	if node:type() == "uri_autolink" then
		dest = vim.treesitter.get_node_text(node, text):sub(2, -2)
	end
	for child in node:iter_children() do
		if child:type() == "link_destination" then
			dest = vim.treesitter.get_node_text(child, text)
		end
	end
	return dest and dest:find("^http") and "web" or "link"
end

-- The first byte of a `](`, a `][` or a `<` in s, or nil. A link's `]` comes right before its `(`
-- or its label's `[`, and an autolink is on one row, so a row or a text with none holds no link. A
-- task's `[ ]` is no link.
function M.mark(s)
	return s:find("%][%[(]") or s:find("<", 1, true)
end

-- The links of inline text, parsed alone with markdown_inline, in the order of the text. Their rows
-- and columns are relative to the paragraph, heading text or table cell.
---@return markdown_style.Link[]
function M.read(text, root)
	local found = {}
	if not M.mark(text) then
		return found
	end
	link_query = link_query
		or vim.treesitter.query.parse(
			"markdown_inline",
			"[(inline_link) (full_reference_link) (collapsed_reference_link) (uri_autolink) (email_autolink)] @link"
		)
	for _, link in link_query:iter_captures(root, text) do
		local r, c, _, ec = link:range()
		local l = { row = r, col = c, icon = style.links[kind(link, text)] }
		if link:type():find("_autolink$") then
			l.brackets = { c, ec - 1 }
		end
		found[#found + 1] = l
	end
	return found
end

return M
