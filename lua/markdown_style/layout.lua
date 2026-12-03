-- Lays out the headings of markdown buffers, per window, and keeps the layout in step with the
-- text, the windows, and the options (design.md 配置し直す時機).
local api = vim.api
local heading = require("markdown_style.heading")
local plan = require("markdown_style.plan")
local style = require("markdown_style.style")

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false

-- The marks that hold in every window: the decoration groups.
local ns = api.nvim_create_namespace("markdown_style")
-- Above treesitter's highlights, so that the H6 color wins.
local STYLE_PRIORITY = vim.hl.priorities.treesitter + 1
local group = api.nvim_create_augroup("markdown_style", { clear = true })

---@class markdown_style.Buffer
---@field dirty integer[]? The rows [first, last) that on_lines reported since the last TextChanged.

---@type table<integer, markdown_style.Buffer>
local buffers = {}

---@class markdown_style.Laid What a window shows for one heading row.
---@field level integer
---@field percent integer? The scale marker on the heading, if any.
---@field plan markdown_style.Plan? The pads, for an enlarged heading.
---@field units markdown_style.Unit[]? The units the plan places.

---@class markdown_style.Top What the window showed above its topline, for keep_topfill.
---@field topline integer
---@field topfill integer
---@field sent_up boolean Whether the user scrolled the reserved row above the topline away.

---@class markdown_style.View The marks that depend on one window, in a namespace scoped to it.
---@field ns integer
---@field buf integer? The buffer laid out.
---@field key string? The geometry laid out for.
---@field laid table<integer, markdown_style.Laid> By row.
---@field top markdown_style.Top?

---@type table<integer, markdown_style.View>
local views = {}

---@class markdown_style.Geometry
---@field width integer The window's width.
---@field text integer The width of the window's text area.
---@field key string

---@return markdown_style.Geometry
local function geometry(win)
	local info = vim.fn.getwininfo(win)[1]
	local text = info.width - info.textoff
	return { width = info.width, text = text, key = table.concat({ info.width, text }, "|") }
end

local function view_of(win)
	local v = views[win]
	if not v then
		v = { ns = api.nvim_create_namespace("markdown_style.win" .. win), laid = {} }
		api.nvim__ns_set(v.ns, { wins = { win } })
		views[win] = v
	end
	return v
end

-- The pads of an enlarged heading: a reserved row above it, and spaces after its units.
local function put_pads(buf, v, row, units, p, geo)
	api.nvim_buf_set_extmark(buf, v.ns, row, 0, {
		virt_lines = { { { string.rep(" ", geo.width), style.pad } } },
		virt_lines_above = true,
	})
	for i, pad in pairs(p.pads) do
		if pad > 0 then
			api.nvim_buf_set_extmark(buf, v.ns, row, units[i].stop, {
				virt_text = { { string.rep(" ", pad), style.pad } },
				virt_text_pos = "inline",
				right_gravity = false,
			})
		end
	end
end

local function lay(v, buf, h, geo)
	local level = style.levels[h.level]
	local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
	local laid = { level = h.level } ---@type markdown_style.Laid
	if scale and level.percent > 100 then
		laid.units = heading.units(line, h.start)
		laid.plan = plan.plan(laid.units, level.percent, math.huge)
		laid.percent = laid.plan and laid.plan.percent
	elseif scale and level.percent < 100 then
		laid.percent = level.percent
	end
	if laid.percent then
		api.nvim_buf_set_extmark(buf, v.ns, h.row, h.start, { end_col = #line, hl_group = style.marker(laid.percent) })
	end
	if laid.plan then
		put_pads(buf, v, h.row, laid.units, laid.plan, geo)
	end
	if level.rule then
		api.nvim_buf_set_extmark(buf, v.ns, h.row, 0, {
			virt_lines = { { { string.rep("─", geo.text), style.rule } } },
		})
	end
	v.laid[h.row] = laid
end

-- Lays out the headings on rows [first, last) of the window's buffer. heads are those headings.
local function lay_rows(win, first, last, heads)
	local v = view_of(win)
	local buf = api.nvim_win_get_buf(win)
	if v.buf ~= buf then
		if v.buf and api.nvim_buf_is_valid(v.buf) then
			api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
		end
		v.buf, v.key, v.laid, v.top = buf, nil, {}, nil
	end
	if not buffers[buf] then
		return
	end
	local geo = geometry(win)
	if v.key ~= geo.key then
		first, last = 0, api.nvim_buf_line_count(buf)
		heads = heading.find(buf, first, last)
		v.key = geo.key
	end
	api.nvim_buf_clear_namespace(buf, v.ns, first, last)
	for row in pairs(v.laid) do
		if row >= first and row < last then
			v.laid[row] = nil
		end
	end
	for _, h in pairs(heads) do
		lay(v, buf, h, geo)
	end
end

local function style_rows(buf, first, last, heads)
	api.nvim_buf_clear_namespace(buf, ns, first, last)
	for _, h in pairs(heads) do
		local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
		api.nvim_buf_set_extmark(buf, ns, h.row, h.start, {
			end_col = #line,
			hl_group = style.group(h.level),
			priority = STYLE_PRIORITY,
		})
	end
end

-- Lays out rows [first, last) of buf, and the rows treesitter reported changed, in every window.
local function refresh_rows(buf, first, last)
	local heads = heading.find(buf, first, last)
	for _, r in ipairs(heading.take_changed(buf)) do
		local f, l = r[1], math.min(r[2], api.nvim_buf_line_count(buf))
		if f < first or l > last then
			heads = vim.tbl_extend("force", heads, heading.find(buf, f, l))
			first, last = math.min(first, f), math.max(last, l)
		end
	end
	style_rows(buf, first, last, heads)
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		lay_rows(win, first, last, heads)
	end
end

local function refresh_window(win)
	local buf = api.nvim_win_get_buf(win)
	local last = api.nvim_buf_line_count(buf)
	lay_rows(win, 0, last, heading.find(buf, 0, last))
end

-- Whether the window's marks were laid out for another buffer or another geometry.
local function stale(win)
	local buf = api.nvim_win_get_buf(win)
	local v = views[win]
	if not buffers[buf] then
		return v ~= nil and v.buf ~= buf
	end
	return not v or v.buf ~= buf or v.key ~= geometry(win).key
end

-- Shows the reserved row of an enlarged heading on the window's topline: nvim 0.12.7 draws the
-- virt_lines above the topline only when 'topfill' is above 0. After the user scrolls just that
-- row away, keeps it so. scrolled is whether the call follows WinScrolled.
local function keep_topfill(win, scrolled)
	local v = views[win]
	if not scale or not v or not api.nvim_win_is_valid(win) or v.buf ~= api.nvim_win_get_buf(win) then
		return
	end
	api.nvim_win_call(win, function()
		local view = vim.fn.winsaveview()
		local last = v.top
		local sent_up = last ~= nil and last.topline == view.topline
			and (last.sent_up or scrolled and last.topfill > 0 and view.topfill == 0)
		local laid = v.laid[view.topline - 1]
		if laid and laid.plan and view.topfill == 0 and not sent_up then
			vim.fn.winrestview({ topfill = 1 })
			view.topfill = 1
		end
		v.top = { topline = view.topline, topfill = view.topfill, sent_up = sent_up }
	end)
end

local function setup_window(win)
	api.nvim_set_option_value("conceallevel", 2, { scope = "local", win = win })
end

local function on_lines(b, buf, first, last_old, last_new)
	-- The marks move with the text. The laid rows must too.
	local delta = last_new - last_old
	if delta ~= 0 then
		for _, v in pairs(views) do
			if v.buf == buf then
				local moved = {}
				for row, laid in pairs(v.laid) do
					if row < first then
						moved[row] = laid
					elseif row >= last_old then
						moved[row + delta] = laid
					end
				end
				v.laid = moved
			end
		end
	end
	-- A deleted heading leaves its marks on row first.
	local last = math.max(last_new, first + 1)
	b.dirty = b.dirty and { math.min(b.dirty[1], first), math.max(b.dirty[2], last) } or { first, last }
	refresh_rows(buf, first, math.min(last, api.nvim_buf_line_count(buf)))
end

local function detach(buf)
	buffers[buf] = nil
	heading.forget(buf)
	api.nvim_clear_autocmds({ group = group, buffer = buf })
	if api.nvim_buf_is_valid(buf) then
		api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	end
	for win, v in pairs(views) do
		if v.buf == buf then
			if api.nvim_buf_is_valid(buf) then
				api.nvim_buf_clear_namespace(buf, v.ns, 0, -1)
			end
			views[win] = nil
		end
	end
end

local function attach(buf)
	if buffers[buf] or not heading.supports(buf) then
		return
	end
	local b = {}
	buffers[buf] = b
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		setup_window(win)
	end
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
				refresh_rows(buf, 0, api.nvim_buf_line_count(buf))
			end
		end,
		on_detach = function()
			if buffers[buf] == b then
				detach(buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
		group = group,
		buffer = buf,
		callback = function(args)
			local b = buffers[args.buf]
			local dirty = b and b.dirty
			if dirty then
				b.dirty = nil
				refresh_rows(args.buf, dirty[1], math.min(dirty[2], api.nvim_buf_line_count(args.buf)))
				for _, win in ipairs(vim.fn.win_findbuf(args.buf)) do
					keep_topfill(win, false)
				end
			end
		end,
	})
	refresh_rows(buf, 0, api.nvim_buf_line_count(buf))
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
				for _, win in ipairs(vim.fn.win_findbuf(args.buf)) do
					keep_topfill(win, false)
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
			if buffers[api.nvim_win_get_buf(win)] then
				setup_window(win)
			end
			if stale(win) then
				refresh_window(win)
			end
			keep_topfill(win, false)
		end,
	})
	api.nvim_create_autocmd("WinScrolled", {
		group = group,
		callback = function()
			for win in pairs(vim.v.event) do
				local id = tonumber(win)
				if id then
					keep_topfill(id, true)
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinResized", {
		group = group,
		callback = function()
			for _, win in ipairs(vim.v.event.windows) do
				if stale(win) then
					refresh_window(win)
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local win = tonumber(args.match)
			local v = views[win]
			if v and v.buf and api.nvim_buf_is_valid(v.buf) then
				api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
			end
			views[win] = nil
		end,
	})
	-- The window's width can change with no event, as when 'signcolumn' is auto and a sign appears.
	-- on_end sees the new width before the flush, and the layout made here is drawn in that flush.
	api.nvim_set_decoration_provider(api.nvim_create_namespace("markdown_style.provider"), {
		on_end = function()
			for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
				if stale(win) then
					refresh_window(win)
				end
			end
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
