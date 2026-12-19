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

---@class markdown_style.Text What the plugin reads of a row that no ATX heading holds: the links of
---its paragraph, list item, quote or setext heading text (design.md リンク), and what nvim conceals
---of it in every tree nvim highlights there (design.md conceal と見せる行).
---@field links markdown_style.Link[]? In the order of the text.
---@field hidden markdown_style.Hidden[]? What nvim's highlighter conceals of the row.

-- A char that starts every node nvim's markdown_inline highlights conceal: a code span, emphasis
-- and strikethrough, a backslash escape or hard line break, a link or image, an entity; and an
-- autolink's <. markdown_inline text with none is read as nothing.
local CONCEALS = "[%[`*_~\\&<]"

-- Whether nvim's highlights query of a language conceals anything, by the language.
---@type table<string, boolean>
local conceals = {}

-- The language that nvim injects into a code block whose info string names `name`, as
-- languagetree.lua resolves it (resolve_lang), or nil when it has no parser or its highlights
-- conceal nothing.
---@return string?
local function code_language(name)
	name = name:gsub("%s+", ""):lower():gsub("%-", "_")
	if name:match("[%w_]+") ~= name then
		return nil
	end
	for _, lang in ipairs({ name, vim.treesitter.language.get_lang(name) }) do
		if vim.treesitter.language.add(lang) then
			if conceals[lang] == nil then
				local query = vim.treesitter.query.get(lang, "highlights")
				conceals[lang] = false
				for _, directives in pairs(query and query.info.patterns or {}) do
					for _, d in ipairs(directives) do
						conceals[lang] = conceals[lang] or d[1] == "set!" and (d[2] == "conceal" or d[3] == "conceal")
					end
				end
			end
			return conceals[lang] and lang or nil
		end
	end
end

-- What each text holds, by its language and the text, in two generations: a node reads the same
-- when its rows move or another node changes.
---@type table<string, table<integer, markdown_style.Text>>
local texts, texts_old, texts_fresh = {}, {}, 0

-- The conceal of a node's text, parsed alone in lang and the languages it injects, as nvim parses
-- an injection; and the links of markdown_inline text. By the text's row from 0.
---@return table<integer, markdown_style.Text>
local function read_text(text, lang)
	local key = lang .. "\0" .. text
	local found = texts[key] or texts_old[key]
	if found then
		texts[key] = found
		return found
	end
	found = {}
	if lang ~= "markdown_inline" or text:find(CONCEALS) then
		local parser = vim.treesitter.get_string_parser(text, lang)
		parser:parse(true)
		if lang == "markdown_inline" and mark(text) then
			for _, l in ipairs(links_of(parser:trees()[1]:root(), text)) do
				found[l.row] = found[l.row] or {}
				found[l.row].links = found[l.row].links or {}
				table.insert(found[l.row].links, l)
			end
		end
		local rows = {}
		parser:for_each_tree(function(t, ltree)
			local first, _, last = t:root():range()
			inline.add(rows, t, ltree:lang(), text, first, last + 1)
		end)
		for row, captures in pairs(rows) do
			if #captures.conceal > 0 then
				found[row] = found[row] or {}
				found[row].hidden = captures.conceal
			end
		end
	end
	if texts_fresh >= 2000 then
		texts, texts_old, texts_fresh = {}, texts, 0
	end
	texts[key], texts_fresh = found, texts_fresh + 1
	return found
end

-- The nodes that nvim's markdown injections query hands to another parser.
local node_query ---@type vim.treesitter.Query?

-- The language nvim parses a node in, when it can conceal: an (inline) node or a table cell is
-- markdown_inline, a code block's text the language of its info string. Nil for the (inline) node
-- of an ATX heading, whose links and conceal the heading layout reads (design.md リンク).
---@param node TSNode
---@return string?
local function language_of(buf, node)
	if node:type() == "inline" then
		return node:parent():type() ~= "atx_heading" and "markdown_inline" or nil
	elseif node:type() == "pipe_table_cell" then
		return "markdown_inline"
	end
	for child in node:parent():iter_children() do
		local language = child:type() == "info_string" and child:named_child(0)
		if language and language:type() == "language" then
			return code_language(vim.treesitter.get_node_text(language, buf))
		end
	end
end

-- The links and the conceal of rows [first, last), in every tree nvim's highlighter has there: the
-- markdown tree, and each node its injections hand to another parser, read alone as nvim parses
-- it (language_of). The rows reach to whole nodes: an edit on one row of a paragraph can make or
-- end a link that starts on another, and one in a code block can change how its other rows parse.
-- Returns the rows [lo, hi) it read, and what each holds, by row.
---@return integer lo, integer hi, table<integer, markdown_style.Text> found
function M.find(buf, first, last)
	local found = {}
	local count = api.nvim_buf_line_count(buf)
	local lo, hi = first, math.min(last, count)
	if lo >= hi then
		return lo, lo, found
	end
	local markdown = tree.parse(buf)
	local root = markdown:root()
	-- A row holds one node at most (tree.node_on), so no (inline) node reaches out past these.
	for _, row in ipairs({ lo, hi - 1 }) do
		local node = tree.node_on(root, buf, row)
		if node and node:type() == "inline" then
			local sr, er = tree.rows_of(node)
			lo, hi = math.min(lo, sr), math.max(hi, er + 1)
		end
	end
	node_query = node_query
		or vim.treesitter.query.parse("markdown", "[(inline) (pipe_table_cell) (code_fence_content)] @node")
	local reads = {}
	for _, node in node_query:iter_captures(root, buf, lo, hi) do
		local lang = language_of(buf, node)
		if lang then
			local sr, er = tree.rows_of(node)
			lo, hi = math.min(lo, sr), math.min(math.max(hi, er + 1), count)
			reads[#reads + 1] = { node = node, lang = lang }
		end
	end
	local lines = api.nvim_buf_get_lines(buf, lo, hi, false)
	-- The markdown tree's own: a code fence and the language of its info string.
	local rows = {}
	inline.add(rows, markdown, "markdown", buf, lo, hi)
	for row, captures in pairs(rows) do
		if #captures.conceal > 0 then
			found[row] = { hidden = captures.conceal }
		end
	end
	for _, r in ipairs(reads) do
		local sr = r.node:range()
		for k, t in pairs(read_text(tree.text_of(r.node, lines, lo), r.lang)) do
			local at = found[sr + k] or {}
			found[sr + k] = at
			-- A link in a table that shows as source draws no icon, as in the table under the cursor.
			if t.links and r.node:type() == "inline" then
				at.links = {}
				for i, l in ipairs(t.links) do
					at.links[i] = { row = sr + k, col = l.col, icon = l.icon, brackets = l.brackets }
				end
			end
			if t.hidden then
				at.hidden = vim.list_extend(at.hidden or {}, t.hidden)
			end
		end
	end
	return lo, hi, found
end

return M
