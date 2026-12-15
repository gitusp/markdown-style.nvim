-- What nvim hides of a heading, its links, and the units that the layout places (design.md
-- conceal と見せる行, 空きセルと予約行, リンク).
local inline = require("markdown_style.inline")
local link = require("markdown_style.link")
local tree = require("markdown_style.tree")

local M = {}

-- The links of the heading text, at bytes of its row (design.md リンク).
---@param h markdown_style.Heading
---@return markdown_style.Link[]
function M.links(line, h)
	local found = link.read(line:sub(h.content + 1, h.stop))
	for _, l in ipairs(found) do
		l.row, l.col = h.row, h.content + l.col
		for i, b in ipairs(l.brackets or {}) do
			l.brackets[i] = h.content + b
		end
		for _, span in ipairs(l.spans) do
			span[1], span[2], span[3] = h.row, h.content + span[2], h.content + span[3]
		end
	end
	return found
end

-- What nvim hides of the heading when it conceals the row: the `#` marker and the < and > of its
-- autolinks, which the plugin conceals itself, and the treesitter conceal (design.md
-- conceal と見せる行, リンク).
---@param h markdown_style.Heading
---@param links markdown_style.Link[] The heading's.
---@return markdown_style.Hidden[]
function M.hidden(buf, h, links)
	local found = { conceal = { { s = h.start, e = h.content, char = "" } }, hl = {} }
	for _, l in ipairs(links) do
		for _, b in ipairs(l.brackets or {}) do
			found.conceal[#found.conceal + 1] = { s = b, e = b + 1, char = "" }
		end
	end
	if not vim.treesitter.highlighter.active[buf] then
		return found.conceal
	end
	inline.add(found, tree.parse(buf), "markdown", buf, h.row)
	local text = vim.api.nvim_buf_get_text(buf, h.row, h.content, h.row, h.stop, {})[1]
	for _, r in ipairs(inline.read(text).conceal) do
		found.conceal[#found.conceal + 1] = { s = r.s + h.content, e = r.e + h.content, char = r.char }
	end
	return found.conceal
end

---@class markdown_style.Unit A grapheme nvim draws, or hides, or a conceal it draws as one char, or
---a char of a link's icon that the plugin draws.
---@field start integer The first byte.
---@field stop integer The byte after the unit. The same as start for an icon's char.
---@field text string? The char of a link's icon, or the icon's space, that the plugin draws before
---byte start (design.md リンク).
---@field w integer The cells nvim draws, and wraps the line in: 0 when hidden.
---@field unprintable boolean? Whether nvim draws other chars in its place: a tab's spaces, `^A` or `<80>`.
---@field plain boolean? Whether nvim draws it at 1x with no marker, which ends the GUI's run: an
---unprintable char, or the char of a range hidden without its own at 'conceallevel' 1.
---@field brk boolean? Whether 'linebreak' may break the line after it (design.md 折り返し).

-- The units of text from byte `from` on (design.md 空きセルと予約行). hidden is what nvim conceals
-- at 'conceallevel' cole. A conceal with a replacement char is one unit over its whole range,
-- unless cole is 3, which hides the char too. At cole 1, so is a conceal without one, which nvim
-- draws as concealchar. breakat holds the bytes of 'breakat' when the window has 'linebreak'. Each
-- link puts its icon and the icon's space before the unit of its first byte.
---@param hidden markdown_style.Hidden[]
---@param concealchar string
---@param breakat table<integer, true>?
---@param links markdown_style.Link[] The heading's, in the order of the text.
---@return markdown_style.Unit[]
function M.units(text, from, hidden, cole, concealchar, breakat, links)
	local chars = {}
	local stop = from
	for _, ch in ipairs(vim.fn.split(text:sub(from + 1), [[\zs]])) do
		chars[#chars + 1] = { start = stop, stop = stop + #ch, w = vim.api.nvim_strwidth(ch), unprintable = vim.fn.strtrans(ch) ~= ch }
		stop = stop + #ch
	end
	local units = {}
	local drawn_byte = {}
	local k, l = 1, 1
	while chars[k] do
		local c = chars[k]
		while links[l] and links[l].col <= c.start do
			local col = links[l].col
			for _, ch in ipairs(vim.fn.split(links[l].icon, [[\zs]])) do
				units[#units + 1] = { start = col, stop = col, w = vim.api.nvim_strwidth(ch), text = ch }
			end
			l = l + 1
		end
		local range
		for _, r in ipairs(hidden) do
			if c.start >= r.s and c.start < r.e then
				range = r
			end
		end
		if range and (range.char ~= "" or cole == 1) and cole < 3 then
			local last = k
			while chars[last] and chars[last].start < range.e do
				last = last + 1
			end
			local char = range.char ~= "" and range.char or concealchar
			units[#units + 1] = {
				start = c.start,
				stop = chars[last - 1].stop,
				w = vim.api.nvim_strwidth(char),
				plain = range.char == "" or nil,
			}
			drawn_byte[#units] = char:byte()
			k = last
		else
			local unprintable = not range and c.unprintable or nil
			units[#units + 1] = {
				start = c.start,
				stop = c.stop,
				w = range and 0 or c.w,
				unprintable = unprintable,
				plain = unprintable,
			}
			drawn_byte[#units] = text:byte(c.start + 1)
			k = k + 1
		end
	end
	if breakat then
		-- nvim may break after a drawn char in 'breakat' that the next drawn char is not in, past the
		-- line's leading 'breakat' chars (charsize_regular). It reads the text's chars alone: it breaks
		-- after no char of an icon, and reads past one (design.md 折り返し).
		local lead = 0
		while breakat[text:byte(lead + 1)] do
			lead = lead + 1
		end
		local after
		for i = #units, 1, -1 do
			if units[i].w > 0 and not units[i].text then
				units[i].brk = units[i].start >= lead and breakat[drawn_byte[i]] and not breakat[after] or nil
				after = drawn_byte[i]
			end
		end
	end
	return units
end

return M
