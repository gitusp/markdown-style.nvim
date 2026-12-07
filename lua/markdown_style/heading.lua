-- What nvim hides of a heading, and the units that the layout places (design.md conceal と見せる行,
-- 空きセルと予約行).
local inline = require("markdown_style.inline")
local tree = require("markdown_style.tree")

local M = {}

-- What nvim hides of the heading when it conceals the row: the `#` marker, which the plugin
-- conceals itself, and the treesitter conceal (design.md conceal と見せる行).
---@param h markdown_style.Heading
---@return markdown_style.Hidden[]
function M.hidden(buf, h)
	local found = { conceal = { { s = h.start, e = h.content, char = "" } }, hl = {} }
	local parsed = tree.parse(buf)
	if not parsed or not vim.treesitter.highlighter.active[buf] then
		return found.conceal
	end
	inline.add(found, parsed, "markdown", buf, h.row)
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
---@field unprintable boolean? Whether nvim draws other chars in its place: a tab's spaces, `^A` or `<80>`.

-- The units of text from byte `from` on (design.md 空きセルと予約行). hidden is what nvim conceals
-- at 'conceallevel' cole. A conceal with a replacement char is one unit over its whole range,
-- unless cole is 3, which hides the char too.
---@param hidden markdown_style.Hidden[]
---@return markdown_style.Unit[]
function M.units(text, from, hidden, cole)
	local chars = {}
	local stop = from
	for _, ch in ipairs(vim.fn.split(text:sub(from + 1), [[\zs]])) do
		chars[#chars + 1] = { start = stop, stop = stop + #ch, w = vim.api.nvim_strwidth(ch), unprintable = vim.fn.strtrans(ch) ~= ch }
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
			units[#units + 1] = { start = c.start, stop = c.stop, v = c.w, w = range and 0 or c.w, unprintable = not range and c.unprintable }
			k = k + 1
		end
	end
	return units
end

return M
