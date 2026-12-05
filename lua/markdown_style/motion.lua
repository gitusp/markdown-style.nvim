-- gj and gk that cross a wrapped heading's reserved rows (design.md gj と gk).
local api = vim.api

local M = {}

---@class markdown_style.Stop A drawn unit of a wrapped heading, where gj and gk can stop.
---@field byte integer
---@field col integer The screen column from the text area's left.

-- Where the last gj or gk left the cursor in each window, and the screen column it aimed at.
---@type table<integer, { lnum: integer, col: integer, want: integer }>
local last = {}

-- The segment that holds byte col, and the stop of the unit at col.
---@param segments markdown_style.Stop[][]
local function locate(segments, col)
	local found_s, found
	for s, stops in ipairs(segments) do
		for _, stop in ipairs(stops) do
			if stop.byte <= col and (not found or stop.byte >= found.byte) then
				found_s, found = s, stop
			end
		end
	end
	if not found then
		return 1, segments[1][1]
	end
	return found_s, found
end

-- The rightmost stop at or left of screen column want, else the segment's first.
---@param stops markdown_style.Stop[]
local function pick(stops, want)
	local best = stops[1]
	for _, stop in ipairs(stops) do
		if stop.col <= want then
			best = stop
		end
	end
	return best
end

---@param segments_of fun(win: integer, row: integer): markdown_style.Stop[][]?
local function move(win, dir, segments_of)
	local lnum, col = unpack(api.nvim_win_get_cursor(win))
	local segments = segments_of(win, lnum - 1)
	local s, here
	if segments then
		s, here = locate(segments, col)
	end
	local mem = last[win]
	local want
	if mem and mem.lnum == lnum and mem.col == col then
		want = mem.want
	elseif here then
		want = here.col
	else
		want = vim.fn.wincol() - 1 - vim.fn.getwininfo(win)[1].textoff
	end
	local target
	if segments and segments[s + dir] then
		target = pick(segments[s + dir], want)
	else
		vim.cmd("normal! " .. (dir > 0 and "gj" or "gk"))
		local moved = api.nvim_win_get_cursor(win)[1]
		if moved ~= lnum then
			local other = segments_of(win, moved - 1)
			if other then
				target = pick(dir > 0 and other[1] or other[#other], want)
			end
		end
	end
	if target then
		api.nvim_win_set_cursor(win, { api.nvim_win_get_cursor(win)[1], target.byte })
	end
	local now = api.nvim_win_get_cursor(win)
	last[win] = { lnum = now[1], col = now[2], want = want }
end

local MODES = { "n", "x" }

-- The desc of the plugin's map, which tells it from the user's.
local function desc(lhs)
	return "markdown_style: " .. lhs .. " over wrapped headings"
end

-- The buffer's own map of lhs that works in mode, if any. A map for "v" or for all the modes works
-- in "x" too.
local function buffer_map(buf, mode, lhs)
	for _, m in ipairs(api.nvim_buf_get_keymap(buf, mode)) do
		if m.lhs == lhs then
			return m
		end
	end
end

-- Maps gj and gk in the buffer, in normal and Visual mode, where the buffer has no map of its own.
---@param segments_of fun(win: integer, row: integer): markdown_style.Stop[][]? The segments of the
---wrapped heading on a window's row, as the window draws the row now, or nil.
function M.map(buf, segments_of)
	for lhs, dir in pairs({ gj = 1, gk = -1 }) do
		local free = vim.tbl_filter(function(mode)
			return not buffer_map(buf, mode, lhs)
		end, MODES)
		vim.keymap.set(free, lhs, function()
			local win = api.nvim_get_current_win()
			for _ = 1, vim.v.count1 do
				move(win, dir, segments_of)
			end
		end, { buffer = buf, desc = desc(lhs) })
	end
end

-- Deletes the maps of M.map that the buffer still has.
function M.unmap(buf)
	for _, lhs in ipairs({ "gj", "gk" }) do
		for _, mode in ipairs(MODES) do
			local m = buffer_map(buf, mode, lhs)
			if m and m.desc == desc(lhs) then
				vim.keymap.del(mode, lhs, { buffer = buf })
			end
		end
	end
end

function M.forget(win)
	last[win] = nil
end

return M
