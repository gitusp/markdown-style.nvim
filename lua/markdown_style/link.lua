-- The links of markdown buffers: where each starts, the icon it draws, the < and > of an autolink,
-- and the bytes of its text that the plugin underlines (design.md リンク).
local api = vim.api
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.Link
---@field row integer
---@field col integer The byte where the link starts. The icon goes before it.
---@field icon string The icon and its space, from style.links.
---@field brackets integer[]? For an autolink, the bytes of its `<` and `>` on `row`, which the plugin hides.
---@field spans integer[][] The bytes of its text that the plugin underlines, one `{row, s, e}` per
---row: bytes [s, e) of that row. Its rows count like `row`.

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
local function mark(s)
	return s:find("%][%[(]") or s:find("<", 1, true)
end

-- The bytes of a link's text from (sr, sc) to (er, ec) of lines, one span per row. A row after the
-- first starts at its first non-blank byte, past the spaces that stand for a block continuation,
-- and a row before the last ends after its last non-blank byte (design.md リンク).
---@param lines string[] The rows of the text.
---@return integer[][]
local function spans(lines, sr, sc, er, ec)
	local found = {}
	for row = sr, er do
		local line = lines[row + 1]
		local s = row > sr and (line:find("%S") or #line + 1) - 1 or sc
		local e = row < er and #line:match("^(.-)%s*$") or ec
		if s < e then
			found[#found + 1] = { row, s, e }
		end
	end
	return found
end

-- The links of inline text, parsed alone with markdown_inline, in the order of the text. Their rows
-- and columns are those of the text: find reads an (inline) node's text, and the drawn table each
-- cell's (design.md リンク, 表).
---@return markdown_style.Link[]
function M.read(text)
	local found = {}
	if not mark(text) then
		return found
	end
	local root = vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]:root()
	link_query = link_query
		or vim.treesitter.query.parse(
			"markdown_inline",
			"[(inline_link) (full_reference_link) (collapsed_reference_link) (uri_autolink) (email_autolink)] @link"
		)
	local lines = vim.split(text, "\n", { plain = true })
	for _, link in link_query:iter_captures(root, text) do
		local r, c, er, ec = link:range()
		local l = { row = r, col = c, icon = style.links[kind(link, text)], spans = {} }
		-- An autolink's text is between its < and >, on one row. Another link's is its link_text, if
		-- it has one: `[](u)` has none.
		if link:type():find("_autolink$") then
			l.brackets = { c, ec - 1 }
			l.spans = spans(lines, r, c + 1, er, ec - 1)
		else
			for child in link:iter_children() do
				if child:type() == "link_text" then
					l.spans = spans(lines, child:range())
				end
			end
		end
		found[#found + 1] = l
	end
	return found
end

-- The links on rows [first, last). The rows reach to whole (inline) nodes: an edit on one row of a
-- paragraph can make or end a link that starts on another. Returns the rows [lo, hi) it read, and
-- their links by row, in the order of the text.
---@return integer lo, integer hi, table<integer, markdown_style.Link[]> found
function M.find(buf, first, last)
	local found = {}
	local lo, hi = first, math.min(last, api.nvim_buf_line_count(buf))
	if lo >= hi then
		return lo, lo, found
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
		-- The node that holds the byte is the row's (inline) node, if any: a row holds one.
		local col = mark(line)
		local row = lo + i - 1
		local node = col and root:named_descendant_for_range(row, col - 1, row, col - 1)
		-- The links of an ATX heading are the heading layout's: it reads them from the heading text
		-- (design.md リンク).
		if node and node:type() == "inline" and node:parent():type() ~= "atx_heading" and not seen[node:id()] then
			seen[node:id()] = true
			local sr = node:range()
			for _, l in ipairs(M.read(tree.text_of(node, lines, lo))) do
				l.row = sr + l.row
				for _, span in ipairs(l.spans) do
					span[1] = sr + span[1]
				end
				found[l.row] = found[l.row] or {}
				table.insert(found[l.row], l)
			end
		end
	end
	return lo, hi, found
end

return M
