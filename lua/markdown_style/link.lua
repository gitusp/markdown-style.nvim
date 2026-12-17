-- The links of markdown buffers: where each starts, the icon it draws, and the < and > of an
-- autolink (design.md リンク).
local api = vim.api
local inline = require("markdown_style.inline")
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

-- The first byte of a `](`, a `][` or a `<` in s, or nil. A link's `]` comes right before its `(`
-- or its label's `[`, and an autolink is on one row, so a row or a text with none holds no link. A
-- task's `[ ]` is no link.
local function mark(s)
	return s:find("%][%[(]") or s:find("<", 1, true)
end

-- The links of inline text, parsed alone with markdown_inline, in the order of the text. Their rows
-- and columns are those of the text: find reads an (inline) node's text, and the drawn table each
-- cell's (design.md リンク, 表).
---@return markdown_style.Link[]
local function links_of(root, text)
	local found = {}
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

---@return markdown_style.Link[]
function M.read(text)
	if not mark(text) then
		return {}
	end
	return links_of(vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]:root(), text)
end

---@class markdown_style.Text What the plugin reads of a row of an (inline) node: the paragraph,
---list item, quote and setext heading text that no ATX heading holds (design.md リンク).
---@field links markdown_style.Link[]? In the order of the text.
---@field hidden markdown_style.Hidden[]? What nvim's highlighter conceals of the row.

-- A char that starts every node nvim's markdown_inline highlights conceal: a code span, emphasis, a
-- backslash escape or hard line break, a link or image, an entity; and an autolink's <. Text with
-- none is read as nothing.
local CONCEALS = "[%[`*_\\&<]"

-- What each text holds, by the text, in two generations: an (inline) node reads the same when its
-- rows move or another node changes.
---@type table<string, table<integer, markdown_style.Text>>
local texts, texts_old, texts_fresh = {}, {}, 0

-- The links and the conceal of an (inline) node's text, by the text's row from 0.
---@return table<integer, markdown_style.Text>
local function read_text(text)
	local found = texts[text] or texts_old[text]
	if found then
		texts[text] = found
		return found
	end
	found = {}
	if text:find(CONCEALS) then
		local parser = vim.treesitter.get_string_parser(text, "markdown_inline")
		local tree = parser:parse()[1]
		if mark(text) then
			for _, l in ipairs(links_of(tree:root(), text)) do
				found[l.row] = found[l.row] or {}
				found[l.row].links = found[l.row].links or {}
				table.insert(found[l.row].links, l)
			end
		end
		local rows = select(2, text:gsub("\n", "")) + 1
		for row = 0, rows - 1 do
			local captures = { conceal = {}, hl = {} }
			inline.add(captures, tree, "markdown_inline", text, row)
			if #captures.conceal > 0 then
				found[row] = found[row] or {}
				found[row].hidden = captures.conceal
			end
		end
	end
	if texts_fresh >= 2000 then
		texts, texts_old, texts_fresh = {}, texts, 0
	end
	texts[text], texts_fresh = found, texts_fresh + 1
	return found
end

-- The (inline) node of a row, found by a char of CONCEALS in it, or nil: such a char is in the
-- node when the node holds the byte, as a row holds one node. A list marker, a task's box and a cell
-- of a table are nodes of their own, which end on the row.
---@return TSNode?
local function inline_on(root, row, line)
	local col = line:find(CONCEALS)
	while col do
		local node = root:named_descendant_for_range(row, col - 1, row, col - 1)
		if node:type() == "inline" then
			return node
		end
		local _, _, end_row, end_col = node:range()
		if end_row ~= row then
			return nil
		end
		col = line:find(CONCEALS, math.max(col, end_col) + 1)
	end
end

-- The links and the conceal of rows [first, last). The rows reach to whole (inline) nodes: an edit
-- on one row of a paragraph can make or end a link that starts on another. Returns the rows [lo, hi)
-- it read, and what each holds, by row.
---@return integer lo, integer hi, table<integer, markdown_style.Text> found
function M.find(buf, first, last)
	local found = {}
	local lo, hi = first, math.min(last, api.nvim_buf_line_count(buf))
	if lo >= hi then
		return lo, lo, found
	end
	local root = tree.parse(buf):root()
	-- A row holds one node at most (tree.node_on), so no (inline) node reaches out past these.
	for _, row in ipairs({ lo, hi - 1 }) do
		local node = tree.node_on(root, buf, row)
		if node and node:type() == "inline" then
			local sr, er = tree.rows_of(node)
			lo, hi = math.min(lo, sr), math.max(hi, er + 1)
		end
	end
	local lines = api.nvim_buf_get_lines(buf, lo, hi, false)
	local seen = {}
	for i, line in ipairs(lines) do
		local row = lo + i - 1
		local node = inline_on(root, row, line)
		-- The links of an ATX heading are the heading layout's: it reads them from the heading text
		-- (design.md リンク).
		if node and node:parent():type() ~= "atx_heading" and not seen[node:id()] then
			seen[node:id()] = true
			local sr = node:range()
			for r, t in pairs(read_text(tree.text_of(node, lines, lo))) do
				local at = {}
				if t.links then
					at.links = {}
					for k, l in ipairs(t.links) do
						at.links[k] = { row = sr + r, col = l.col, icon = l.icon, brackets = l.brackets }
					end
				end
				at.hidden = t.hidden
				found[sr + r] = at
			end
		end
	end
	return lo, hi, found
end

return M
