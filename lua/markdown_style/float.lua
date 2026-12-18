-- The float that show_image() opens on an image: the image at its natural size within the editor,
-- below a row with its destination (design.md 画像を自然な大きさで見る, D14).
local api = vim.api
local image = require("markdown_style.image")

local M = {}

local ns = api.nvim_create_namespace("markdown_style.float")
local group = api.nvim_create_augroup("markdown_style.float", { clear = true })

---@class markdown_style.Float
---@field win integer
---@field buf integer The float's buffer, which holds the image.
---@field img table

---@type markdown_style.Float?
local shown

local BORDER = { none = { 0, 0 }, shadow = { 1, 1 } }

-- The rows and columns of the float's border: 'winborder', else rounded.
---@return integer rows, integer cols
local function border()
	local style = vim.o.winborder ~= "" and vim.o.winborder or "rounded"
	if style:find(",") then
		local chars = vim.split(style, ",")
		return (chars[2] ~= "" and 1 or 0) + (chars[6] ~= "" and 1 or 0),
			api.nvim_strwidth(chars[4]) + api.nvim_strwidth(chars[8])
	end
	local size = BORDER[style] or { 2, 2 }
	return size[1], size[2]
end

-- The image's lines at its natural size within the editor, and the window config of the float
-- that shows them below row 0, centered between the tabline and the last statusline. Nil while the
-- image has no cells. The widths are not strdisplaywidth's, which counts the current window's
-- 'breakindent' where a string would wrap.
---@param img table
---@return table[]? lines, table? config
local function place(img, dest_width)
	local wins = vim.tbl_filter(function(win)
		return api.nvim_win_get_config(win).relative == ""
	end, api.nvim_tabpage_list_wins(0))
	local tabline = (vim.o.showtabline == 2 or vim.o.showtabline == 1 and #api.nvim_list_tabpages() > 1) and 1 or 0
	local status = (vim.o.laststatus >= 2 or vim.o.laststatus == 1 and #wins > 1) and 1 or 0
	local rows = vim.o.lines - vim.o.cmdheight - tabline - status
	local border_rows, border_cols = border()
	-- The image may take the columns inside the border, and the rows inside it less row 0.
	local room = vim.o.columns - border_cols
	local lines = image.api().lines(img, room, rows - border_rows - 1)
	if not lines then
		return nil
	end
	local width = math.min(math.max(api.nvim_strwidth(lines[1][1][1]), dest_width), room)
	local height = 1 + #lines
	return lines, {
		relative = "editor",
		row = tabline + math.floor((rows - height - border_rows) / 2),
		col = math.floor((vim.o.columns - width - border_cols) / 2),
		width = width,
		height = height,
	}
end

-- Shows one row of text with no prompt: a longer message waits for a key.
local function say(text)
	text = text:gsub("\n", " ")
	local width = vim.v.echospace
	text = vim.fn.strcharpart(text, 0, width)
	while api.nvim_strwidth(text) > width do
		text = vim.fn.strcharpart(text, 0, vim.fn.strcharlen(text) - 1)
	end
	api.nvim_echo({ { text } }, false, {})
end

-- Runs fn now, or once nvim lets windows change. nvim locks them while it draws, in a decoration
-- provider (E565), where a read of the markdown buffer can find an image's file gone.
local function unlocked(fn)
	local ok, err = pcall(fn)
	if not ok then
		if not tostring(err):find("E565", 1, true) then
			error(err, 0)
		end
		vim.schedule(fn)
	end
end

-- Closes the open float, if any. Its buffer goes with it, and lets go of the image. Its cells go
-- at once, even where nvim locks the window: image-preview.nvim can unload the image right after.
local function close()
	local f = shown
	if not f then
		return
	end
	shown = nil
	api.nvim_clear_autocmds({ group = group })
	if api.nvim_buf_is_valid(f.buf) then
		api.nvim_buf_clear_namespace(f.buf, ns, 0, -1)
	end
	unlocked(function()
		if api.nvim_win_is_valid(f.win) then
			api.nvim_win_close(f.win, true)
		end
	end)
	image.api().release(f.img, f.buf)
end

-- Opens a float with the image that win's buffer holds for src, at its natural size within the
-- editor, and closes the float that is open. Without the image's cells, says why and opens none.
---@param img table? The image-preview.nvim image, nil when the buffer does not hold it yet.
function M.show(win, dest, src, img)
	close()
	local ip = image.api()
	local dest_width = api.nvim_strwidth(dest)
	local lines, opts
	if img then
		lines, opts = place(img, dest_width)
	end
	if not lines then
		say(("%s: %s"):format(dest, img and ip.error and ip.error(img) or "not loaded"))
		return
	end
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	api.nvim_buf_set_lines(buf, 0, -1, false, { dest })
	local mark = api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = lines })
	opts.style, opts.focusable, opts.noautocmd = "minimal", false, true
	-- nvim gives a float 'winborder' when it is set.
	opts.border = vim.o.winborder == "" and "rounded" or nil
	local fwin = api.nvim_open_win(buf, false, opts)
	vim.wo[fwin].wrap = false
	shown = { win = fwin, buf = buf, img = img }
	local source = api.nvim_win_get_buf(win)
	local cursor = api.nvim_win_get_cursor(win)
	api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = group,
		buffer = source,
		callback = function()
			-- CursorMoved comes after the keys typed ahead, and may come for a move before the call.
			if not vim.deep_equal(api.nvim_win_get_cursor(0), cursor) then
				close()
			end
		end,
	})
	api.nvim_create_autocmd({ "InsertEnter", "BufLeave", "WinLeave" }, {
		group = group,
		buffer = source,
		callback = close,
	})
	api.nvim_create_autocmd("VimResized", { group = group, callback = close })
	-- image-preview.nvim unloads the old id after this returns.
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = "ImagePreviewChanged",
		callback = function(args)
			if type(args.data) ~= "table" or args.data.src ~= src then
				return
			end
			local now, config = place(img, dest_width)
			if not now then
				close()
				return
			end
			api.nvim_buf_set_extmark(buf, ns, 0, 0, { id = mark, virt_lines = now })
			api.nvim_win_set_config(fwin, config)
		end,
	})
	-- The window can close with no event above, as by :fclose.
	api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = close })
	-- Last: a hold checks the file, and can fire ImagePreviewChanged.
	ip.hold(src, buf)
end

return M
