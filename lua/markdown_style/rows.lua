-- The screen rows of markdown buffers (design.md 折り返し, 配置し直す時機). Every row the plugin
-- adds is a wrapped row of its own buffer line, made of inline virt_text: it puts no virt_lines,
-- hides no line, and never writes a window's view. A line takes as many rows whether nvim
-- conceals it or reveals its source.
--
-- Data:
--   Doc  (per buffer): the units of the text, by first row. on_lines moves the units below an edit
--        and marks the edited rows dirty; the next read scans the dirty rows again, widened to whole
--        units and to the rows treesitter reports changed.
--   View (per window): a namespace scoped to the window, the geometry and the revealed rows it laid
--        out with. Its marks are a pure function of (unit text, geometry, revealed), placed by a
--        diff of each mark's position and signature, so that marks that still hold stay.
-- Triggers: the text changes (TextChanged*, or the next redraw when nvim draws first); the
-- geometry changes (OptionSet, WinResized, VimResized, BufWinEnter, WinNew, or the end of a redraw
-- when a width changed with no event); the rows nvim reveals change (each window's redraw). A scroll
-- changes none of them.
local api = vim.api
local heading = require("markdown_style.heading")
local options = require("markdown_style.options")
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false
local group = api.nvim_create_augroup("markdown_style", { clear = true })

---@class markdown_style.DocUnit What the plugin lays out on rows [first, last] of a buffer.
---@field kind "heading"
---@field first integer
---@field last integer
---@field h markdown_style.Heading

---@class markdown_style.Doc
---@field units table<integer, markdown_style.DocUnit> By first row.
---@field dirty integer[]? The rows [first, last) of the text as it is now that changed and are not
---read yet.

---@type table<integer, markdown_style.Doc>
local docs = {}

---@class markdown_style.View
---@field win integer
---@field buf integer
---@field ns integer Scoped to the window.
---@field geo markdown_style.ScreenGeo? The geometry it laid out with.
---@field span integer[] The rows [first, last) it laid out as revealed.
---@field sigs table<integer, string> The signature of each of its marks, by id.

---@type table<integer, markdown_style.View>
local views = {}

-- The namespaces of forgotten views: nvim keeps a namespace for the session.
---@type integer[]
local spare = {}
local made = 0

-- ------------------------------------------------------------------ the fence lines

-- nvim's markdown highlights query hides the lines of a code fence with conceal_lines. The plugin
-- hides no line: each markdown buffer gets a highlighter of its own whose markdown query is the
-- runtime's without conceal_lines, so a fence line is a row, blank as nvim conceals its text.
-- Every highlighter that the ftplugin, :edit or vim.treesitter.start() makes in its place is
-- replaced at the plugin's next event on the buffer (design.md conceal と見せる行).
---@type table<vim.treesitter.highlighter, true>
local own = setmetatable({}, { __mode = "k" })
local fence_query ---@type string?

local function query_text()
	if not fence_query then
		local parts = {}
		for _, file in ipairs(vim.treesitter.query.get_files("markdown", "highlights")) do
			local f = io.open(file)
			if f then
				parts[#parts + 1] = f:read("*a")
				f:close()
			end
		end
		fence_query = table.concat(parts, "\n"):gsub('%(#set!%s+"?conceal_lines"?%s+""%s*%)', "")
	end
	return fence_query
end

local function show_fences(buf)
	local highlighter = vim.treesitter.highlighter.active[buf]
	if not highlighter or own[highlighter] or highlighter.tree:lang() ~= "markdown" then
		return
	end
	local parser = highlighter.tree
	vim.treesitter.stop(buf)
	own[vim.treesitter.highlighter.new(parser, { queries = { markdown = query_text() } })] = true
end

-- ------------------------------------------------------------------ the doc

-- Reads the dirty rows of buf again. Returns the rows [first, last) whose units may have changed,
-- or nil when none did.
---@return integer?, integer?
local function read(buf)
	local d = docs[buf]
	local dirty = d and d.dirty
	if not dirty then
		return nil
	end
	d.dirty = nil
	local first, last = dirty[1], dirty[2]
	local changed_first, changed_last = tree.take_changed(buf)
	if changed_first then
		first, last = math.min(first, changed_first), math.max(last, changed_last)
	end
	local count = api.nvim_buf_line_count(buf)
	first, last = math.max(first, 0), math.min(last, count)
	-- Widen to whole units: a unit is laid out from all its rows.
	for row, u in pairs(d.units) do
		if u.first < last and u.last >= first then
			first, last = math.min(first, u.first), math.max(last, u.last + 1)
		end
	end
	for row = first, last - 1 do
		d.units[row] = nil
	end
	if last > first then
		for row, h in pairs(tree.scan(buf, first, last).heads) do
			d.units[row] = { kind = "heading", first = row, last = row, h = h }
		end
	end
	return first, last
end

-- Rows [first, last) of the text became rows [first, last_new): move what lies below them.
local function on_lines(buf, first, last_old, last_new)
	local d = docs[buf]
	local delta = last_new - last_old
	if delta ~= 0 then
		local units = {}
		for row, u in pairs(d.units) do
			if row < first then
				units[row] = u
			elseif row >= last_old then
				u.first, u.last, u.h.row = u.first + delta, u.last + delta, u.h.row + delta
				units[row + delta] = u
			end
		end
		d.units = units
	end
	local function moved(row, inside)
		return row <= first and row or row >= last_old and row + delta or inside
	end
	local dirty = d.dirty or { first, last_new }
	d.dirty = { math.min(moved(dirty[1], first), first), math.max(moved(dirty[2], last_new), last_new) }
	for _, v in pairs(views) do
		if v.buf == buf then
			v.span = { moved(v.span[1], first), moved(v.span[2], last_new) }
		end
	end
end

-- ------------------------------------------------------------------ revealing

-- The letter of each mode in 'concealcursor', by the first char of nvim_get_mode().mode.
local LETTERS = { n = "n", s = "n", S = "n", ["\19"] = "n", r = "n", v = "v", V = "v", ["\22"] = "v", i = "i", R = "i", c = "c" }
local VISUAL = { v = true, V = true, ["\22"] = true, s = true, S = true, ["\19"] = true }

-- The rows [first, last) that nvim shows unconcealed in the window, as one range: the cursor's row
-- of the current window, unless 'concealcursor' holds the mode's letter, and the Visual area in
-- every window of the current buffer, unless its 'concealcursor' holds v. Every row at
-- 'conceallevel' 0 (nvim 0.13.0 conceal_cursor_reveals_line).
---@return integer[]
local function revealed(win)
	local cole, cocu = vim.wo[win].conceallevel, vim.wo[win].concealcursor
	if cole == 0 then
		return { 0, math.huge }
	end
	local cur = api.nvim_get_current_win()
	local mode = api.nvim_get_mode().mode:sub(1, 1)
	local row = api.nvim_win_get_cursor(cur)[1] - 1
	if VISUAL[mode] and api.nvim_win_get_buf(win) == api.nvim_win_get_buf(cur) and not cocu:find("v", 1, true) then
		local other = vim.fn.line("v") - 1
		return { math.min(other, row), math.max(other, row) + 1 }
	end
	if win == cur and not (LETTERS[mode] and cocu:find(LETTERS[mode], 1, true)) then
		return { row, row + 1 }
	end
	return { 0, 0 }
end

-- ------------------------------------------------------------------ drawing

-- Drawings by unit text and geometry: a drawing does not depend on where the unit is.
---@type table<string, markdown_style.Drawing>
local drawings = {}
local drawn_count = 0

---@param u markdown_style.DocUnit
---@return markdown_style.Drawing
local function drawing(buf, u, g)
	local h = u.h
	local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
	local active = vim.treesitter.highlighter.active[buf] ~= nil
	local key = table.concat({ line, h.level, h.start, h.content, h.stop, g.key, tostring(scale), tostring(active) }, "\0")
	local d = drawings[key]
	if not d then
		local links = heading.links(line, h)
		d = heading.draw(line, h, links, heading.hidden(buf, h, links), g, scale)
		if drawn_count > 4000 then
			drawings, drawn_count = {}, 0
		end
		drawings[key], drawn_count = d, drawn_count + 1
	end
	return d
end

local function hl_name(hl)
	return type(hl) == "table" and table.concat(hl, ",") or hl or ""
end

-- What tells two marks apart at one position.
local function signature(opts)
	local parts = { opts.end_col or "", opts.conceal or "", hl_name(opts.hl_group), opts.priority or "" }
	for _, chunk in ipairs(opts.virt_text or {}) do
		parts[#parts + 1] = chunk[1] .. "\1" .. hl_name(chunk[2])
	end
	return table.concat(parts, "\2")
end

-- Lays out the units on rows [first, last) of the view's buffer. Each mark that holds already
-- stays; nvim deletes the marks of a deleted row and brings none back on undo, as the rows that come
-- back are laid out again (design.md 配置し直す時機). Returns whether a mark changed.
---@param v markdown_style.View
---@return boolean
local function place(v, first, last)
	local d = docs[v.buf]
	local count = api.nvim_buf_line_count(v.buf)
	first, last = math.max(first, 0), math.min(last, count)
	if last <= first then
		return false
	end
	local changed = false
	local want = {}
	for row = first, last - 1 do
		local u = d.units[row]
		if u then
			local form = drawing(v.buf, u, v.geo)
			local marks = (u.first < v.span[2] and u.last >= v.span[1]) and form.revealed or form.drawn
			for _, m in ipairs(marks) do
				local sig = m.sig or signature(m.opts)
				m.sig = sig
				local key = u.first .. ":" .. m.col .. ":" .. sig
				want[key] = want[key] or {}
				table.insert(want[key], m)
			end
		end
	end
	for _, mark in ipairs(api.nvim_buf_get_extmarks(v.buf, v.ns, { first, 0 }, { last - 1, -1 }, {})) do
		local id = mark[1]
		local key = mark[2] .. ":" .. mark[3] .. ":" .. (v.sigs[id] or "")
		local list = want[key]
		if list and #list > 0 then
			table.remove(list)
		else
			api.nvim_buf_del_extmark(v.buf, v.ns, id)
			v.sigs[id] = nil
			changed = true
		end
	end
	for key, list in pairs(want) do
		local row = tonumber(key:match("^(%d+):"))
		for _, m in ipairs(list) do
			local opts = vim.tbl_extend("force", m.opts, { invalidate = true, undo_restore = false })
			local id = api.nvim_buf_set_extmark(v.buf, v.ns, row, m.col, opts)
			v.sigs[id] = m.sig
			changed = true
		end
	end
	return changed
end

-- ------------------------------------------------------------------ views

local function forget(win)
	local v = views[win]
	if v then
		if api.nvim_buf_is_valid(v.buf) then
			api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
		end
		spare[#spare + 1] = v.ns
	end
	views[win] = nil
end

-- The window's view, laid out for its buffer and geometry as they are now, or nil when the window
-- shows no attached buffer. Returns as a second value whether it laid out every row.
---@return markdown_style.View?, boolean?
local function view_of(win)
	local buf = api.nvim_win_get_buf(win)
	local v = views[win]
	if v and v.buf ~= buf then
		forget(win)
		v = nil
	end
	if not docs[buf] or api.nvim_win_get_config(win).relative ~= "" then
		return nil
	end
	if not v then
		local ns = table.remove(spare)
		if not ns then
			made = made + 1
			ns = api.nvim_create_namespace("markdown_style.win" .. made)
		end
		api.nvim__ns_set(ns, { wins = { win } })
		v = { win = win, buf = buf, ns = ns, span = { 0, 0 }, sigs = {} }
		views[win] = v
	end
	local g = screen.geo(win)
	if v.geo and v.geo.key == g.key then
		return v, false
	end
	v.geo, v.span = g, revealed(win)
	place(v, 0, api.nvim_buf_line_count(buf))
	return v, true
end

-- Lays out again the units that the window reveals now and did not when it laid them out, and
-- those it revealed then and does not now. Reads no geometry: a reveal changes no row's height.
---@param v markdown_style.View
local function sync_reveal(v)
	local span = revealed(v.win)
	local was = v.span
	if span[1] == was[1] and span[2] == was[2] then
		return
	end
	v.span = span
	for _, s in ipairs({ was, span }) do
		if s[2] > s[1] then
			place(v, s[1], math.min(s[2], api.nvim_buf_line_count(v.buf)))
		end
	end
end

-- In Insert mode, nvim chooses the window's topline for a typed key before TextChangedI lays the
-- rows out, and does not choose again until the next key: a heading typed on the last row would
-- leave the cursor below the window. nvim chooses again when it sees the cursor on a line other
-- than the one it last chose for, so the cursor goes to the next line, nvim counts the rows for it
-- (no topline is chosen for that line), and the cursor comes back. It ends where it was; nvim
-- moves the view, as it would at the next key.
local function settle(win)
	local pos = api.nvim_win_get_cursor(win)
	local count = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
	-- The completion menu holds the cursor's place: the rows settle at the next key.
	if count < 2 or not api.nvim_get_mode().mode:find("^[iR]") or vim.fn.pumvisible() == 1 then
		return
	end
	vim.fn.cursor(pos[1] < count and pos[1] + 1 or pos[1] - 1, 1)
	vim.fn.line("w$")
	api.nvim_win_set_cursor(win, pos)
end

-- Reads the changed rows of buf and lays them out in every window that shows it. After a text
-- change (changed), nvim has drawn nothing yet with the new rows.
local function update(buf, changed)
	local first, last = read(buf)
	local current = api.nvim_get_current_win()
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		local v, whole = view_of(win)
		if v and (whole or (first and place(v, first, last))) and changed and win == current then
			settle(win)
		end
	end
end

-- Gives the window a view that is laid out as it is now: its buffer's text, its geometry, and the
-- rows it reveals.
local function sync(win)
	if not api.nvim_win_is_valid(win) then
		return
	end
	local buf = api.nvim_win_get_buf(win)
	if docs[buf] and docs[buf].dirty then
		update(buf)
	end
	local v = view_of(win)
	if v then
		sync_reveal(v)
	elseif views[win] then
		forget(win)
	end
end

local function sync_all()
	for _, win in ipairs(api.nvim_list_wins()) do
		sync(win)
	end
end

-- ------------------------------------------------------------------ gj and gk

-- nvim's gj and gk step over the screen rows of a line in cells of its virtual columns, and leave
-- the cursor on the char it had when a row holds only chunks: a heading's row above its text, its
-- rule. The motion repeats until the cursor's screen row or char changes (design.md 折り返し).
local function screen_move(keys)
	local function at()
		local c = api.nvim_win_get_cursor(0)
		return c[1] .. ":" .. c[2] .. ":" .. vim.fn.winline()
	end
	for _ = 1, vim.v.count1 do
		local before = at()
		for _ = 1, 16 do
			vim.cmd("normal! " .. keys)
			if at() ~= before then
				break
			end
		end
	end
end

local MOVES = { "gj", "gk" }

local function map_moves(buf)
	for _, keys in ipairs(MOVES) do
		vim.keymap.set({ "n", "x" }, keys, function()
			screen_move(keys)
		end, { buffer = buf, desc = "markdown_style: " .. keys .. " over the rows the plugin adds" })
	end
end

local function unmap_moves(buf)
	for _, keys in ipairs(MOVES) do
		for _, mode in ipairs({ "n", "x" }) do
			pcall(vim.keymap.del, mode, keys, { buffer = buf })
		end
	end
end

-- ------------------------------------------------------------------ buffers

local function detach(buf)
	docs[buf] = nil
	api.nvim_clear_autocmds({ group = group, buffer = buf })
	if api.nvim_buf_is_valid(buf) then
		unmap_moves(buf)
	end
	for win, v in pairs(views) do
		if v.buf == buf then
			forget(win)
		end
	end
	options.detach(buf)
end

local function attach(buf)
	if docs[buf] or not tree.supports(buf) then
		return
	end
	local d = { units = {}, dirty = { 0, api.nvim_buf_line_count(buf) } }
	docs[buf] = d
	options.attach(buf)
	map_moves(buf)
	show_fences(buf)
	api.nvim_buf_attach(buf, false, {
		on_lines = function(_, _, _, first, last_old, last_new)
			-- A detached buffer, or one attached again since, stops this callback.
			if docs[buf] ~= d then
				return true
			end
			on_lines(buf, first, last_old, last_new)
		end,
		on_reload = function()
			-- nvim replaced every row, and left the marks of the old rows where they were.
			if docs[buf] == d then
				for win, v in pairs(views) do
					if v.buf == buf then
						forget(win)
					end
				end
				d.units, d.dirty = {}, { 0, api.nvim_buf_line_count(buf) }
				update(buf)
			end
		end,
		-- nvim calls this before it unloads the buffer, which is still valid.
		on_detach = function()
			if docs[buf] == d then
				detach(buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
		group = group,
		buffer = buf,
		callback = function()
			update(buf, true)
		end,
	})
	update(buf)
end

-- oil.nvim's preview starts treesitter on a buffer with no filetype. The one event that the start
-- fires, Syntax, comes before the highlighter is active (design.md 見出しを見つける).
local function highlighted_markdown(buf)
	local highlighter = vim.treesitter.highlighter.active[buf]
	return vim.bo[buf].filetype == "" and highlighter ~= nil and highlighter.tree:lang() == "markdown"
end

-- The options that change how a window wraps or reveals a line (screen.geo, revealed).
local OPTIONS = {
	"number",
	"relativenumber",
	"signcolumn",
	"foldcolumn",
	"showbreak",
	"breakindent",
	"breakindentopt",
	"linebreak",
	"wrap",
	"numberwidth",
	"breakat",
	"cpoptions",
	"statuscolumn",
	"conceallevel",
	"concealcursor",
	"formatlistpat",
	"tabstop",
	"vartabstop",
	"ambiwidth",
	"listchars",
	"list",
	"display",
}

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
				if docs[args.buf] then
					options.add_quote(args.buf)
					show_fences(args.buf)
				end
			elseif docs[args.buf] then
				detach(args.buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
		group = group,
		callback = function(args)
			local win = api.nvim_get_current_win()
			local buf = api.nvim_win_get_buf(win)
			if docs[buf] then
				-- In WinNew, the previous window is the one that the new window came from.
				options.window(win, args.event == "WinNew" and vim.fn.win_getid(vim.fn.winnr("#")) or nil)
				show_fences(buf)
			elseif highlighted_markdown(buf) then
				attach(buf)
			end
			sync(win)
		end,
	})
	api.nvim_create_autocmd({ "WinResized", "VimResized", "WinEnter" }, {
		group = group,
		callback = sync_all,
	})
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = OPTIONS,
		callback = sync_all,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			forget(tonumber(args.match))
		end,
	})
	api.nvim_set_decoration_provider(api.nvim_create_namespace("markdown_style.provider"), {
		-- nvim can draw before TextChanged: after an API change to a buffer that is not the current
		-- one, `:normal! x | redraw`, the completion menu.
		on_start = function()
			for buf, d in pairs(docs) do
				if d.dirty then
					update(buf)
				end
			end
		end,
		-- The rows nvim reveals follow the cursor, the mode, the Visual area and the window, and
		-- 'incsearch' moves the cursor to a match only while nvim draws. A reveal changes no row's
		-- height, so laying it out here moves no row.
		on_win = function(_, win)
			local v = views[win]
			if v and v.buf == api.nvim_win_get_buf(win) and v.geo then
				sync_reveal(v)
			end
		end,
		-- A window's width can change with no event, as when 'signcolumn' is auto and a sign comes.
		-- Laid out here, the rows are drawn again before the flush.
		on_end = function()
			for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
				if views[win] or docs[api.nvim_win_get_buf(win)] then
					view_of(win)
				end
			end
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
