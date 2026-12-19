-- The markdown tree of a buffer: what the plugin draws from it, and the rows that treesitter
-- reports changed in it (design.md 見出しを見つける, リストの記号, チェックボックス, 区切り線, 表,
-- mermaid).
local M = {}

---@class markdown_style.Heading
---@field row integer
---@field level integer 1 to 6.
---@field start integer The byte where the heading starts, after a block quote or list marker.
---@field content integer The byte where the heading text starts. [start, content) is the `#` marker.
---@field stop integer The byte after the heading text.

---@class markdown_style.Task A task list marker, drawn as a checkbox (design.md チェックボックス).
---@field start integer The first byte the checkbox hides: the marker char's for `-`, `+` and `*`,
---else the box's. A number stays: it is the order the user typed.
---@field stop integer The byte after `]`.
---@field checked boolean

---@class markdown_style.Bullet The marker of a `-` or `*` list item that is not a task item.
---@field col integer The byte of the marker char.
---@field depth integer The lists that hold the item, its own included: 1 for a top-level list.

---@class markdown_style.Items What the plugin draws of a row's list items and block quotes,
---whatever unit holds the row (design.md リストの記号, チェックボックス, 折り返した引用).
---@field bullets markdown_style.Bullet[]? In the order of the text. A row can hold two: `- - x`.
---@field task markdown_style.Task?
---@field quotes integer[]? The bytes of the `>` that mark block quotes. A `>` in a code block that
---no quote holds is text.

---@class markdown_style.Found What the plugin draws on rows [first, last) of a buffer.
---@field heads table<integer, markdown_style.Heading> By row.
---@field items table<integer, markdown_style.Items> By row, for the rows that hold any.
---@field blocks table<integer, markdown_style.BlockSpan> The blocks that reach into rows
---[first - 1, last + 1), by first row: the row above or below a block can carry it.

-- The rows [first, last) that each parser reported changed since take_changed, when it reported
-- any. A parser cannot drop a callback, so each parser gets one, for as long as nvim keeps the
-- parser: the keys are weak, and a span does not hold its parser.
---@type table<vim.treesitter.LanguageTree, integer[]>
local changed = setmetatable({}, { __mode = "k" })

---@return vim.treesitter.LanguageTree?
local function parser_of(buf)
	local parser = vim.treesitter.get_parser(buf, "markdown")
	if parser and not changed[parser] then
		local span = {}
		changed[parser] = span
		parser:register_cbs({
			on_changedtree = function(ranges)
				for _, r in ipairs(ranges) do
					local first, last = r[1], r[4] + 1
					span[1], span[2] = math.min(span[1] or first, first), math.max(span[2] or last, last)
				end
			end,
		})
	end
	return parser
end

-- Whether the buffer has a markdown parser. The layout attaches no other buffer, and nvim returns a
-- markdown parser for every loaded buffer, so the functions below take the parser as given
-- (design.md 見出しを見つける).
function M.supports(buf)
	return parser_of(buf) ~= nil
end

---@return TSTree
function M.parse(buf)
	return parser_of(buf):parse()[1]
end

-- Parses, and returns the rows [first, last) of the buffer that treesitter reported changed since
-- the last call, or nil when it reported none.
---@return integer?, integer?
function M.take_changed(buf)
	local parser = parser_of(buf)
	parser:parse()
	local span = changed[parser]
	local first, last = span[1], span[2]
	span[1], span[2] = nil, nil
	return first, last and math.min(last, vim.api.nvim_buf_line_count(buf))
end

---@param ranges integer[][]
function M.parse_rows(buf, ranges)
	table.sort(ranges, function(a, b)
		return a[1] < b[1]
	end)
	parser_of(buf):parse(ranges)
end

local node_query ---@type vim.treesitter.Query?

-- The (inline) or (html_block) node on a row of the tree, or nil: the nodes that hold the images
-- and the links of the text (design.md 画像, リンク). An (html_block) is not on the row below it,
-- which it runs into (rows_of), so a row holds one such node at most.
---@return TSNode?
function M.node_on(root, buf, row)
	node_query = node_query or vim.treesitter.query.parse("markdown", "[(inline) (html_block)] @node")
	for _, node in node_query:iter_captures(root, buf, row, row + 1) do
		if select(2, M.rows_of(node)) >= row then
			return node
		end
	end
end

-- The rows [sr, er] of a node, and the column where it ends on row er, nil for the row's end. An
-- (html_block) holds the newline that ends its last row, and nvim ends every row of a buffer with
-- one, so the node ends on the row below: at its column 0, or after the `> `, the indent or the
-- blanks that start it. Its last row is the row before (design.md 画像).
---@return integer, integer, integer?
function M.rows_of(node)
	local sr, _, er, ec = node:range()
	if node:type() == "html_block" then
		return sr, er - 1, nil
	end
	return sr, er, ec
end

-- The text of a node, from lines, the buffer's rows from row `top`. Blanks keep the columns of the
-- rows: before the node on its first row, and, as nvim's injection does, in place of the `> ` and
-- the indent of the continuation rows.
---@return string
function M.text_of(node, lines, top)
	local sr, er, ec = M.rows_of(node)
	local rows = vim.list_slice(lines, sr - top + 1, er - top + 1)
	if ec then
		rows[#rows] = rows[#rows]:sub(1, ec)
	end
	local _, sc = node:range()
	rows[1] = string.rep(" ", sc) .. rows[1]:sub(sc + 1)
	for i = 0, node:named_child_count() - 1 do
		local child = node:named_child(i) --[[@as TSNode]]
		local row, c1, _, c2 = child:range()
		-- An (html_block) can hold the block_continuation of the row below it (rows_of).
		if child:type() == "block_continuation" and row <= er then
			local k = row - sr + 1
			rows[k] = rows[k]:sub(1, c1) .. string.rep(" ", c2 - c1) .. rows[k]:sub(c2 + 1)
		end
	end
	return table.concat(rows, "\n")
end

local heading_query ---@type vim.treesitter.Query?

-- The level of the ATX heading that starts on the row, or nil (design.md 見出しを見つける).
---@return integer?
function M.level(buf, row)
	heading_query = heading_query or vim.treesitter.query.parse("markdown", "(atx_heading) @heading")
	for _, node in heading_query:iter_captures(M.parse(buf):root(), buf, row, row + 1) do
		if node:start() == row and node:field("heading_content")[1] then
			return tonumber(node:child(0):type():match("^atx_h(%d)_marker$"))
		end
	end
end

local query ---@type vim.treesitter.Query?
local BULLET = { list_marker_minus = true, list_marker_star = true }
-- The children of a pipe_table that are rows of the table (design.md 表).
local ROW = { pipe_table_header = true, pipe_table_delimiter_row = true, pipe_table_row = true }

-- The cells of a table row, from its text after the `> ` or the indent of the block that holds the
-- table: the text between two `|` that no `\` escapes, trimmed. The text before the first `|` and
-- after the last is a cell when it holds more than blanks (design.md 表). Also returns, from 0, the
-- byte in text where each trimmed cell starts.
---@return string[], integer[]
function M.cells(text)
	local bars = { 0 }
	local i = text:find("[\\|]")
	while i do
		if text:sub(i, i) == "\\" then
			i = text:find("[\\|]", i + 2)
		else
			bars[#bars + 1] = i
			i = text:find("[\\|]", i + 1)
		end
	end
	bars[#bars + 1] = #text + 1
	local cells, starts = {}, {}
	for k = 1, #bars - 1 do
		local raw = text:sub(bars[k] + 1, bars[k + 1] - 1)
		local cell = vim.trim(raw)
		if cell ~= "" or k > 1 and k < #bars - 1 then
			cells[#cells + 1] = cell
			starts[#starts + 1] = bars[k] + #raw:match("^%s*")
		end
	end
	return cells, starts
end

-- Whether a row's text, after the block's prefix, is blank or starts another block, where GFM ends a
-- table (design.md 表).
local function ends(text)
	if not text:find("%S") then
		return true
	end
	local s = text:match("^ ? ? ?(.*)")
	local hashes = s:match("^(#+)%s") or s:match("^(#+)$")
	local digits = s:match("^(%d+)[.)]%s")
	local bare = s:gsub("%s", "")
	return hashes and #hashes <= 6
		or digits and #digits <= 9
		or s:find("^>")
		or s:find("^[-+*]%s")
		or s:find("^```")
		or s:find("^~~~")
		or bare:find("^%-%-%-+$")
		or bare:find("^%*%*%*+$")
		or bare:find("^___+$")
end

-- The tables on the rows of a pipe_table node (design.md 表). The tree holds where the node starts
-- and the prefix of each row's block. In a row that ends in `|||`, treesitter runs the row's node
-- on over the rows below it, blank rows and other blocks included. Those rows can end the table and
-- start another, so the rows of the tables come from the text.
---@param node TSNode
---@return markdown_style.BlockSpan[]
local function spans(buf, node)
	local first, col = node:start()
	-- treesitter can end the delimiter row of a table in an ERROR that holds the `| ` that starts
	-- the row below, where the node of the next table starts, after that `| ` (#151). The row is the
	-- next table's header row, and the first row of no other table.
	local above, below = node:prev_named_sibling(), node:next_named_sibling()
	local shared_above = above and above:type() == "pipe_table" and select(3, above:range()) == first
	local shared_below = below and below:type() == "pipe_table" and below:start()
	-- n stops at the last row child, not the node's end: in a block quote or list item, the node can
	-- hold the `> ` or the indent of the row below the table.
	local cols, swallowed, n = { col }, {}, 1
	for child in node:iter_children() do
		local row, _, end_row, end_col = child:range()
		if child:type() == "pipe_table_header" and row > first then
			-- The node starts above its header row when treesitter holds the rows above the table in
			-- an ERROR, its first child. GitHub draws no table from most such nodes (design.md 表).
			return {}
		elseif ROW[child:type()] then
			n = end_row - first + (end_row == shared_below and 0 or 1)
			for i = row - first + 2, n do
				swallowed[i] = true
			end
		elseif child:type() == "block_continuation" then
			cols[row - first + 1] = end_col
		end
	end
	local lines = vim.api.nvim_buf_get_lines(buf, first, first + n, false)
	-- treesitter gives a swallowed row no block_continuation. It is in the quote or list item when it
	-- starts as the delimiter row does, and a `>` needs no space after it (design.md 表). A table in
	-- neither has no prefix, and every row starts with none.
	local prefix = cols[2] and lines[2]:sub(1, cols[2]):gsub(">%s$", ">") or ""
	for i = 2, n do
		if not cols[i] and vim.startswith(lines[i], prefix) then
			cols[i] = #prefix
		end
	end
	-- The header row of a table whose node starts after the `| ` that the table above holds starts
	-- as the rows below it do.
	if shared_above and vim.startswith(lines[1], prefix) then
		cols[1] = #prefix
	end
	local function text(i)
		return lines[i]:sub(cols[i] + 1)
	end
	-- A row the parser holds as its own row child is a row of the table. Only a swallowed row can end
	-- it: out of the block, or where GFM ends a table (design.md 表).
	local function stops(i)
		return not cols[i] or swallowed[i] and ends(text(i))
	end
	local function starts(i)
		if not cols[i] or not cols[i + 1] or ends(text(i)) then
			return false
		end
		if not text(i):find("|") or not text(i + 1):find("|") then
			return false
		end
		local delimiter = M.cells(text(i + 1))
		for _, cell in ipairs(delimiter) do
			if not cell:find("^:?%-+:?$") then
				return false
			end
		end
		return #delimiter == #M.cells(text(i))
	end
	-- treesitter starts a table on the node's first row. After the first table ends, the text tells.
	local found = {}
	local i = 1
	while i < n do
		local j = i + 1
		while j < n and not stops(j + 1) do
			j = j + 1
		end
		found[#found + 1] = {
			kind = "table",
			first = first + i - 1,
			last = first + j - 1,
			cols = vim.list_slice(cols, i, j),
		}
		i = j + 1
		while i < n and not starts(i) do
			i = i + 1
		end
	end
	return found
end

-- The text of the row right above a table when the row is blank: it holds no more than blanks and the
-- `>` of the quotes that hold the table. Nil for any other row, as one that holds the `>` of a quote
-- that the table is not in (design.md 表).
---@param first integer The table's first row.
---@param col integer The byte where the table starts on it.
---@return string?
function M.blank_above(buf, first, col)
	if first == 0 then
		return nil
	end
	local above, header = unpack(vim.api.nvim_buf_get_lines(buf, first - 1, first + 1, false))
	-- The quotes of the header row's prefix before a list marker: a quote after one starts there.
	local held = header:sub(1, col):match("^[ \t>]*")
	if above:find("[^ \t>]") or select(2, above:gsub(">", "")) > select(2, held:gsub(">", "")) then
		return nil
	end
	return above
end

local table_query ---@type vim.treesitter.Query?

-- The pipe table that holds a row, or nil, split from its node as scan splits it, so that what reads
-- its cells reads the rows and cells that the drawn table shows (design.md 表).
---@return markdown_style.BlockSpan?
function M.table_on(buf, row)
	table_query = table_query or vim.treesitter.query.parse("markdown", "(pipe_table) @table")
	for _, node in table_query:iter_captures(M.parse(buf):root(), buf, row, row + 1) do
		for _, span in ipairs(spans(buf, node)) do
			if span.first <= row and row <= span.last then
				return span
			end
		end
	end
end

-- The mermaid block of a fenced_code_block node, or nil. GitHub takes the language mermaid in any
-- case. A block with no closing fence is none (design.md mermaid).
---@param node TSNode
---@return markdown_style.BlockSpan?
local function mermaid(buf, node)
	local info = node:named_child(1)
	local language = info and info:type() == "info_string" and info:named_child(0)
	if not language or vim.treesitter.get_node_text(language, buf):lower() ~= "mermaid" then
		return nil
	end
	-- As in a table, each row's block_continuation ends where the block starts on the row. In a
	-- block quote or list item, the node runs on to the one of the row below the closing fence.
	local first, col = node:start()
	local cols, last = { col }, nil
	local function read(parent)
		for child in parent:iter_children() do
			local row, _, _, end_col = child:range()
			if child:type() == "block_continuation" then
				cols[row - first + 1] = end_col
			elseif child:type() == "code_fence_content" then
				read(child)
			elseif child:type() == "fenced_code_block_delimiter" and row > first then
				last = row
			end
		end
	end
	read(node)
	if not last then
		return nil
	end
	return { kind = "mermaid", first = first, last = last, cols = vim.list_slice(cols, 1, last - first + 1) }
end

-- The blocks of a captured node, by the name of its capture (design.md 描くブロック).
---@type table<string, fun(buf: integer, node: TSNode): markdown_style.BlockSpan[]>
local BLOCKS = {
	table = spans,
	code = function(buf, node)
		return { mermaid(buf, node) }
	end,
	-- The node starts after the `> ` or the indent of the row's block (design.md 区切り線).
	rule = function(_, node)
		local row, col = node:start()
		return { { kind = "rule", first = row, last = row, cols = { col } } }
	end,
}

-- One query finds everything: each traversal of the tree takes 3 ms or more in 5000 rows (design.md
-- 見出しを見つける). `seen`, when given, keeps the blocks of each node by its id, for scans of one
-- tree: a node that two scans meet is read once.
---@param seen table<string, markdown_style.BlockSpan[]>?
---@return markdown_style.Found
function M.scan(buf, first, last, seen)
	local found = { heads = {}, items = {}, blocks = {} }
	query = query
		or vim.treesitter.query.parse(
			"markdown",
			[[
			(atx_heading) @heading
			(list) @list
			[(list_marker_minus) (list_marker_star) (list_marker_plus)] @marker
			[(task_list_marker_checked) (task_list_marker_unchecked)] @box
			[(block_quote_marker) (block_continuation)] @quote
			(pipe_table) @table
			(fenced_code_block) @code
			(thematic_break) @rule
			]]
		)
	local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
	local function items_on(row)
		local m = found.items[row]
		if not m then
			m = {}
			found.items[row] = m
		end
		return m
	end
	-- The ends of the lists that hold the node at hand, the outermost first. The captures come in
	-- the order of the text, and a list comes before the nodes inside it.
	local open = {}
	-- The last `-`, `*` or `+` marker: the box of a task starts where its marker ends.
	local marker
	for id, node in query:iter_captures(M.parse(buf):root(), buf, math.max(first - 1, 0), last + 1) do
		local name = query.captures[id]
		local row, col, end_row, end_col = node:range()
		while #open > 0 and (open[#open][1] < row or open[#open][1] == row and open[#open][2] <= col) do
			open[#open] = nil
		end
		if name == "list" then
			open[#open + 1] = { end_row, end_col }
		elseif BLOCKS[name] then
			local spans_of = seen and seen[node:id()]
			if not spans_of then
				spans_of = BLOCKS[name](buf, node)
				if seen then
					seen[node:id()] = spans_of
				end
			end
			for _, span in ipairs(spans_of) do
				if span.first <= last and span.last >= first - 1 then
					found.blocks[span.first] = span
				end
			end
		elseif row < first or row >= last then
			-- A list or a block reaches into the rows from outside. These do not.
		elseif name == "heading" then
			local content = node:field("heading_content")[1]
			if content then
				local _, content_col, _, content_stop = content:range()
				found.heads[row] = {
					row = row,
					level = tonumber(node:child(0):type():match("^atx_h(%d)_marker$")),
					start = col,
					content = content_col,
					stop = content_stop,
				}
			end
		elseif name == "quote" then
			-- A continuation holds the > of every quote that goes on, and the indent of a list item.
			-- An (html_block) can hold the continuation of the row below it (rows_of): a node is on
			-- the row it starts on.
			local text = lines[row - first + 1]:sub(col + 1, end_row == row and end_col or nil)
			for at in text:gmatch("()>") do
				local m = items_on(row)
				m.quotes = m.quotes or {}
				m.quotes[#m.quotes + 1] = col + at - 1
			end
		elseif name == "marker" then
			-- The node holds the spaces after the marker char, and can hold the indent before it
			-- (design.md リストの記号).
			local char = lines[row - first + 1]:find("%S", col + 1) - 1
			marker = { row = row, col = char, stop = end_col, bullet = BULLET[node:type()] }
			if marker.bullet then
				local m = items_on(row)
				m.bullets = m.bullets or {}
				m.bullets[#m.bullets + 1] = { col = char, depth = #open }
			end
		else
			-- The box of a task. Its marker holds the whitespace up to the box, and is no bullet: GitHub
			-- draws none on a task item.
			local own = marker and marker.row == row and marker.stop == col
			local m = items_on(row)
			if own and marker.bullet then
				table.remove(m.bullets)
				m.bullets = #m.bullets > 0 and m.bullets or nil
			end
			m.task = {
				start = own and marker.col or col,
				stop = end_col,
				checked = node:type() == "task_list_marker_checked",
			}
		end
	end
	return found
end

return M
