-- The links of markdown buffers: where each starts, the icon it draws, and the < and > of an
-- autolink (design.md リンク).
local api = vim.api
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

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

-- Adds to found the links of an (inline) node, parsed alone with markdown_inline, by the row where
-- each starts. lines are the buffer's rows from row `top`.
---@param found table<integer, markdown_style.Link[]>
local function read(node, lines, top, found)
	local text = tree.text_of(node, lines, top)
	local sr = node:range()
	local root = vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]:root()
	link_query = link_query
		or vim.treesitter.query.parse(
			"markdown_inline",
			"[(inline_link) (full_reference_link) (collapsed_reference_link) (uri_autolink) (email_autolink)] @link"
		)
	for _, link in link_query:iter_captures(root, text) do
		local r, c, _, ec = link:range()
		local row = sr + r
		local l = { row = row, col = c, icon = style.links[kind(link, text)] }
		if link:type():find("_autolink$") then
			l.brackets = { c, ec - 1 }
		end
		found[row] = found[row] or {}
		table.insert(found[row], l)
	end
end

-- The links on rows [first, last). The rows reach to whole (inline) nodes: an edit on one row of a
-- paragraph can make or end a link that starts on another. Returns the rows [lo, hi) it read, and
-- their links by row, in the order of the text.
---@return integer lo, integer hi, table<integer, markdown_style.Link[]> found
function M.find(buf, first, last)
	local found = {}
	local lo, hi = first, math.min(last, api.nvim_buf_line_count(buf))
	if lo >= hi then
		return lo, math.max(lo, hi), found
	end
	local root = tree.parse(buf):root()
	-- Only an (html_block) shares a row with another node, so no (inline) node reaches out past these.
	for _, row in ipairs({ lo, hi - 1 }) do
		for _, node in ipairs(tree.nodes_on(root, buf, row, row + 1)) do
			if node:type() == "inline" then
				local sr, er = tree.rows_of(node)
				lo, hi = math.min(lo, sr), math.max(hi, er + 1)
			end
		end
	end
	local lines = api.nvim_buf_get_lines(buf, lo, hi, false)
	local seen = {}
	for i, line in ipairs(lines) do
		-- A link's `]` comes right before its `(` or its label's `[`, and an autolink is on one row.
		-- A task's `[ ]` is no link. The node that holds the byte is the row's (inline) node, if any:
		-- a row holds one.
		local col = line:find("%][%[(]") or line:find("<", 1, true)
		local row = lo + i - 1
		local node = col and root:named_descendant_for_range(row, col - 1, row, col - 1)
		-- The links of an ATX heading draw no icon yet.
		if node and node:type() == "inline" and node:parent():type() ~= "atx_heading" and not seen[node:id()] then
			seen[node:id()] = true
			read(node, lines, lo, found)
		end
	end
	return lo, hi, found
end

return M
