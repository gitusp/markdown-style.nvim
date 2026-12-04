-- The markdown tree of a buffer, and the rows that treesitter reports changed in it (design.md
-- 見出しを見つける).
local M = {}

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

return M
