-- Finds ATX headings and task list markers with treesitter (design.md 見出しを見つける,
-- チェックボックス).
local inline = require("markdown_style.inline")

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
---else the box's.
---@field stop integer The byte after `]`.
---@field checked boolean

-- The list markers a checkbox hides with its box. A number stays: it is the order the user typed.
local BULLETS = { list_marker_minus = true, list_marker_plus = true, list_marker_star = true }

local query ---@type vim.treesitter.Query?

---@class markdown_style.Parser
---@field parser vim.treesitter.LanguageTree
---@field changed integer[][] Row ranges [first, last) that treesitter reported changed.

---@type table<integer, markdown_style.Parser>
local parsers = {}

---@return markdown_style.Parser?
local function parser_of(buf)
	local parser = vim.treesitter.get_parser(buf, "markdown", { error = false })
	if not parser then
		return nil
	end
	local p = parsers[buf]
	if not p or p.parser ~= parser then
		p = { parser = parser, changed = {} }
		parsers[buf] = p
		parser:register_cbs({
			on_changedtree = function(ranges)
				for _, r in ipairs(ranges) do
					-- A Range6 or a Range4.
					table.insert(p.changed, { r[1], (#r == 6 and r[4] or r[3]) + 1 })
				end
			end,
		})
	end
	return p
end

-- Whether the buffer has a markdown parser.
function M.supports(buf)
	return parser_of(buf) ~= nil
end

function M.forget(buf)
	parsers[buf] = nil
end

-- The buffer's markdown tree, parsed, or nil without a parser.
---@return TSTree?
function M.tree(buf)
	local p = parser_of(buf)
	return p and p.parser:parse()[1]
end

-- The headings and the task list markers on rows [first, last), by row. One query finds both, as
-- each traversal of the tree costs 3 ms in 5000 rows (design.md チェックボックス).
---@return table<integer, markdown_style.Heading>, table<integer, markdown_style.Task>
function M.find(buf, first, last)
	local heads, tasks = {}, {}
	local tree = M.tree(buf)
	if not tree then
		return heads, tasks
	end
	query = query
		or vim.treesitter.query.parse(
			"markdown",
			"(atx_heading) @heading [(task_list_marker_checked) (task_list_marker_unchecked)] @box"
		)
	for _, node in query:iter_captures(tree:root(), buf, first, last) do
		local row, start, _, stop = node:range()
		local kind = node:type()
		if row >= first and row < last then
			if kind == "atx_heading" then
				local marker = node:child(0)
				local content = node:field("heading_content")[1]
				local level = marker and tonumber(marker:type():match("^atx_h(%d)_marker$"))
				if content and level then
					local _, content_col, _, content_stop = content:range()
					heads[row] = { row = row, level = level, start = start, content = content_col, stop = content_stop }
				end
			else
				-- The list item's marker, with the whitespace up to the box.
				local marker = assert(node:prev_sibling())
				local _, marker_col = marker:start()
				tasks[row] = {
					row = row,
					start = BULLETS[marker:type()] and marker_col or start,
					stop = stop,
					checked = kind == "task_list_marker_checked",
				}
			end
		end
	end
	return heads, tasks
end

-- What nvim hides of the heading when it conceals the row: the `#` marker, which the plugin
-- conceals itself, and the treesitter conceal (design.md conceal と見せる行). find parsed the
-- markdown tree.
---@param h markdown_style.Heading
---@return markdown_style.Hidden[]
function M.hidden(buf, h)
	local found = { conceal = { { s = h.start, e = h.content, char = "" } }, hl = {} }
	local p = parser_of(buf)
	if not p or not vim.treesitter.highlighter.active[buf] then
		return found.conceal
	end
	inline.add(found, p.parser:trees()[1], "markdown", buf, h.row)
	local text = vim.api.nvim_buf_get_text(buf, h.row, h.content, h.row, h.stop, {})[1]
	for _, r in ipairs(inline.read(text).conceal) do
		found.conceal[#found.conceal + 1] = { s = r.s + h.content, e = r.e + h.content, char = r.char }
	end
	return found.conceal
end

---@class markdown_style.Unit A grapheme nvim draws, or hides, or a conceal it draws as one char.
---@field start integer The first byte.
---@field stop integer The byte after the unit.
---@field v integer The columns nvim wraps the unit in, as if nothing were hidden.
---@field w integer The cells nvim draws: 0 when hidden.

-- The units of text from byte `from` on (design.md 空きセルと予約行). hidden is what nvim conceals
-- at 'conceallevel' cole. A conceal with a replacement char is one unit over its whole range,
-- unless cole is 3, which hides the char too.
---@param hidden markdown_style.Hidden[]
---@return markdown_style.Unit[]
function M.units(text, from, hidden, cole)
	local chars = {}
	local stop = from
	for _, ch in ipairs(vim.fn.split(text:sub(from + 1), [[\zs]])) do
		chars[#chars + 1] = { start = stop, stop = stop + #ch, w = vim.api.nvim_strwidth(ch) }
		stop = stop + #ch
	end
	local units = {}
	local k = 1
	while chars[k] do
		local c = chars[k]
		local range
		for _, r in ipairs(hidden) do
			if c.start >= r.s and c.start < r.e then
				range = r
			end
		end
		if range and range.char ~= "" and cole < 3 then
			local v, last = 0, k
			while chars[last] and chars[last].start < range.e do
				v, last = v + chars[last].w, last + 1
			end
			units[#units + 1] = { start = c.start, stop = chars[last - 1].stop, v = v, w = vim.api.nvim_strwidth(range.char) }
			k = last
		else
			units[#units + 1] = { start = c.start, stop = c.stop, v = c.w, w = range and 0 or c.w }
			k = k + 1
		end
	end
	return units
end

-- The row ranges that treesitter reported changed since the last call.
function M.take_changed(buf)
	local p = parsers[buf]
	if not p then
		return {}
	end
	local changed = p.changed
	p.changed = {}
	return changed
end

return M
