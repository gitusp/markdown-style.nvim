-- The rows that nvim shows unconcealed: the cursor's row and the Visual area, by each window's
-- 'conceallevel' and 'concealcursor' (design.md conceal と見せる行).
local api = vim.api

local M = {}

---@class markdown_style.Reveal What decides the rows nvim shows unconcealed.
---@field win integer The current window.
---@field buf integer
---@field row integer The cursor's row.
---@field letter string? The mode's letter in 'concealcursor'.
---@field top integer? The Visual area's first row.
---@field bottom integer? The Visual area's last row.
---@field options table<integer, string[]> 'conceallevel' and 'concealcursor' by window, as read.

-- The letter of each mode in 'concealcursor', by the first char of nvim_get_mode().mode.
local LETTERS = { n = "n", s = "n", S = "n", ["\19"] = "n", r = "n", v = "v", V = "v", ["\22"] = "v", i = "i", R = "i", c = "c" }
local VISUAL = { v = true, V = true, ["\22"] = true, s = true, S = true, ["\19"] = true }

---@return markdown_style.Reveal
function M.context()
	local win = api.nvim_get_current_win()
	local mode = api.nvim_get_mode().mode:sub(1, 1)
	local ctx = {
		win = win,
		buf = api.nvim_win_get_buf(win),
		row = api.nvim_win_get_cursor(win)[1] - 1,
		letter = LETTERS[mode],
		options = {},
	}
	if VISUAL[mode] then
		local other = vim.fn.line("v") - 1
		ctx.top, ctx.bottom = math.min(other, ctx.row), math.max(other, ctx.row)
	end
	return ctx
end

local function revealed(win, first, last, ctx)
	local o = ctx.options[win]
	if not o then
		o = { vim.wo[win].conceallevel, vim.wo[win].concealcursor }
		ctx.options[win] = o
	end
	local cole, cocu = o[1], o[2]
	if cole == 0 then
		return true
	end
	if
		win == ctx.win
		and ctx.row >= first
		and ctx.row <= last
		and not (ctx.letter and cocu:find(ctx.letter, 1, true))
	then
		return true
	end
	return ctx.top ~= nil
		and ctx.top <= last
		and ctx.bottom >= first
		and api.nvim_win_get_buf(win) == ctx.buf
		and not cocu:find("v", 1, true)
end

-- Whether one of the windows reveals a row of [first, last].
---@param wins integer[]
---@param ctx markdown_style.Reveal
function M.rows(wins, first, last, ctx)
	for _, win in ipairs(wins) do
		if revealed(win, first, last, ctx) then
			return true
		end
	end
	return false
end

-- Whether one of the windows reveals a row of the table on rows [first, last]. In insert mode, the
-- row right below a table counts as one of its rows: what is typed there joins the table
-- (design.md 表).
---@param wins integer[]
---@param ctx markdown_style.Reveal
function M.table(wins, first, last, ctx)
	return M.rows(wins, first, ctx.letter == "i" and last + 1 or last, ctx)
end

return M
