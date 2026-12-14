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
---@field options table<integer, {[1]: integer, [2]: string}> 'conceallevel' and 'concealcursor' by window, as read.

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

---@param ctx markdown_style.Reveal
---@return integer cole, string cocu
local function options(win, ctx)
	local o = ctx.options[win]
	if not o then
		o = { vim.wo[win].conceallevel, vim.wo[win].concealcursor }
		ctx.options[win] = o
	end
	return o[1], o[2]
end

-- The rows [first, last) that the window reveals, as one range: 0 and math.huge for every row at
-- 'conceallevel' 0, two equal rows for none. Else they are the Visual area, which holds the
-- cursor's row, or the cursor's row alone.
---@param ctx markdown_style.Reveal
---@return integer first, integer last
function M.span(win, ctx)
	local cole, cocu = options(win, ctx)
	if cole == 0 then
		return 0, math.huge
	elseif ctx.top and api.nvim_win_get_buf(win) == ctx.buf and not cocu:find("v", 1, true) then
		return ctx.top, ctx.bottom + 1
	elseif win == ctx.win and not (ctx.letter and cocu:find(ctx.letter, 1, true)) then
		return ctx.row, ctx.row + 1
	end
	return 0, 0
end

-- Whether the window reveals a row of [first, last].
---@param ctx markdown_style.Reveal
function M.rows(win, first, last, ctx)
	local s, e = M.span(win, ctx)
	return s < e and s <= last and first < e
end

-- nvim 0.13.0 hides conceal_lines rows only at 'conceallevel' 2 and 3 (design.md 描くブロック).
---@param ctx markdown_style.Reveal
function M.conceal_lines(win, first, last, ctx)
	return options(win, ctx) < 2 or M.rows(win, first, last, ctx)
end

return M
