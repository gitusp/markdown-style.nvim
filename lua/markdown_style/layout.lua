-- Lays out the headings and the pipe tables of markdown buffers, per window, and keeps the layout
-- in step with the text, the windows, and the options (design.md 配置し直す時機).
local api = vim.api
local heading = require("markdown_style.heading")
local list = require("markdown_style.list")
local pipe_table = require("markdown_style.pipe_table")
local plan = require("markdown_style.plan")
local quote = require("markdown_style.quote")
local style = require("markdown_style.style")

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false
-- Whether nvim__ns_set scopes a namespace to one window. Without it, the windows of a buffer share
-- one layout (design.md 折り返し).
local scoped = false

-- The marks that hold in every window. A view's ns holds the marks of its own layout.
local ns = api.nvim_create_namespace("markdown_style")
-- The > that on_win draws on the continuation rows of quoted lines, for one redraw.
local qns = api.nvim_create_namespace("markdown_style.quotes")
-- Above treesitter's highlights, so that the H6 color wins.
local STYLE_PRIORITY = vim.hl.priorities.treesitter + 1
local group = api.nvim_create_augroup("markdown_style", { clear = true })

-- Puts a mark that nvim deletes with its row, and does not bring back on undo. Any other mark of a
-- deleted row moves to the next row, which is not laid out again, and nvim counts it there when it
-- places the cursor (design.md 配置し直す時機).
local function mark(buf, namespace, row, col, opts)
	opts.invalidate, opts.undo_restore = true, false
	return api.nvim_buf_set_extmark(buf, namespace, row, col, opts)
end

---@class markdown_style.Buffer
---@field dirty integer[]? The rows [first, last) of the text as it is now that changed and are not
---laid out yet.

---@type table<integer, markdown_style.Buffer>
local buffers = {}

---@class markdown_style.Laid What a window shows for one heading row.
---@field level integer
---@field percent integer? The scale marker on the heading, if any.
---@field plan markdown_style.Plan? The pads, for an enlarged heading.
---@field units markdown_style.Unit[]? The units the plan places.
---@field conceal markdown_style.Hidden[]? What nvim hides of the heading when it conceals the row.
---@field columns integer[]? For an enlarged heading: the screen column, from the text area's
---left, where its first segment starts, and where its later segments start.
---@field revealed boolean? For an enlarged heading: whether it was laid out as nvim shows the
---row the cursor reveals, with nothing hidden.

---@class markdown_style.LaidTable What a window shows for one pipe table (design.md 表).
---@field last integer The table's last row.
---@field revealed boolean Whether it was laid out with a row the cursor reveals, as source.
---@field marks integer[] Its extmarks in the view's tns, none when it shows as source.

---@class markdown_style.View The marks that depend on the window: two namespaces, scoped to the
---window. Without nvim__ns_set, one view per buffer holds the marks for all its windows.
---@field ns integer The headings' marks, cleared by row.
---@field tns integer The tables' marks, deleted by id. A table's virt_lines sit on a row outside
---the table, one that heading marks are cleared from, and that another table may draw on too.
---@field win integer? The window, when the namespaces are scoped to it.
---@field buf integer? The buffer laid out.
---@field geo markdown_style.Geometry? The geometry laid out for.
---@field laid table<integer, markdown_style.Laid> By row.
---@field waiting table<integer, true> By row. The headings far from the cursor, not laid out yet. A
---heading row is in laid or in waiting, never both.
---@field tables table<integer, markdown_style.LaidTable> By first row.
---@field waiting_tables table<integer, integer> The last row, by first row. The tables far from the
---cursor, not laid out yet. A table is in tables or in waiting_tables, never both.

-- By window when scoped, else by buffer.
---@type table<integer, markdown_style.View>
local views = {}

---@class markdown_style.Top What a window showed above its topline, for keep_topfill.
---@field topline integer
---@field topfill integer
---@field sent_up boolean Whether the user scrolled the reserved row above the topline away.

---@type table<integer, markdown_style.Top>
local tops = {}

-- The keys that scroll the view down by rows, as vim.on_key gets them after mappings. Only these
-- send the reserved row above the topline away on purpose: zz, zt and z. on the first lines of the
-- buffer drop 'topfill' to 0 as well (design.md 空きセルと予約行).
local ROW_SCROLLS = {
	[vim.keycode("<C-e>")] = true,
	[vim.keycode("<ScrollWheelDown>")] = true,
}
-- Whether nvim took a key of ROW_SCROLLS since it last drew.
local row_scrolled = false

---@class markdown_style.Geometry What a window's wrapping depends on.
---@field width integer The window's width.
---@field text integer The columns of the first row of a line.
---@field span integer The columns of a continuation row, 'showbreak' and the indent included.
---@field showbreak integer The width of 'showbreak'.
---@field number integer The number column's width that 'cpoptions' n gives continuation rows.
---@field rule integer The width of a rule line: the text area, and the number column with 'cpo' n.
---@field wrap boolean
---@field conceallevel integer
---@field one_row boolean? Headings must fit one row: windows of different widths share the layout.
---@field breakindent { shift: integer, min: integer, sbr: boolean, column: integer, list: integer }?
---@field formatlistpat string The 'formatlistpat' that nvim matches 'breakindentopt' list with.
---@field key string

local function wopt(win, name)
	return api.nvim_get_option_value(name, { win = win })
end

---@return markdown_style.Geometry
local function geometry(win)
	local info = vim.fn.getwininfo(win)[1]
	local text = info.width - info.textoff
	local showbreak = wopt(win, "showbreak")
	showbreak = showbreak == "NONE" and "" or showbreak
	local number = 0
	local nu, rnu = wopt(win, "number"), wopt(win, "relativenumber")
	if vim.o.cpoptions:find("n", 1, true) and (nu or rnu) and wopt(win, "statuscolumn") == "" then
		local count = nu and api.nvim_buf_line_count(api.nvim_win_get_buf(win)) or api.nvim_win_get_height(win)
		number = math.max(wopt(win, "numberwidth"), #tostring(count) + 1)
	end
	local breakindent
	if wopt(win, "breakindent") then
		breakindent = { shift = 0, min = 20, sbr = false, column = 0, list = 0 }
		for item in wopt(win, "breakindentopt"):gmatch("[^,]+") do
			local name, value = item:match("^(%a+):?(-?%d*)$")
			if name == "shift" or name == "min" or name == "column" or name == "list" then
				breakindent[name] = tonumber(value) or breakindent[name]
			elseif name == "sbr" then
				breakindent.sbr = true
			end
		end
	end
	-- nvim falls back to the global value when the buffer's is empty (get_flp_value).
	local flp = api.nvim_get_option_value("formatlistpat", { buf = api.nvim_win_get_buf(win) })
	flp = flp ~= "" and flp or vim.go.formatlistpat
	local geo = {
		width = info.width,
		text = text,
		span = text + number,
		showbreak = vim.fn.strdisplaywidth(showbreak),
		number = number,
		rule = text + number,
		wrap = wopt(win, "wrap"),
		conceallevel = wopt(win, "conceallevel"),
		breakindent = breakindent,
		formatlistpat = flp,
	}
	geo.key = table.concat({
		geo.width,
		geo.text,
		geo.span,
		showbreak,
		tostring(geo.wrap),
		tostring(wopt(win, "linebreak")),
		vim.o.breakat,
		tostring(breakindent ~= nil),
		wopt(win, "breakindentopt"),
		wopt(win, "conceallevel"),
		wopt(win, "concealcursor"),
		flp,
	}, "|")
	return geo
end

-- The windows a view's marks show in.
---@return integer[]
local function view_windows(v)
	if v.win then
		return { v.win }
	end
	return vim.fn.win_findbuf(v.buf)
end

-- The geometry of a view. Windows of different geometries that share one layout get the
-- narrowest window's width, and headings that fit one row.
---@return markdown_style.Geometry?
local function view_geometry(v)
	local wins = view_windows(v)
	if #wins == 0 then
		return nil
	end
	local geo = geometry(wins[1])
	for i = 2, #wins do
		local other = geometry(wins[i])
		if other.key ~= geo.key then
			geo.one_row = true
			geo.text = math.min(geo.text, other.text)
			geo.width = math.max(geo.width, other.width)
			geo.rule = math.max(geo.rule, other.rule)
			geo.key = geo.key .. "/" .. other.key
		end
	end
	return geo
end

local function clear_view(v)
	if v.buf and api.nvim_buf_is_valid(v.buf) then
		api.nvim_buf_clear_namespace(v.buf, v.ns, 0, -1)
		api.nvim_buf_clear_namespace(v.buf, v.tns, 0, -1)
	end
end

-- The view whose marks the window shows, made for the window's buffer.
---@return markdown_style.View
local function view_of(win)
	local buf = api.nvim_win_get_buf(win)
	local key = scoped and win or buf
	local v = views[key]
	if not v then
		v = {
			ns = api.nvim_create_namespace(scoped and "markdown_style.win" .. win or "markdown_style.wins"),
			tns = api.nvim_create_namespace(scoped and "markdown_style.tables" .. win or "markdown_style.tables"),
			laid = {},
			waiting = {},
			tables = {},
			waiting_tables = {},
		}
		if scoped then
			api.nvim__ns_set(v.ns, { wins = { win } })
			api.nvim__ns_set(v.tns, { wins = { win } })
			v.win = win
		end
		views[key] = v
	end
	if v.buf ~= buf then
		clear_view(v)
		v.buf, v.geo, v.laid, v.waiting, v.tables, v.waiting_tables = buf, nil, {}, {}, {}, {}
	end
	return v
end

local function forget_view(key)
	local v = views[key]
	if v then
		clear_view(v)
	end
	views[key] = nil
end

-- Each 'formatlistpat' compiled, or false when it does not compile: nvim then adds no list indent.
---@type table<string, vim.regex|false>
local list_patterns = {}

-- The bytes [start, stop) of the list marker that the pattern matches on line, if any.
---@return integer?, integer?
local function list_marker(pattern, line)
	local regex = list_patterns[pattern]
	if regex == nil then
		local ok, compiled = pcall(vim.regex, pattern)
		regex = ok and compiled
		list_patterns[pattern] = regex
	end
	if regex then
		return regex:match_str(line)
	end
end

-- The indent of the continuation rows of `line`: nvim 0.12.7's get_breakindent_win. It holds the
-- number column with 'cpoptions' n, and comes after 'showbreak' with sbr.
local function indent_of(geo, line)
	if not geo.breakindent then
		return 0
	end
	local b = geo.breakindent
	local own = vim.fn.strdisplaywidth(line:match("^[ \t]*"))
	local start, stop
	if b.list ~= 0 and b.column <= 0 then
		start, stop = list_marker(geo.formatlistpat, line)
	end
	if start then
		-- A negative list puts the width of the match in place of the line's indent.
		own = b.list < 0 and vim.fn.strdisplaywidth(line:sub(start + 1, stop)) or own + b.list
	end
	local indent = (b.column > 0 and b.column or own + b.shift) + geo.number
	if b.sbr then
		indent = indent - geo.showbreak
	end
	return math.max(0, math.min(indent, math.max(0, geo.span - b.min)))
end

-- The room the geometry gives the heading on `line`.
---@return markdown_style.Rows
local function rows_of(geo, line, h)
	local first = geo.wrap and geo.text or math.huge
	return {
		first = first - vim.fn.strdisplaywidth(line:sub(1, h.start)),
		next = geo.span - geo.showbreak - indent_of(geo, line),
		breaks = geo.wrap and not geo.one_row,
	}
end

-- Whether nvim wraps the laid out heading as planned in every window of the view: the screen rows
-- of the line, and the first column of each segment after the first.
local function verify(v, h, line, laid, geo, rows)
	local p = laid.plan
	for _, win in ipairs(view_windows(v)) do
		local height = api.nvim_win_text_height(win, { start_row = h.row, end_row = h.row, start_vcol = 0 }).all
		if height ~= p.rows then
			return false
		end
		for s = 2, #p.segments do
			local u = laid.units[p.segments[s]]
			local first = vim.fn.matchstr(line:sub(u.start + 1), "^.")
			local want = geo.text + (2 * s - 3) * geo.span + (geo.span - rows.next)
			local last = vim.fn.virtcol({ h.row + 1, u.start + 1 }, true, win)[2]
			if last - api.nvim_strwidth(first) ~= want then
				return false
			end
		end
	end
	return true
end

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
local function reveal_context()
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
		o = { wopt(win, "conceallevel"), wopt(win, "concealcursor") }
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

local function view_revealed(v, first, last, ctx)
	for _, win in ipairs(view_windows(v)) do
		if revealed(win, first, last, ctx) then
			return true
		end
	end
	return false
end

-- In insert mode, the row right below a table counts as one of its rows: what is typed there joins
-- the table (design.md 表).
local function table_revealed(v, first, last, ctx)
	return view_revealed(v, first, ctx.letter == "i" and last + 1 or last, ctx)
end

-- Puts the window marks of one heading, after clearing what its row had.
local function place(v, h, line, laid, geo)
	local buf = v.buf
	api.nvim_buf_clear_namespace(buf, v.ns, h.row, h.row + 1)
	if laid.percent then
		local marker = style.marker(laid.percent)
		mark(buf, v.ns, h.row, h.start, { end_col = #line, hl_group = marker })
		-- nvim draws a replacement char in the conceal's own hl, which has no marker and would cut
		-- the GUI's run. The same conceal with the marker, at a higher priority, draws it in the run.
		if geo.conceallevel > 0 and geo.conceallevel < 3 then
			for _, r in ipairs(laid.conceal) do
				if r.char ~= "" then
					mark(buf, v.ns, h.row, r.s, {
						end_col = math.min(r.e, #line),
						conceal = r.char,
						hl_group = marker,
						priority = 200,
					})
				end
			end
		end
	end
	if laid.plan then
		-- At the line's end: nvim 0.12.7 draws the virt_lines of a row in the order of their marks'
		-- columns, so a table drawn above the row from column 0 stays above the reserved row.
		mark(buf, v.ns, h.row, #line, {
			virt_lines = { { { string.rep(" ", geo.width), style.pad } } },
			virt_lines_above = true,
		})
		for i, pad in pairs(laid.plan.pads) do
			if pad > 0 then
				mark(buf, v.ns, h.row, laid.units[i].stop, {
					virt_text = { { string.rep(" ", pad), style.pad } },
					virt_text_pos = "inline",
					right_gravity = false,
				})
			end
		end
	end
	if style.levels[h.level].rule then
		mark(buf, v.ns, h.row, 0, { virt_lines = { { { string.rep("─", geo.rule), style.rule } } } })
	end
end

local function lay(v, h, geo, ctx)
	local level = style.levels[h.level]
	local line = api.nvim_buf_get_lines(v.buf, h.row, h.row + 1, false)[1]
	local laid = { level = h.level } ---@type markdown_style.Laid
	v.laid[h.row] = laid
	if scale and level.percent ~= 100 then
		laid.conceal = geo.conceallevel > 0 and heading.hidden(v.buf, h) or {}
	end
	if scale and level.percent < 100 then
		laid.percent = level.percent
	elseif scale and level.percent > 100 then
		laid.revealed = view_revealed(v, h.row, h.row, ctx)
		laid.units = heading.units(line, h.start, laid.revealed and {} or laid.conceal, geo.conceallevel)
		local rows = rows_of(geo, line, h)
		laid.columns = { geo.text - rows.first, geo.text - rows.next }
		-- At the level's size, wrapped if it must; else on one row, as large as fits.
		for _, try in ipairs({ plan.plan, plan.shrink }) do
			laid.plan = try(laid.units, level.percent, rows)
			if laid.plan then
				laid.percent = laid.plan.percent
				place(v, h, line, laid, geo)
				if verify(v, h, line, laid, geo, rows) then
					return
				end
			end
		end
		laid.plan, laid.percent = nil, nil
	end
	place(v, h, line, laid, geo)
end

local function forget_table(v, first)
	local laid = v.tables[first]
	if laid then
		for _, id in ipairs(laid.marks) do
			api.nvim_buf_del_extmark(v.buf, v.tns, id)
		end
	end
	v.tables[first], v.waiting_tables[first] = nil, nil
end

local function forget_tables(v, first, last)
	for f, laid in pairs(v.tables) do
		if f < last and laid.last >= first then
			forget_table(v, f)
		end
	end
	for f, l in pairs(v.waiting_tables) do
		if f < last and l >= first then
			forget_table(v, f)
		end
	end
end

---@param t markdown_style.TableSpan
local function lay_table(v, t, geo, ctx)
	local laid = { last = t.last, revealed = table_revealed(v, t.first, t.last, ctx), marks = {} }
	v.tables[t.first] = laid
	if laid.revealed then
		return
	end
	local row, above = pipe_table.anchor(v.buf, t)
	local model = row and pipe_table.read(v.buf, t)
	local lines = model and pipe_table.draw(model, geo.text)
	if not lines then
		return
	end
	-- With 'cpoptions' n, nvim draws virt_lines from the number column.
	if geo.number > 0 then
		for _, line in ipairs(lines) do
			table.insert(line, 1, { string.rep(" ", geo.number) })
		end
	end
	-- nvim 0.12.7 draws the virt_lines of a row in the order of their marks' columns. Above the row
	-- from column 0, and below it from the line's end, the table stays outside a heading's reserved
	-- row and rule line.
	local col = above and 0 or #api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1]
	laid.marks = {
		api.nvim_buf_set_extmark(v.buf, v.tns, t.first, 0, { end_row = t.last, conceal_lines = "" }),
		api.nvim_buf_set_extmark(v.buf, v.tns, row, col, { virt_lines = lines, virt_lines_above = above }),
	}
end

-- Lays out the headings on rows [first, last) of the view's buffer near a window's cursor. The
-- rest wait for on_win. heads are the headings on those rows.
---@param tables table<integer, markdown_style.TableSpan>? The tables that reach into rows
---[first - 1, last + 1), to lay out again. Nil leaves the tables as they are.
---@param ctx markdown_style.Reveal?
local function lay_rows(v, first, last, heads, tables, ctx)
	local geo = view_geometry(v)
	if not geo then
		return
	end
	if geo.key ~= (v.geo and v.geo.key) then
		first, last = 0, api.nvim_buf_line_count(v.buf)
		heads = heading.find(v.buf, first, last)
		tables = pipe_table.find(v.buf, first, last)
		v.geo = geo
	end
	api.nvim_buf_clear_namespace(v.buf, v.ns, first, last)
	for _, rows in ipairs({ v.laid, v.waiting }) do
		for row in pairs(rows) do
			if row >= first and row < last then
				rows[row] = nil
			end
		end
	end
	-- Around the cursor, not the topline: reading the topline can move the view.
	local near = {}
	for _, win in ipairs(view_windows(v)) do
		local row, height = api.nvim_win_get_cursor(win)[1] - 1, api.nvim_win_get_height(win)
		near[#near + 1] = { row - height, row + height }
	end
	local function far(top, bottom)
		for _, r in ipairs(near) do
			if bottom >= r[1] and top <= r[2] then
				return false
			end
		end
		return true
	end
	ctx = ctx or reveal_context()
	for _, h in pairs(heads) do
		if far(h.row, h.row) then
			v.waiting[h.row] = true
		else
			lay(v, h, geo, ctx)
		end
	end
	if tables then
		forget_tables(v, first - 1, last + 1)
		for _, t in pairs(tables) do
			if far(t.first, t.last) then
				v.waiting_tables[t.first] = t.last
			else
				lay_table(v, t, geo, ctx)
			end
		end
	end
end

-- Only on_win lays out waiting tables: laid in on_start, a tall table pushed the cursor's row out
-- of the window (design.md 配置し直す時機).
---@param ctx markdown_style.Reveal
local function lay_waiting_tables(v, first, last, ctx)
	for f, l in pairs(v.waiting_tables) do
		if f < last and l >= first then
			v.waiting_tables[f] = nil
			lay_table(v, { first = f, last = l }, v.geo, ctx)
		end
	end
end

---@param ctx markdown_style.Reveal
local function lay_waiting(v, first, last, ctx)
	local rows = {}
	for row in pairs(v.waiting) do
		if row >= first and row < last then
			rows[#rows + 1] = row
		end
	end
	if #rows == 0 then
		return
	end
	table.sort(rows)
	local heads = heading.find(v.buf, rows[1], rows[#rows] + 1)
	for _, row in ipairs(rows) do
		v.waiting[row] = nil
		lay(v, heads[row], v.geo, ctx)
	end
end

-- Draws the > of the quoted lines on rows [first, last) again on their continuation rows, where a
-- > falls in the blank indent: nvim draws a repeated overlay at the column it has on the first row
-- (design.md 折り返した引用).
local function draw_quotes(buf, geo, first, last)
	local b = geo.breakindent
	if not (geo.wrap and b) then
		return
	end
	local found = quote.find(buf, first, last)
	if next(found) == nil then
		return
	end
	local lines = api.nvim_buf_get_lines(buf, first, last, false)
	local blank = b.sbr and geo.showbreak or 0
	for row, cols in pairs(found) do
		local line = lines[row - first + 1]
		local stop = blank + indent_of(geo, line)
		for _, col in ipairs(cols) do
			local at = vim.fn.strdisplaywidth(line:sub(1, col)) + geo.number
			if at >= blank and at < stop then
				api.nvim_buf_set_extmark(buf, qns, row, col, {
					ephemeral = true,
					virt_text = { { ">", { "@markup.quote.markdown", "@punctuation.special.markdown" } } },
					virt_text_pos = "overlay",
					virt_text_repeat_linebreak = true,
					hl_mode = "combine",
				})
			end
		end
	end
end

local function style_rows(buf, first, last, heads, tasks)
	api.nvim_buf_clear_namespace(buf, ns, first, last)
	for _, h in pairs(heads) do
		local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
		mark(buf, ns, h.row, h.start, { end_col = #line, hl_group = style.group(h.level), priority = STYLE_PRIORITY })
		mark(buf, ns, h.row, h.start, { end_col = h.content, conceal = "" })
	end
	-- nvim draws a conceal char in the mark's hl_group, not in Conceal (design.md リストの記号,
	-- チェックボックス).
	for _, b in ipairs(list.find(buf, first, last)) do
		mark(buf, ns, b.row, b.col, { end_col = b.col + 1, conceal = style.glyph(b.depth), hl_group = style.bullet })
	end
	for _, t in pairs(tasks) do
		local box = t.checked and style.checked or style.unchecked
		mark(buf, ns, t.row, t.start, {
			end_col = t.stop,
			conceal = box.icon,
			hl_group = box.group,
			priority = STYLE_PRIORITY,
		})
	end
end

-- The views that show buf. A shared view of a buffer that no window shows goes, as nothing keeps
-- it in step with the text.
---@return markdown_style.View[]
local function views_of(buf)
	local found = {}
	local wins = vim.fn.win_findbuf(buf)
	if scoped then
		for _, win in ipairs(wins) do
			found[#found + 1] = view_of(win)
		end
	elseif #wins > 0 then
		found[1] = view_of(wins[1])
	else
		forget_view(buf)
	end
	return found
end

-- Lays out rows [first, last) of buf, and the rows treesitter reported changed, in every window.
local function refresh_rows(buf, first, last)
	local heads, tasks = heading.find(buf, first, last)
	for _, r in ipairs(heading.take_changed(buf)) do
		local f, l = r[1], math.min(r[2], api.nvim_buf_line_count(buf))
		if f < first or l > last then
			local more_heads, more_tasks = heading.find(buf, f, l)
			heads = vim.tbl_extend("force", heads, more_heads)
			tasks = vim.tbl_extend("force", tasks, more_tasks)
			first, last = math.min(first, f), math.max(last, l)
		end
	end
	local tables = pipe_table.find(buf, first - 1, last + 1)
	style_rows(buf, first, last, heads, tasks)
	for _, v in ipairs(views_of(buf)) do
		lay_rows(v, first, last, heads, tables)
	end
end

-- Lays out every heading the window shows.
local function refresh_window(win)
	local buf = api.nvim_win_get_buf(win)
	local v = view_of(win)
	if not buffers[buf] then
		return
	end
	v.geo = nil
	lay_rows(v, 0, api.nvim_buf_line_count(buf), {}, {})
end

-- Whether the window's marks were laid out for another buffer or another geometry.
local function stale(win)
	local buf = api.nvim_win_get_buf(win)
	local v = views[scoped and win or buf]
	if not buffers[buf] then
		return v ~= nil and v.buf ~= buf
	end
	if not v or v.buf ~= buf then
		return true
	end
	local geo = view_geometry(v)
	return geo ~= nil and geo.key ~= (v.geo and v.geo.key)
end

-- Shows the reserved row of an enlarged heading on the window's topline: nvim 0.12.7 draws the
-- virt_lines above the topline only when 'topfill' is above 0. After the user scrolls just that
-- row away with a key of ROW_SCROLLS, keeps it so. Runs in on_start, as 'topfill' can change with
-- no WinScrolled.
---@param ctx markdown_style.Reveal
local function keep_topfill(win, ctx)
	local v = views[scoped and win or api.nvim_win_get_buf(win)]
	if not scale or not v or v.buf ~= api.nvim_win_get_buf(win) then
		return
	end
	api.nvim_win_call(win, function()
		local view = vim.fn.winsaveview()
		local last = tops[win]
		local sent_up = view.topfill == 0 and last ~= nil and last.topline == view.topline
			and (last.sent_up or row_scrolled and last.topfill > 0)
		lay_waiting(v, view.topline - 1, view.topline, ctx)
		local laid = v.laid[view.topline - 1]
		if laid and laid.plan and view.topfill == 0 and not sent_up then
			vim.fn.winrestview({ topfill = 1 })
			view.topfill = 1
		end
		tops[win] = { topline = view.topline, topfill = view.topfill, sent_up = sent_up }
	end)
end

local function sync_view(v, ctx)
	if not (v.buf and buffers[v.buf] and (not v.win or api.nvim_win_get_buf(v.win) == v.buf)) then
		return
	end
	local spans = {}
	for first, laid in pairs(v.tables) do
		if laid.revealed ~= table_revealed(v, first, laid.last, ctx) then
			spans[#spans + 1] = { first = first, last = laid.last }
		end
	end
	for _, t in ipairs(spans) do
		forget_table(v, t.first)
		lay_table(v, t, v.geo, ctx)
	end
	local rows = {}
	for row, laid in pairs(v.laid) do
		if laid.revealed ~= nil and laid.revealed ~= view_revealed(v, row, row, ctx) then
			rows[#rows + 1] = row
		end
	end
	for _, row in ipairs(rows) do
		lay_rows(v, row, row + 1, heading.find(v.buf, row, row + 1), nil, ctx)
	end
end

-- The > of a quote and the list markers after them, for 'formatlistpat' (design.md 折り返した引用).
local QUOTE = [[^\s*>\%([ \t>]\|[-*+]\s\|\d\+\.\s\)*]]

-- A wrapped quoted line continues under its text (design.md 折り返した引用). A pattern that already
-- matches a quoted line, or does not compile, stays.
local function add_quote(buf)
	local scope = { buf = buf }
	local flp = api.nvim_get_option_value("formatlistpat", scope)
	flp = flp ~= "" and flp or vim.go.formatlistpat
	-- After the ftplugin's pattern, so that gq formats its list items as before.
	local ok, quoted = pcall(vim.fn.matchend, "> x", flp)
	if ok and quoted <= 0 then
		api.nvim_set_option_value("formatlistpat", flp == "" and QUOTE or flp .. [[\|]] .. QUOTE, scope)
	end
end

-- A wrapped list item continues under its text (design.md 折り返したリスト). The user's own list
-- item stays.
local function setup_window(win)
	local scope = { scope = "local", win = win }
	api.nvim_set_option_value("conceallevel", 2, scope)
	api.nvim_set_option_value("breakindent", true, scope)
	local briopt = wopt(win, "breakindentopt")
	if not ("," .. briopt):find(",list:", 1, true) then
		api.nvim_set_option_value("breakindentopt", briopt == "" and "list:-1" or briopt .. ",list:-1", scope)
	end
	add_quote(api.nvim_win_get_buf(win))
end

---@generic T
---@param rows table<integer, T>
---@return table<integer, T>
local function shift(rows, first, last_old, delta)
	local moved = {}
	for row, x in pairs(rows) do
		if row < first then
			moved[row] = x
		elseif row >= last_old then
			moved[row + delta] = x
		end
	end
	return moved
end

local function shift_tables(v, first, last_old, delta)
	forget_tables(v, first, last_old)
	local tables, waiting = {}, {}
	for f, laid in pairs(v.tables) do
		if f >= last_old then
			f, laid.last = f + delta, laid.last + delta
		end
		tables[f] = laid
	end
	for f, l in pairs(v.waiting_tables) do
		if f >= last_old then
			f, l = f + delta, l + delta
		end
		waiting[f] = l
	end
	v.tables, v.waiting_tables = tables, waiting
end

-- Lays out nothing: nvim calls on_lines in the middle of some changes, and a parse of that text
-- leaves the tree out of step with the buffer (design.md D1). The rows wait for refresh_dirty.
local function on_lines(b, buf, first, last_old, last_new)
	-- The marks move with the text. The laid and waiting rows must too.
	local delta = last_new - last_old
	if delta ~= 0 then
		for _, v in pairs(views) do
			if v.buf == buf then
				v.laid = shift(v.laid, first, last_old, delta)
				v.waiting = shift(v.waiting, first, last_old, delta)
				shift_tables(v, first, last_old, delta)
			end
		end
	end
	-- The rows that wait already, as rows of the new text, with the new rows.
	local dirty = b.dirty or { first, last_old }
	b.dirty = { math.min(dirty[1], first), dirty[2] >= last_old and dirty[2] + delta or last_new }
end

-- Lays out the rows of buf that changed since the last call. The text is whole here, where it may
-- not be in on_lines.
local function refresh_dirty(buf)
	local b = buffers[buf]
	local dirty = b and b.dirty
	if not dirty then
		return
	end
	b.dirty = nil
	refresh_rows(buf, dirty[1], dirty[2])
	-- nvim scrolls by a count of the window's rows that it made before the marks changed their
	-- heights, and can draw the cursor's row below the window. getwininfo counts the rows again
	-- (design.md 配置し直す時機).
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		vim.fn.getwininfo(win)
	end
end

-- Removes the marks of the buffer, and the views that laid it out.
local function forget(buf)
	if api.nvim_buf_is_valid(buf) then
		api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	end
	for key, v in pairs(views) do
		if v.buf == buf then
			forget_view(key)
		end
	end
end

local function detach(buf)
	buffers[buf] = nil
	heading.forget(buf)
	api.nvim_clear_autocmds({ group = group, buffer = buf })
	forget(buf)
	if scale and api.nvim_buf_is_valid(buf) then
		require("markdown_style.motion").unmap(buf)
	end
end

local function attach(buf)
	if buffers[buf] or not heading.supports(buf) then
		return
	end
	local b = { dirty = { 0, api.nvim_buf_line_count(buf) } }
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
				-- nvim replaced every row, and left the marks of the old rows where they were.
				forget(buf)
				b.dirty = { 0, api.nvim_buf_line_count(buf) }
				refresh_dirty(buf)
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
		callback = function()
			refresh_dirty(buf)
		end,
	})
	if scale then
		require("markdown_style.motion").map(buf)
	end
	refresh_dirty(buf)
end

-- The options that change how a window wraps or hides a line (design.md 配置し直す時機).
local WRAP_OPTIONS = {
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
}

local function refresh_stale(wins)
	for _, win in ipairs(wins) do
		if api.nvim_win_is_valid(win) and stale(win) then
			refresh_window(win)
		end
	end
end

---@class markdown_style.Stop A drawn unit of a wrapped heading, where gj and gk can stop.
---@field byte integer
---@field col integer The screen column from the text area's left.

-- The segments of the wrapped, enlarged heading on the window's row, as nvim draws the row now,
-- or nil. Each segment lists its drawn units from left to right.
---@return markdown_style.Stop[][]?
function M.segments(win, row)
	local buf = api.nvim_win_get_buf(win)
	refresh_dirty(buf)
	local v = views[scoped and win or buf]
	if not v or v.buf ~= buf then
		return nil
	end
	-- The cursor may have just moved onto the row, which nvim now reveals.
	local ctx = reveal_context()
	sync_view(v, ctx)
	lay_waiting(v, row, row + 1, ctx)
	local laid = v.laid[row]
	local p = laid and laid.plan
	if not p or #p.segments < 2 then
		return nil
	end
	local by_row = {}
	for i, u in ipairs(laid.units) do
		local at = p.cols[i]
		if at then
			by_row[at[1]] = by_row[at[1]] or {}
			table.insert(by_row[at[1]], { byte = u.start, col = laid.columns[at[1] == 0 and 1 or 2] + at[2] })
		end
	end
	local found = {}
	for r = 0, p.rows - 1 do
		found[#found + 1] = by_row[r]
	end
	return #found > 1 and found or nil
end

---@param opts { scale: boolean }
function M.start(opts)
	scale = opts.scale
	scoped = pcall(api.nvim__ns_set, api.nvim_create_namespace("markdown_style.probe"), { wins = {} })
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
				add_quote(args.buf)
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
			refresh_stale({ win })
		end,
	})
	if scale then
		vim.on_key(function(key)
			if ROW_SCROLLS[key] then
				row_scrolled = true
			end
		end, api.nvim_create_namespace("markdown_style.keys"))
	end
	api.nvim_create_autocmd("WinResized", {
		group = group,
		callback = function()
			refresh_stale(vim.v.event.windows)
		end,
	})
	-- nvim draws and flushes the resized screen right after VimResized, before WinResized.
	api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			refresh_stale(api.nvim_list_wins())
		end,
	})
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = WRAP_OPTIONS,
		callback = function()
			refresh_stale(vim.v.option_type == "local" and { api.nvim_get_current_win() } or api.nvim_list_wins())
		end,
	})
	-- In insert mode, a table also takes the row below it (design.md 表), but nvim redraws nothing
	-- when only the mode changes.
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		callback = function()
			local win = api.nvim_get_current_win()
			local buf = api.nvim_win_get_buf(win)
			refresh_dirty(buf)
			local v = views[scoped and win or buf]
			if v then
				sync_view(v, reveal_context())
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			local win = tonumber(args.match)
			tops[win] = nil
			if scale then
				require("markdown_style.motion").forget(win)
			end
			if scoped then
				forget_view(win)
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
			-- nvim draws before it sends the event.
			for buf in pairs(buffers) do
				refresh_dirty(buf)
			end
			if scale then
				local ctx = reveal_context()
				for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
					keep_topfill(win, ctx)
				end
				row_scrolled = false
			end
		end,
		-- nvim draws the window's lines after on_win, with the cursor where it draws it. While
		-- 'incsearch' shows a match, the cursor is on the match only while nvim draws, and no event
		-- comes before the drawing.
		on_win = function(_, win, buf, toprow, botrow)
			local v = views[scoped and win or buf]
			if not v or v.buf ~= buf then
				return
			end
			local ctx = reveal_context()
			sync_view(v, ctx)
			-- After sync_view, as it reads the geometry: nvim must find after drawing that these
			-- rows grew, to keep the cursor in the window (design.md 配置し直す時機).
			local height = api.nvim_win_get_height(win)
			lay_waiting(v, toprow - height, botrow + height + 1, ctx)
			lay_waiting_tables(v, toprow - height, botrow + height + 1, ctx)
			-- The geometry laid out with: reading the window's here can move its view (design.md
			-- 配置し直す時機).
			if v.geo then
				draw_quotes(buf, v.geo, toprow, botrow + 1)
			end
		end,
		on_end = function()
			refresh_stale(api.nvim_tabpage_list_wins(0))
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
