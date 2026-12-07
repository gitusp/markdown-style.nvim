-- The float that K opens on an image: the image at its natural size within the editor, below a row
-- with its destination, and the K map (design.md K で画像を見る, D14).
local api = vim.api
local image = require("markdown_style.image")

local M = {}

local ns = api.nvim_create_namespace("markdown_style.float")
local group = api.nvim_create_augroup("markdown_style.float", { clear = true })

---@class markdown_style.Float
---@field win integer
---@field buf integer The float's scratch buffer. It holds the image while the float is open.
---@field src string
---@field img table
---@field header integer The display width of the destination on row 0.

---@type markdown_style.Float?
local shown

-- The rows and columns that a border style takes, as nvim's LSP counts them.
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

---@class markdown_style.Frame Where the float may go in the editor.
---@field top integer The editor's row below the tabline.
---@field rows integer The editor's rows from top to the cmdline, less the last statusline.
---@field by integer The border's rows.
---@field bx integer The border's columns.
---@field width integer The columns that the image may take.
---@field height integer The rows that the image may take: the float's rows less row 0.

---@return markdown_style.Frame
local function frame()
	local wins = vim.tbl_filter(function(win)
		return api.nvim_win_get_config(win).relative == ""
	end, api.nvim_tabpage_list_wins(0))
	local tabline = (vim.o.showtabline == 2 or vim.o.showtabline == 1 and #api.nvim_list_tabpages() > 1) and 1 or 0
	local status = (vim.o.laststatus >= 2 or vim.o.laststatus == 1 and #wins > 1) and 1 or 0
	local rows = vim.o.lines - vim.o.cmdheight - tabline - status
	local by, bx = border()
	return {
		top = tabline,
		rows = rows,
		by = by,
		bx = bx,
		width = vim.o.columns - bx,
		height = rows - by - 1,
	}
end

-- The float's window config for the image's lines, centered in the frame. The widths are not
-- strdisplaywidth's, which counts the current window's 'breakindent' where a string would wrap.
---@param f markdown_style.Frame
---@param lines table[]
local function config(f, lines, header)
	local width = math.min(math.max(api.nvim_strwidth(lines[1][1][1]), header), f.width)
	local height = 1 + #lines
	return {
		relative = "editor",
		row = f.top + math.floor((f.rows - height - f.by) / 2),
		col = math.floor((vim.o.columns - width - f.bx) / 2),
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

-- Closes the open float, if any. Its buffer goes with it, and lets go of the image.
function M.close()
	local f = shown
	if not f then
		return
	end
	shown = nil
	api.nvim_clear_autocmds({ group = group })
	if api.nvim_win_is_valid(f.win) then
		api.nvim_win_close(f.win, true)
	end
	image.api().release(f.img, f.buf)
end

-- Opens a float with the image that win's buffer holds for src, at its natural size within the
-- editor, and closes the float that is open. Without the image's cells, says why and opens none.
---@param img table? The image-preview.nvim image, nil when the buffer does not hold it yet.
function M.show(win, dest, src, img)
	M.close()
	local ip = image.api()
	local f = frame()
	local lines = img and ip.lines(img, f.width, f.height)
	if not lines then
		say(("%s: %s"):format(dest, img and ip.error and ip.error(img) or "not loaded"))
		return
	end
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	api.nvim_buf_set_lines(buf, 0, -1, false, { dest })
	local mark = api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = lines })
	local header = api.nvim_strwidth(dest)
	local opts = config(f, lines, header)
	opts.style, opts.focusable, opts.noautocmd = "minimal", false, true
	-- nvim gives a float 'winborder' when it is set.
	opts.border = vim.o.winborder == "" and "rounded" or nil
	local fwin = api.nvim_open_win(buf, false, opts)
	-- A longer destination would wrap, and push the image below the window.
	vim.wo[fwin].wrap = false
	shown = { win = fwin, buf = buf, src = src, img = img, header = header }
	local source = api.nvim_win_get_buf(win)
	local cursor = api.nvim_win_get_cursor(win)
	api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = group,
		buffer = source,
		callback = function()
			-- CursorMoved comes after the keys typed ahead, and may come for a move before K.
			if not vim.deep_equal(api.nvim_win_get_cursor(0), cursor) then
				M.close()
			end
		end,
	})
	api.nvim_create_autocmd({ "InsertEnter", "BufLeave", "WinLeave" }, {
		group = group,
		buffer = source,
		callback = M.close,
	})
	api.nvim_create_autocmd("VimResized", { group = group, callback = M.close })
	-- Placed again before image-preview.nvim unloads the old id.
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = "ImagePreviewChanged",
		callback = function(args)
			local s = shown
			if not s or type(args.data) ~= "table" or args.data.src ~= s.src then
				return
			end
			local g = frame()
			local now = ip.lines(s.img, g.width, g.height)
			if not now then
				M.close()
				return
			end
			api.nvim_buf_set_extmark(s.buf, ns, 0, 0, { id = mark, virt_lines = now })
			api.nvim_win_set_config(s.win, config(g, now, s.header))
		end,
	})
	-- The window can close with no event above, as by :fclose.
	api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = M.close })
	-- Last: a hold checks the file, and can fire ImagePreviewChanged.
	ip.hold(src, buf)
end

local DESC = "markdown_style: the image under the cursor at its natural size"

-- Whether the buffer's 'keywordprg' is empty or set by nvim's runtime files, as nvim's LSP checks it
-- before it maps K.
local function default_keywordprg(buf)
	if vim.bo[buf].keywordprg == "" then
		return true
	end
	local sid = api.nvim_get_option_info2("keywordprg", { buf = buf }).last_set_sid
	local script = sid > 0 and vim.fn.getscriptinfo({ sid = sid })[1]
	return script and vim.startswith(script.name, vim.fn.expand("$VIMRUNTIME")) or false
end

-- What K does without the plugin's map. nvim's LSP maps K to hover only where K has no map.
local function fallback(buf)
	if #vim.lsp.get_clients({ bufnr = buf, method = "textDocument/hover" }) > 0 then
		vim.lsp.buf.hover()
	else
		vim.cmd("normal! " .. (vim.v.count > 0 and vim.v.count or "") .. "K")
	end
end

-- Maps K in the buffer to show, where nvim's LSP would map K to hover: K has no map, and
-- 'keywordprg' is at its default. On no image, K does what it does without the map.
---@param show fun(): boolean Shows the image under the cursor. Returns whether there is one.
function M.map(buf, show)
	local free = api.nvim_buf_call(buf, function()
		return vim.fn.maparg("K", "n") == ""
	end)
	if not free or not default_keywordprg(buf) then
		return
	end
	vim.keymap.set("n", "K", function()
		if not show() then
			fallback(buf)
		end
	end, { buffer = buf, desc = DESC })
end

-- Deletes the map of M.map, if the buffer still has it.
function M.unmap(buf)
	for _, m in ipairs(api.nvim_buf_get_keymap(buf, "n")) do
		if m.lhs == "K" and m.desc == DESC then
			vim.keymap.del("n", "K", { buffer = buf })
		end
	end
end

return M
