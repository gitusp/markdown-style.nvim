-- Neovim lifecycle and redraw order (design.md 配置し直す時機).
local api = vim.api
local document = require("markdown_style.document")
local float = require("markdown_style.float")
local geometry = require("markdown_style.geometry")
local image = require("markdown_style.image")
local marks = require("markdown_style.marks")
local options = require("markdown_style.options")
local reveal = require("markdown_style.reveal")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")
local view = require("markdown_style.view")

local M = {}
local scale = false
local group = api.nvim_create_augroup("markdown_style", { clear = true })
---@type table<integer, markdown_style.Document>
local buffers = {}
---@type table<integer, markdown_style.View>
local views = {}

-- The keys that scroll the view down by rows, as vim.on_key gets them after mappings. Only these
-- send the reserved row above the topline away on purpose: zz, zt and z. on the first lines of the
-- buffer drop 'topfill' to 0 as well (design.md 空きセルと予約行).
local ROW_SCROLLS = {
	[vim.keycode("<C-e>")] = true,
	[vim.keycode("<ScrollWheelDown>")] = true,
}
-- nvim can draw between taking a key and running it: ui2 draws 'showcmd' at once (design.md
-- 空きセルと予約行).
local row_scroll_pending = false

local function forget_view(win)
	local v = views[win]
	if v then
		views[win] = nil
		view.clear(v)
	end
end

local function sync_window(win, change)
	local doc = buffers[api.nvim_win_get_buf(win)]
	local v = views[win]
	if v and v.doc ~= doc then
		forget_view(win)
		v = nil
	end
	if not doc or doc.dirty then
		return
	end
	if not v then
		v = view.new(win, doc, scale)
		views[win] = v
	end
	view.sync(v, change)
end

local function sync_windows(wins)
	for _, win in ipairs(wins) do
		if api.nvim_win_is_valid(win) then
			sync_window(win)
		end
	end
end

local function relay(doc, rows)
	if next(rows) then
		for _, v in pairs(views) do
			if v.doc == doc then
				view.relay(v, rows)
			end
		end
	end
end

-- Lays out the rows of buf that changed since the last call, and the rows that treesitter reports
-- changed, in every window. The text is whole here, where it may not be in on_lines.
local function refresh_dirty(buf)
	local b = buffers[buf]
	if not b or not b.dirty then
		return
	end
	local change = b:read()
	marks.apply(b, change)
	local wins = vim.fn.win_findbuf(buf)
	for _, win in ipairs(wins) do
		sync_window(win, change)
	end
	-- nvim scrolls by a count of the window's rows that it made before the marks changed their
	-- heights, and can draw the cursor's row below the window. getwininfo counts the rows again
	-- (design.md 配置し直す時機). nvim parses each row alone as it counts it, so the rows go to the
	-- parser first, together.
	local counted = {}
	for _, win in ipairs(wins) do
		counted[#counted + 1] = view.rows_to_count(views[win])
	end
	if #counted > 0 then
		tree.parse_rows(buf, counted)
	end
	for _, win in ipairs(wins) do
		vim.fn.getwininfo(win)
	end
end

-- The view that the window shows, with the changed rows of its buffer laid out, or nil when the
-- window's buffer is not laid out. Every read of a view starts here.
---@return markdown_style.View?
local function current_view(win)
	local buf = api.nvim_win_get_buf(win)
	refresh_dirty(buf)
	local v = views[win]
	return v and v.buf == buf and v or nil
end

local function any_top_moved()
	return vim.iter(api.nvim_tabpage_list_wins(0)):any(function(win)
		local v = views[win]
		if not v or v.buf ~= api.nvim_win_get_buf(win) then
			return false
		end
		local view = api.nvim_win_call(win, vim.fn.winsaveview)
		return v.top == nil or v.top.topline ~= view.topline or v.top.topfill ~= view.topfill
	end)
end

-- Lays out nothing: nvim calls on_lines in the middle of some changes, and a parse of that text
-- leaves the tree out of step with the buffer (design.md D1). The rows wait for refresh_dirty.
local function on_lines(b, buf, first, last_old, last_new)
	-- The marks move with the text. The laid and waiting rows must too.
	local delta = last_new - last_old
	if delta ~= 0 then
		for _, v in pairs(views) do
			if v.buf == buf then
				view.shift(v, first, last_old, last_new)
			end
		end
	end
	b:change(first, last_old, last_new)
end

local function forget(buf)
	marks.clear(buf)
	for key, v in pairs(views) do
		if v.buf == buf then
			forget_view(key)
		end
	end
end

local function detach(buf)
	local b = buffers[buf]
	buffers[buf] = nil
	api.nvim_clear_autocmds({ group = group, buffer = buf })
	forget(buf)
	if b.images then
		image.release_all(buf, b.images)
	end
	options.restore(buf, b.saved)
end

local function sync_images(doc)
	local released = doc:sync_images()
	refresh_dirty(doc.buf)
	if released then
		image.release_all(doc.buf, released)
	end
end

-- Shows the image whose syntax holds the cursor in a float, and returns whether the cursor is on an
-- image (design.md 画像を自然な大きさで見る).
function M.show_image()
	local win = api.nvim_get_current_win()
	local buf = api.nvim_win_get_buf(win)
	local b = buffers[buf]
	if not b or not b.images then
		return false
	end
	refresh_dirty(buf)
	local cursor = api.nvim_win_get_cursor(win)
	local t = image.at(b.images, cursor[1] - 1, cursor[2])
	if not t then
		return false
	end
	float.show(win, t.dest, t.source.src, t.source.img)
	return true
end

local function attach(buf)
	if buffers[buf] or not tree.supports(buf) then
		return
	end
	local b = document.new(buf)
	buffers[buf] = b
	b:sync_images()
	b.saved = options.attach(buf, group)
	api.nvim_buf_attach(buf, false, {
		on_lines = function(_, _, _, first, last_old, last_new)
			-- A detached buffer, or one attached again since, stops this callback.
			if buffers[buf] ~= b then
				return true
			end
			on_lines(b, buf, first, last_old, last_new)
		end,
		on_reload = function()
			if buffers[buf] == b then
				-- nvim replaced every row, and left the marks of the old rows where they were. No on_lines
				-- moved the rows of the images either.
				forget(buf)
				b:reload()
				refresh_dirty(buf)
			end
		end,
		-- nvim calls this before it unloads the buffer. The buffer is still valid, and so is the
		-- buffer of every view: detach forgets the views of its buffer.
		on_detach = function()
			if buffers[buf] == b then
				detach(buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
		group = group,
		buffer = buf,
		callback = function()
			refresh_dirty(buf)
		end,
	})
	refresh_dirty(buf)
end

-- oil.nvim's preview starts treesitter on a buffer with no filetype. The one event that the start
-- fires, Syntax, comes before the highlighter is active (design.md 見出しを見つける).
local function highlighted_markdown(buf)
	local highlighter = vim.treesitter.highlighter.active[buf]
	return vim.bo[buf].filetype == "" and highlighter ~= nil and highlighter.tree:lang() == "markdown"
end

---@param opts { scale: boolean }
function M.start(opts)
	scale = opts.scale
	style.define(scale)
	api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = function()
			style.define(scale)
		end,
	})
	api.nvim_create_autocmd("FileType", {
		group = group,
		callback = function(args)
			if args.match == "markdown" then
				attach(args.buf)
				-- The ftplugin sets 'formatlistpat' again on each FileType.
				if buffers[args.buf] then
					options.add_quote(args.buf, buffers[args.buf].saved)
				end
			elseif buffers[args.buf] then
				detach(args.buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
		group = group,
		callback = function()
			local win = api.nvim_get_current_win()
			local buf = api.nvim_win_get_buf(win)
			if buffers[buf] then
				options.setup(buf, buffers[buf].saved, win)
				sync_images(buffers[buf])
			elseif highlighted_markdown(buf) then
				attach(buf)
			end
			sync_window(win)
		end,
	})
	if scale then
		vim.on_key(function(key)
			if row_scroll_pending and not any_top_moved() then
				row_scroll_pending = false
			end
			if ROW_SCROLLS[key] then
				row_scroll_pending = true
			end
		end, api.nvim_create_namespace("markdown_style.keys"))
	end
	api.nvim_create_autocmd("WinResized", {
		group = group,
		callback = function()
			sync_windows(vim.v.event.windows)
		end,
	})
	-- nvim draws and flushes the resized screen right after VimResized, before WinResized.
	api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			sync_windows(api.nvim_list_wins())
		end,
	})
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = geometry.OPTIONS,
		callback = function()
			sync_windows(vim.v.option_type == "local" and { api.nvim_get_current_win() } or api.nvim_list_wins())
		end,
	})
	-- In insert mode, a table also takes the row below it (design.md 表), but nvim redraws nothing
	-- when only the mode changes.
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		callback = function()
			local v = current_view(api.nvim_get_current_win())
			if v then
				view.reveal(v, reveal.context())
			end
		end,
	})
	-- A URL read while typing waits for normal mode: the commands that <C-o> and <C-r> run come back
	-- to insert mode. The rows typed last are read first, so that a URL typed halfway is let go of,
	-- not fetched. Not InsertLeave: <C-c> leaves insert mode without it (design.md 画像).
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		pattern = "*:n",
		callback = function()
			for buf, b in pairs(buffers) do
				if b.images then
					refresh_dirty(buf)
					relay(b, image.hold_waiting(buf, b.images))
				end
			end
		end,
	})
	api.nvim_create_autocmd({ "BufFilePost", "WinEnter" }, {
		group = group,
		callback = function(args)
			local doc = buffers[args.buf]
			if doc and doc.images then
				sync_images(doc)
			end
		end,
	})
	api.nvim_create_autocmd("DirChanged", {
		group = group,
		callback = function()
			for buf, doc in pairs(buffers) do
				if doc.images and api.nvim_buf_get_name(buf) == "" and #vim.fn.win_findbuf(buf) > 0 then
					sync_images(doc)
				end
			end
		end,
	})
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = "buftype",
		callback = function()
			local doc = buffers[api.nvim_get_current_buf()]
			if doc then
				sync_images(doc)
			end
		end,
	})
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = "ImagePreviewChanged",
		callback = function(args)
			local src = type(args.data) == "table" and args.data.src
			for _, doc in pairs(buffers) do
				local source = doc.images and doc.images.sources[src]
				if source then
					relay(doc, source.rows)
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local win = tonumber(args.match)
			forget_view(win)
			for _, b in pairs(buffers) do
				b.saved.windows[win] = nil
			end
		end,
	})
	-- The window's width can change with no event, as when 'signcolumn' is auto and a sign appears.
	-- on_end sees the new width before the flush, and the layout made here is drawn in that flush.
	api.nvim_set_decoration_provider(api.nvim_create_namespace("markdown_style.provider"), {
		-- Whatever moved a view, nvim calls on_start before it draws any window: fzf-lua opens a file
		-- and runs zz in one callback, with no event in between.
		on_start = function()
			-- The rows that no TextChanged came for: a buffer other than the current one changed, or
			-- nvim draws before it sends the event. Here, so that current_view finds none of them in
			-- on_win, where reading the geometry can move the view.
			for buf in pairs(buffers) do
				refresh_dirty(buf)
			end
			local ctx = scale and reveal.context()
			local moved = scale and any_top_moved()
			for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
				local v = current_view(win)
				if v then
					view.start(v, ctx, row_scroll_pending)
				end
			end
			if moved then
				row_scroll_pending = false
			end
		end,
		-- nvim draws the window's lines after on_win, with the cursor where it draws it. While
		-- 'incsearch' shows a match, the cursor is on the match only while nvim draws, and no event
		-- comes before the drawing.
		on_win = function(_, win, _, toprow, botrow)
			local v = current_view(win)
			if v then
				view.draw(v, toprow, botrow, row_scroll_pending)
			end
		end,
		on_end = function()
			sync_windows(api.nvim_tabpage_list_wins(0))
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
