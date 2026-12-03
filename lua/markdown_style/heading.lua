-- Finds ATX headings with treesitter (design.md 見出しを見つける).
local M = {}

---@class markdown_style.Heading
---@field row integer
---@field level integer 1 to 6.
---@field start integer The byte where the heading starts, after a block quote or list marker.
---@field content integer The byte where the heading text starts. [start, content) is the `#` marker.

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
					-- Range4 or Range6: the end row is the second from last field.
					table.insert(p.changed, { r[1], r[#r - 1] + 1 })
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

-- The headings on rows [first, last), by row.
---@return table<integer, markdown_style.Heading>
function M.find(buf, first, last)
	local found = {}
	local p = parser_of(buf)
	if not p then
		return found
	end
	query = query or vim.treesitter.query.parse("markdown", "(atx_heading) @heading")
	local root = p.parser:parse()[1]:root()
	for _, node in query:iter_captures(root, buf, first, last) do
		local row, start = node:start()
		local marker = node:child(0)
		local content = node:field("heading_content")[1]
		local level = marker and tonumber(marker:type():match("^atx_h(%d)_marker$"))
		if content and level and row >= first and row < last then
			local _, content_col = content:start()
			found[row] = { row = row, level = level, start = start, content = content_col }
		end
	end
	return found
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
