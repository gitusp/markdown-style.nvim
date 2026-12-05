-- The markdown tree of a buffer: what the plugin draws from it, and the rows that treesitter
-- reports changed in it (design.md 見出しを見つける, リストの記号, チェックボックス).
local M = {}

---@class markdown_style.Heading
---@field row integer
---@field level integer 1 to 6.
---@field start integer The byte where the heading starts, after a block quote or list marker.
---@field content integer The byte where the heading text starts. [start, content) is the `#` marker.
---@field stop integer The byte after the heading text.

---@class markdown_style.Task A task list marker, drawn as a checkbox (design.md チェックボックス).
---@field row integer
---@field start integer The first byte the checkbox hides: the list marker's for `-`, `+` and `*`,
---else the box's. A number stays: it is the order the user typed.
---@field stop integer The byte after `]`.
---@field checked boolean

---@class markdown_style.Bullet The marker of a `-` or `*` list item that is not a task item.
---@field row integer
---@field col integer The byte of the marker char.
---@field depth integer The lists that hold the item, its own included: 1 for a top-level list.

---@class markdown_style.Found What the plugin draws on rows [first, last) of a buffer.
---@field heads table<integer, markdown_style.Heading> By row.
---@field tasks table<integer, markdown_style.Task> By row.
---@field bullets markdown_style.Bullet[] In the order of the text. One row can hold two: `- - x`.
---@field tables table<integer, markdown_style.TableSpan> The tables that reach into rows
---[first - 1, last + 1), by first row: a table is drawn on the row above or below it.

-- The rows [first, last) that each parser reported changed since take_changed, when it reported
-- any. A parser cannot drop a callback, so each parser gets one, for as long as nvim keeps the
-- parser: the keys are weak, and a span does not hold its parser.
---@type table<vim.treesitter.LanguageTree, integer[]>
local changed = setmetatable({}, { __mode = "k" })

---@return vim.treesitter.LanguageTree?
local function parser_of(buf)
	local parser = vim.treesitter.get_parser(buf, "markdown", { error = false })
	if parser and not changed[parser] then
		local span = {}
		changed[parser] = span
		parser:register_cbs({
			on_changedtree = function(ranges)
				for _, r in ipairs(ranges) do
					-- A Range6 or a Range4.
					local first, last = r[1], (#r == 6 and r[4] or r[3]) + 1
					span[1], span[2] = math.min(span[1] or first, first), math.max(span[2] or last, last)
				end
			end,
		})
	end
	return parser
end

-- Whether the buffer has a markdown parser.
function M.supports(buf)
	return parser_of(buf) ~= nil
end

-- The buffer's markdown tree, parsed, or nil without a parser.
---@return TSTree?
function M.parse(buf)
	local parser = parser_of(buf)
	return parser and parser:parse()[1]
end

-- Parses, and returns the rows [first, last) of the buffer that treesitter reported changed since
-- the last call, or nil when it reported none.
---@return integer?, integer?
function M.take_changed(buf)
	local parser = parser_of(buf)
	if not parser then
		return nil
	end
	parser:parse()
	local span = changed[parser]
	local first, last = span[1], span[2]
	span[1], span[2] = nil, nil
	return first, last and math.min(last, vim.api.nvim_buf_line_count(buf))
end

local query ---@type vim.treesitter.Query?
local BULLET = { list_marker_minus = true, list_marker_star = true }
-- The children of a pipe_table that are rows of the table (design.md 表).
local ROW = { pipe_table_header = true, pipe_table_delimiter_row = true, pipe_table_row = true }

-- One query finds everything: each traversal of the tree takes 3 ms or more in 5000 rows (design.md
-- 見出しを見つける).
---@return markdown_style.Found
function M.scan(buf, first, last)
	local found = { heads = {}, tasks = {}, bullets = {}, tables = {} }
	local parsed = M.parse(buf)
	if not parsed then
		return found
	end
	query = query
		or vim.treesitter.query.parse(
			"markdown",
			[[
			(atx_heading) @heading
			(list) @list
			[(list_marker_minus) (list_marker_star) (list_marker_plus)] @marker
			[(task_list_marker_checked) (task_list_marker_unchecked)] @box
			(pipe_table) @table
			]]
		)
	local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
	-- The ends of the lists that hold the node at hand, the outermost first. The captures come in
	-- the order of the text, and a list comes before the nodes inside it.
	local open = {}
	-- The last `-`, `*` or `+` marker: the box of a task starts where its marker ends.
	local marker
	for id, node in query:iter_captures(parsed:root(), buf, math.max(first - 1, 0), last + 1) do
		local name = query.captures[id]
		local row, col, end_row, end_col = node:range()
		while #open > 0 and (open[#open][1] < row or open[#open][1] == row and open[#open][2] <= col) do
			open[#open] = nil
		end
		if name == "list" then
			open[#open + 1] = { end_row, end_col }
		elseif name == "table" then
			-- The last row is the last header, delimiter row or body row, not the node's end. In a
			-- block quote or a list item, the node can hold the `> ` or the indent of the next row
			-- (design.md 表).
			local child = node:child(node:child_count() - 1)
			while not ROW[child:type()] do
				child = child:prev_sibling()
			end
			local span = { first = row, last = child:start() }
			if span.first <= last and span.last >= first - 1 then
				found.tables[row] = span
			end
		elseif row < first or row >= last then
			-- A list or a table reaches into the rows from outside. These do not.
		elseif name == "heading" then
			local hashes = node:child(0)
			local content = node:field("heading_content")[1]
			local level = hashes and tonumber(hashes:type():match("^atx_h(%d)_marker$"))
			if content and level then
				local _, content_col, _, content_stop = content:range()
				found.heads[row] = { row = row, level = level, start = col, content = content_col, stop = content_stop }
			end
		elseif name == "marker" then
			marker = { row = row, col = col, stop = end_col, bullet = BULLET[node:type()] }
			if marker.bullet then
				-- The node holds the spaces after the marker char, and can hold the indent before it
				-- (design.md リストの記号).
				local char = lines[row - first + 1]:find("%S", col + 1) - 1
				table.insert(found.bullets, { row = row, col = char, depth = #open })
			end
		else
			-- The box of a task. Its marker holds the whitespace up to the box, and is no bullet: GitHub
			-- draws none on a task item.
			local own = marker and marker.row == row and marker.stop == col
			if own and marker.bullet then
				table.remove(found.bullets)
			end
			found.tasks[row] = {
				row = row,
				start = own and marker.col or col,
				stop = end_col,
				checked = node:type() == "task_list_marker_checked",
			}
		end
	end
	return found
end

return M
