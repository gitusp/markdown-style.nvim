-- Lays out the headings and the drawn blocks of markdown buffers, per window, and keeps the layout
-- in step with the text, the windows, and the options (design.md 配置し直す時機).
local api = vim.api
local block = require("markdown_style.block")
local float = require("markdown_style.float")
local geometry = require("markdown_style.geometry")
local heading = require("markdown_style.heading")
local image = require("markdown_style.image")
local link = require("markdown_style.link")
local plan = require("markdown_style.plan")
local quote = require("markdown_style.quote")
local reveal = require("markdown_style.reveal")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false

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
	api.nvim_buf_set_extmark(buf, namespace, row, col, opts)
end

---@class markdown_style.Buffer
---@field dirty integer[]? The rows [first, last) of the text as it is now that changed and are not
---laid out yet.
---@field saved table<string, any[]> By name, each buffer option that the plugin changed: the value
---before its first change, and the value the plugin set (design.md conceal と見せる行).
---@field wins table<integer, table<string, any[]>> The same for the window options, by window: the
---local values of the windows that show the buffer.
---@field first integer? The first window whose options the plugin set up.
---@field images markdown_style.Images? Nil until the buffer may hold images (design.md 画像).
---@field found markdown_style.Found? What tree.scan found in all the rows, for the views that lay
---out every row, until the text changes: a split lays out two windows of the same text.
---@field links table<integer, markdown_style.Link[]> By the row where each starts (design.md リンク).

---@type table<integer, markdown_style.Buffer>
local buffers = {}

---@class markdown_style.Laid What a window shows for one heading row.
---@field percent integer? The scale marker on the heading, if any.
---@field plan markdown_style.Plan? The pads, for an enlarged heading.
---@field units markdown_style.Unit[]? The units the plan places, the chars of its links' icons too.
---@field links markdown_style.Link[]? The links whose icons it draws: none on a revealed row
---(design.md リンク).
---@field conceal markdown_style.Hidden[]? What nvim hides of the heading when it conceals the row.
---@field kept integer? For an enlarged heading at 1x: the plan's rows less the rows of its 1x text,
---the blank rows below that text. When it is 0 or more, one more is above the text, where the
---reserved row was. Below 0, the text starts where the reserved row was (design.md conceal と見せる行).
---@field revealed boolean? Whether it was laid out for a row that nvim reveals, for a heading with
---links, a plan or kept rows. Nil for the rest, whose layout does not depend on it.

---@class markdown_style.LaidBlock What a window shows for one drawn block (design.md 描くブロック).
---@field span markdown_style.BlockSpan
---@field revealed boolean? Whether it was laid out with a row the cursor reveals, as source.
---@field folds integer[][]? The closed folds of the window it was laid out with (closed_folds).
---@field marks integer[]? Its extmarks in the view's bns, none when it shows as source. Nil while
---the block waits: it is far from the cursor, and not laid out yet.

---@class markdown_style.View The marks that depend on the window, in namespaces scoped to the
---window (design.md 折り返し).
---@field ns integer The headings' marks, cleared by row.
---@field bns integer The blocks' marks, deleted by id. A block's virt_lines can sit on the row
---below or above it, one that heading marks are cleared from. The row between two blocks can carry
---both.
---@field ins integer The images' marks, cleared by row. A heading clears its row of its own marks.
---@field lns integer The link icons' marks, cleared by row.
---@field revealed integer[] The rows [first, last) that the view laid out as revealed, as
---reveal.span gives them: those rows have no link icons (design.md リンク).
---@field undrawn integer[][] The rows [first, last) of each block that the view drew and forgot, as
---rows of the text as it is now. Their images wait for lay_rows (design.md 画像).
---@field win integer
---@field buf integer
---@field geo markdown_style.Geometry
---@field laid table<integer, markdown_style.Laid> By heading row. A heading that waits is WAITING.
---@field blocks table<integer, markdown_style.LaidBlock> By first row.
---@field top markdown_style.Top? What the window showed above its topline, for keep_topfill.
---@field drawn {topline: integer, topfill: integer, miscounted: boolean}? The view nvim last drew
---the window with, and whether its topline was a hidden row or its 'topfill' above the topline's
---filler, for redraw_miscounted_top.
---@field shifted {topline: integer, topfill: integer}?

-- By window.
---@type table<integer, markdown_style.View>
local views = {}

-- What v.laid holds for a heading that waits: it is far from the cursor, and not laid out yet
-- (design.md 配置し直す時機). Like a laid out heading that needs neither, it has no plan and is
-- not kept.
---@type markdown_style.Laid
local WAITING = {}

---@param laid markdown_style.Laid
local function row_above(laid)
	return laid.plan ~= nil or laid.kept ~= nil and laid.kept >= 0
end

---@class markdown_style.Top
---@field topline integer
---@field topfill integer
---@field sent_up boolean Whether the user scrolled the reserved row above the topline away.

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

-- The namespaces of forgotten views, 4 to a view, and the count of views that made theirs: nvim
-- keeps a namespace for the session.
---@type integer[][]
local spare, made = {}, 0

---@return markdown_style.View
local function new_view(win)
	local ids = table.remove(spare)
	if not ids then
		made = made + 1
		ids = {}
		for i, kind in ipairs({ "win", "blocks", "images", "links" }) do
			ids[i] = api.nvim_create_namespace("markdown_style." .. kind .. made)
		end
	end
	for _, namespace in ipairs(ids) do
		api.nvim__ns_set(namespace, { wins = { win } })
	end
	return {
		ns = ids[1],
		bns = ids[2],
		ins = ids[3],
		lns = ids[4],
		win = win,
		buf = api.nvim_win_get_buf(win),
		laid = {},
		blocks = {},
		revealed = { reveal.span(win, reveal.context()) },
		undrawn = {},
	}
end

local function forget_view(win)
	local v = views[win]
	if v then
		local ids = { v.ns, v.bns, v.ins, v.lns }
		for _, namespace in ipairs(ids) do
			api.nvim_buf_clear_namespace(v.buf, namespace, 0, -1)
		end
		spare[#spare + 1] = ids
	end
	views[win] = nil
end

-- The room the geometry gives the heading on `line`.
---@return markdown_style.Rows
local function rows_of(geo, line, h)
	-- The chars before the heading take the cells nvim draws them in. A bullet takes its glyph's at
	-- 'conceallevel' 1 and 2, and none at 3.
	local before = vim.fn.strdisplaywidth(line:sub(1, h.start))
	if geo.conceallevel > 0 then
		for _, depth in ipairs(h.bullets) do
			before = before - 1 + (geo.conceallevel < 3 and api.nvim_strwidth(style.glyph(depth)) or 0)
		end
	end
	return {
		first = (geo.wrap and geo.text or math.huge) - before,
		next = geo.span - geo.showbreak - geometry.indent(geo, line),
		breaks = geo.wrap,
	}
end

-- The screen rows of the row's text. With start_vcol, nvim leaves out the virt_lines above the row.
-- It never counts those below it.
local function text_rows(win, row)
	return api.nvim_win_text_height(win, { start_row = row, end_row = row, start_vcol = 0 }).all
end

local function blank(n)
	local lines = {}
	for i = 1, n do
		lines[i] = { { " " } }
	end
	return lines
end

-- Puts the window marks of one heading, after clearing what its row had.
local function place(v, h, line, laid)
	local buf, geo = v.buf, v.geo
	api.nvim_buf_clear_namespace(buf, v.ns, h.row, h.row + 1)
	local marker = laid.percent and style.marker(laid.percent)
	if marker then
		local from = h.start
		for _, u in ipairs(laid.units or {}) do
			if u.unprintable then
				if u.start > from then
					mark(buf, v.ns, h.row, from, { end_col = u.start, hl_group = marker })
				end
				from = u.stop
			end
		end
		if #line > from then
			mark(buf, v.ns, h.row, from, { end_col = #line, hl_group = marker })
		end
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
	-- The inline virt_text by byte, in the order of the units: the pad of the unit before a link,
	-- then its icon, the icon's pad, its space and the space's pad. One mark holds the chunks of a
	-- byte: nvim draws two marks of a byte by their gravity first. The icon carries the heading's
	-- marker, so that the GUI draws it in the run (design.md 空きセルと予約行, リンク).
	local chunks = {}
	local function put(byte, text, hl)
		chunks[byte] = chunks[byte] or {}
		table.insert(chunks[byte], { text, hl })
	end
	local icon = marker and { marker, style.link } or style.link
	if laid.plan then
		for i, u in ipairs(laid.units) do
			if u.text then
				put(u.start, u.text, icon)
			end
			if laid.plan.pads[i] > 0 then
				put(u.stop, string.rep(" ", laid.plan.pads[i]), style.pad)
			end
		end
	else
		for _, l in ipairs(laid.links or {}) do
			put(l.col, l.icon, icon)
		end
	end
	for byte, c in pairs(chunks) do
		mark(buf, v.ns, h.row, byte, { virt_text = c, virt_text_pos = "inline", right_gravity = false })
	end
	if laid.plan then
		-- At the line's end: nvim 0.12.7 draws the virt_lines of a row in the order of their marks'
		-- columns, so a block drawn above the row from column 0 stays above the reserved row.
		mark(buf, v.ns, h.row, #line, {
			virt_lines = { { { string.rep(" ", geo.width), style.pad } } },
			virt_lines_above = true,
		})
	end
	if laid.kept and laid.kept >= 0 then
		mark(buf, v.ns, h.row, #line, { virt_lines = blank(1), virt_lines_above = true })
	end
	if laid.kept and laid.kept > 0 then
		-- nvim draws a row's virt_lines in the order of their marks' columns: these come above the
		-- rule line at column 1.
		mark(buf, v.ns, h.row, 0, { virt_lines = blank(laid.kept) })
	end
	if style.levels[h.level].rule then
		-- At column 1: an image of the row, at column 0, comes above the rule, and a block that the
		-- row carries below it, at the line's end, comes below.
		mark(buf, v.ns, h.row, 1, { virt_lines = { { { string.rep("─", geo.span), style.rule } } } })
	end
end

---@param ctx markdown_style.Reveal
local function lay(v, h, ctx)
	local geo = v.geo
	local percent = scale and style.levels[h.level].percent or 100
	local line = api.nvim_buf_get_lines(v.buf, h.row, h.row + 1, false)[1]
	local links = heading.links(line, h)
	local revealed = reveal.rows(v.win, h.row, h.row, ctx)
	-- The heading draws its links' icons itself. Those that lay_links gave the row before it became
	-- a heading would widen it while nvim measures it below.
	api.nvim_buf_clear_namespace(v.buf, v.lns, h.row, h.row + 1)
	local laid = {} ---@type markdown_style.Laid
	v.laid[h.row] = laid
	-- A revealed row shows its source, where an icon would push the text that the user edits
	-- (design.md リンク).
	if #links > 0 then
		laid.revealed = revealed
		laid.links = not revealed and links or nil
	end
	if percent ~= 100 then
		laid.conceal = geo.conceallevel > 0 and heading.hidden(v.buf, h, links) or {}
	end
	if percent < 100 then
		laid.percent = percent
	elseif percent > 100 then
		local rows_at_1x = revealed and text_rows(v.win, h.row)
		laid.units = heading.units(line, h.start, laid.conceal, geo.conceallevel, geo.concealchar, geo.breakat, links)
		local rows = rows_of(geo, line, h)
		-- At the level's size, wrapped if it must; else on one row, as large as fits.
		for _, try in ipairs({ plan.plan, plan.shrink }) do
			laid.plan = try(laid.units, percent, rows)
			if laid.plan then
				-- nvim measures a revealed row as it draws it, unconcealed, so the plan stays unchecked.
				if rows_at_1x then
					laid = { kept = laid.plan.rows - rows_at_1x, revealed = true }
					v.laid[h.row] = laid
					place(v, h, line, laid)
					return
				end
				laid.percent = laid.plan.percent
				place(v, h, line, laid)
				-- nvim must wrap the laid out heading into the screen rows that the plan takes. It reports
				-- where it draws a char only on the screen, so the segments' columns go unchecked
				-- (design.md 折り返し).
				if text_rows(v.win, h.row) == laid.plan.rows then
					laid.revealed = false
					return
				end
			end
		end
		laid.plan, laid.percent = nil, nil
	end
	place(v, h, line, laid)
end

---@param b markdown_style.LaidBlock
local function drawn(b)
	return b.marks ~= nil and #b.marks > 0
end

-- Takes the block's marks away. It waits to be laid out again.
---@param b markdown_style.LaidBlock
local function unlay_block(v, b)
	for _, id in ipairs(b.marks or {}) do
		api.nvim_buf_del_extmark(v.buf, v.bns, id)
	end
	b.marks, b.revealed, b.folds = nil, nil, nil
end

-- Forgets the blocks that reach into rows [first, last). The rows of those that the view drew go
-- to v.undrawn: on_lines forgets blocks too, and lays no image (design.md 画像).
local function forget_blocks(v, first, last)
	for f, b in pairs(v.blocks) do
		if f < last and b.span.last >= first then
			if drawn(b) then
				v.undrawn[#v.undrawn + 1] = { b.span.first, b.span.last + 1 }
			end
			unlay_block(v, b)
			v.blocks[f] = nil
		end
	end
end

local function in_drawn_block(v, row)
	for _, b in pairs(v.blocks) do
		if drawn(b) and b.span.first <= row and row <= b.span.last then
			return true
		end
	end
	return false
end

-- The rows that an image on `row` may take: the window's text rows, less the one text row that
-- nvim keeps, less the reserved row of an enlarged heading right below. With the next row as the
-- topline, nvim draws the image above that reserved row (design.md 画像).
local function room(v, row)
	local height = v.geo.height - 1
	local level = scale and tree.level(v.buf, row + 1)
	if level and style.levels[level].percent > 100 then
		height = height - 1
	end
	return height
end

local QUOTE_MARK = { ">", style.quote_mark }

-- Where the continuation rows of `line` start, and the quote > at the bytes `quoted` that fall in
-- their blank indent. A continuation row starts in the number column with 'cpoptions' n, and its
-- blank comes after 'showbreak' with sbr (design.md 折り返した引用).
---@param geo markdown_style.Geometry
---@param quoted integer[]?
---@return integer indent, { byte: integer, col: integer }[] marks
local function continuation(geo, line, quoted)
	local blank = geo.breakindent and geo.breakindent.sbr and geo.showbreak or 0
	local indent = blank + geometry.indent(geo, line)
	local marks = {}
	for _, byte in ipairs(quoted or {}) do
		local col = vim.fn.strdisplaywidth(line:sub(1, byte)) + geo.number
		if col >= blank and col < indent then
			marks[#marks + 1] = { byte = byte, col = col }
		end
	end
	return indent, marks
end

-- Puts the images of rows [first, last) in the view, after clearing what those rows had. The
-- images of a row hang below it, one under another. nvim starts a virt_line where it starts a
-- continuation row, in the number column with 'cpoptions' n (design.md 画像).
local function lay_images(v, first, last)
	api.nvim_buf_clear_namespace(v.buf, v.ins, first, last)
	local imgs = buffers[v.buf].images
	if not imgs then
		return
	end
	for row, refs in pairs(imgs.rows) do
		if row >= first and row < last and not in_drawn_block(v, row) then
			local line = api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1]
			local indent, marks = continuation(v.geo, line, quote.find(v.buf, row, row + 1)[row])
			local in_text = math.max(0, indent - v.geo.number)
			local lines = image.lines(refs, v.geo.text - in_text, room(v, row))
			if lines then
				local prefix = {}
				for cell = 1, indent do
					prefix[cell] = { " " }
				end
				for _, m in ipairs(marks) do
					prefix[m.col + 1] = QUOTE_MARK
				end
				for i, l in ipairs(lines) do
					lines[i] = vim.list_extend(vim.list_slice(prefix), l)
				end
				mark(v.buf, v.ins, row, 0, { virt_lines = lines })
			end
		end
	end
end

-- Puts the link icons of rows [first, last) in the view, after clearing what those rows had, but
-- not on the rows it laid out as revealed: there nvim shows the source, and an icon would push the
-- text that the user edits (design.md リンク).
local function lay_links(v, first, last)
	last = math.min(last, api.nvim_buf_line_count(v.buf))
	if first >= last then
		return
	end
	api.nvim_buf_clear_namespace(v.buf, v.lns, first, last)
	local links = buffers[v.buf].links
	for row = first, last - 1 do
		if links[row] and (row < v.revealed[1] or row >= v.revealed[2]) then
			for _, l in ipairs(links[row]) do
				mark(v.buf, v.lns, row, l.col, { virt_text = { { l.icon, style.link } }, virt_text_pos = "inline" })
			end
		end
	end
end

-- The closed folds of the window that meet the block's rows, the row above it, or the row below
-- it, as [first, last] row ranges: those that the block's layout depends on.
---@param span markdown_style.BlockSpan
---@return integer[][]
local function closed_folds(win, span)
	return api.nvim_win_call(win, function()
		local folds = {}
		local row = span.first - 1
		while row <= span.last + 1 do
			local top = vim.fn.foldclosed(row + 1)
			if top == -1 then
				row = row + 1
			else
				local last = vim.fn.foldclosedend(row + 1) - 1
				folds[#folds + 1] = { top - 1, last }
				row = last + 1
			end
		end
		return folds
	end)
end

---@param folds integer[][]
local function folded(folds, first, last)
	for _, f in ipairs(folds) do
		if f[1] <= last and f[2] >= first then
			return true
		end
	end
	return false
end

-- A block with a row in a closed fold of the window shows as source there, as a revealed one
-- does. nvim draws nothing of a closed fold whose first row is hidden (design.md 描くブロック).
---@param b markdown_style.LaidBlock
---@param ctx markdown_style.Reveal
local function draw_block(v, b, ctx)
	local span, geo = b.span, v.geo
	local kind = block.kinds[span.kind]
	b.revealed, b.folds, b.marks = kind.reveal(v.win, span, ctx), closed_folds(v.win, span), {}
	if b.revealed or folded(b.folds, span.first, span.last) then
		return
	end
	-- nvim draws no virt_lines of a row in a closed fold. Another block's row can be hidden,
	-- whether that block is drawn now or not.
	local row = block.carrier(v.buf, span, function(r)
		if folded(b.folds, r, r) then
			return true
		end
		for _, other in pairs(v.blocks) do
			if other ~= b and other.span.first <= r and r <= other.span.last then
				return true
			end
		end
		return false
	end, v.win)
	-- An image in the table's last row, with the line under the table, fits the filler that <C-y>
	-- shows above the carrier. While the table's rows above the carrier hide, nvim 0.12.7 shows at
	-- most the window's text rows − 2 of it (design.md D15).
	local imgs = buffers[v.buf].images
	local lines = row
		and kind.draw(v.buf, span, { width = geo.text, height = room(v, span.last) - 2, refs = imgs and imgs.rows })
	if not lines then
		return
	end
	-- A row of the block shows the drawing's last line over its text, padded to cover all of it.
	local over
	if span.first <= row and row <= span.last then
		over = { unpack(lines[#lines]) }
		lines = vim.list_slice(lines, 1, #lines - 1)
		local cells = vim.fn.strdisplaywidth(api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1])
		for _, chunk in ipairs(over) do
			cells = cells - api.nvim_strwidth(chunk[1])
		end
		over[#over + 1] = { string.rep(" ", cells) }
	end
	-- With 'cpoptions' n, nvim draws virt_lines from the number column. New lines: a kind may keep
	-- what it drew for the next draw.
	if geo.number > 0 then
		local pad = { string.rep(" ", geo.number) }
		lines = vim.tbl_map(function(line)
			return { pad, unpack(line) }
		end, lines)
	end
	-- Undo moves a deleted row's mark back by id, and after forget_view, another block's mark can
	-- have that id (design.md 配置し直す時機).
	local function put(r, col, opts)
		opts.undo_restore = false
		b.marks[#b.marks + 1] = api.nvim_buf_set_extmark(v.buf, v.bns, r, col, opts)
	end
	-- The block's rows above the carrier and below it hide.
	if row > span.first then
		put(span.first, 0, { end_row = row - 1, conceal_lines = "" })
	end
	if row < span.last then
		put(row + 1, 0, { end_row = span.last, conceal_lines = "" })
	end
	-- nvim 0.12.7 draws the virt_lines of a row in the order of their marks' columns. At column 0,
	-- the block comes above a heading's reserved row, which sits at the line's end. At the line's
	-- end, the block comes below an H1 or H2 rule line at column 1, and below the row's images.
	if row < span.first then
		put(row, #api.nvim_buf_get_lines(v.buf, row, row + 1, false)[1], { virt_lines = lines })
	elseif #lines > 0 then
		put(row, 0, { virt_lines = lines, virt_lines_above = true })
	end
	if over then
		put(row, 0, { virt_text = over, virt_text_pos = "overlay" })
	end
end

-- In every view, a row's images hang under the row unless the row belongs to a block that the view
-- draws. So whenever the view starts or stops drawing a block, the images of its rows are laid
-- again, and never in on_lines (design.md 画像).
---@param b markdown_style.LaidBlock
---@param ctx markdown_style.Reveal
local function lay_block(v, b, ctx)
	local drew = drawn(b)
	unlay_block(v, b)
	draw_block(v, b, ctx)
	if drew or drawn(b) then
		lay_images(v, b.span.first, b.span.last + 1)
	end
end

-- A function that tells whether rows [top, bottom] are far from the cursor of the view's window:
-- more than the window's height away. Around the cursor, not the topline: reading the topline can
-- move the view.
---@return fun(top: integer, bottom: integer): boolean
local function far_from_cursor(v)
	local row, height = api.nvim_win_get_cursor(v.win)[1] - 1, api.nvim_win_get_height(v.win)
	return function(top, bottom)
		return bottom < row - height or top > row + height
	end
end

-- Lays out the headings on rows [first, last) of the view's buffer, and the blocks that reach into
-- rows [first - 1, last + 1), where they are near the window's cursor. The rest wait.
---@param found markdown_style.Found What tree.scan found on rows [first, last).
local function lay_rows(v, first, last, found)
	api.nvim_buf_clear_namespace(v.buf, v.ns, first, last)
	for row in pairs(v.laid) do
		if row >= first and row < last then
			v.laid[row] = nil
		end
	end
	forget_blocks(v, first - 1, last + 1)
	local far = far_from_cursor(v)
	local ctx = reveal.context()
	for _, h in pairs(found.heads) do
		if far(h.row, h.row) then
			v.laid[h.row] = WAITING
		else
			lay(v, h, ctx)
		end
	end
	-- All of them first: where a block is drawn depends on the rows of the blocks next to it.
	for f, span in pairs(found.blocks) do
		v.blocks[f] = { span = span }
	end
	for f, span in pairs(found.blocks) do
		if not far(span.first, span.last) then
			lay_block(v, v.blocks[f], ctx)
		end
	end
	for _, rows in ipairs(v.undrawn) do
		lay_images(v, rows[1], rows[2])
	end
	v.undrawn = {}
end

local function names_image(v, span, first, last)
	local imgs = buffers[v.buf].images
	for row = math.max(first, span.first), math.min(last - 1, span.last) do
		if imgs and imgs.rows[row] then
			return true
		end
	end
	return false
end

-- A drawn table shows the images of its cells, so it is drawn again with them (design.md 表).
local function relay_view(v, first, last)
	lay_images(v, first, last)
	local ctx
	for _, b in pairs(v.blocks) do
		if drawn(b) and names_image(v, b.span, first, last) then
			ctx = ctx or reveal.context()
			lay_block(v, b, ctx)
		end
	end
end

local function relay(buf, first, last)
	for _, v in pairs(views) do
		if v.buf == buf then
			relay_view(v, first, last)
		end
	end
end

-- Lays out the blocks that wait and reach into rows [first, last). Only on_win does: laid out in
-- on_start, a tall table pushed the cursor's row out of the window (design.md 描くブロック).
---@param ctx markdown_style.Reveal
local function lay_waiting_blocks(v, first, last, ctx)
	for f, b in pairs(v.blocks) do
		if not b.marks and f < last and b.span.last >= first then
			lay_block(v, b, ctx)
		end
	end
end

---@param ctx markdown_style.Reveal
local function lay_waiting(v, first, last, ctx)
	local rows = {}
	for row = first, last - 1 do
		if v.laid[row] == WAITING then
			rows[#rows + 1] = row
		end
	end
	if #rows == 0 then
		return
	end
	local heads = tree.scan(v.buf, rows[1], rows[#rows] + 1).heads
	for _, row in ipairs(rows) do
		lay(v, heads[row], ctx)
	end
end

-- Draws the > of the quoted lines on rows [first, last) again on their continuation rows, where a
-- > falls in the blank indent: nvim draws a repeated overlay at the column it has on the first row
-- (design.md 折り返した引用).
local function draw_quotes(buf, geo, first, last)
	if not (geo.wrap and geo.breakindent) then
		return
	end
	local found = quote.find(buf, first, last)
	if next(found) == nil then
		return
	end
	local lines = api.nvim_buf_get_lines(buf, first, last, false)
	for row, cols in pairs(found) do
		local _, marks = continuation(geo, lines[row - first + 1], cols)
		for _, m in ipairs(marks) do
			api.nvim_buf_set_extmark(buf, qns, row, m.byte, {
				ephemeral = true,
				virt_text = { QUOTE_MARK },
				virt_text_pos = "overlay",
				virt_text_repeat_linebreak = true,
				hl_mode = "combine",
			})
		end
	end
end

-- Hides the < and > of the autolinks of a row (design.md リンク).
---@param links markdown_style.Link[]
local function hide_brackets(buf, row, links)
	for _, l in ipairs(links) do
		for _, col in ipairs(l.brackets or {}) do
			mark(buf, ns, row, col, { end_col = col + 1, conceal = "" })
		end
	end
end

---@param found markdown_style.Found
local function style_rows(buf, first, last, found)
	api.nvim_buf_clear_namespace(buf, ns, first, last)
	for _, h in pairs(found.heads) do
		local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
		mark(buf, ns, h.row, h.start, { end_col = #line, hl_group = style.group(h.level), priority = STYLE_PRIORITY })
		mark(buf, ns, h.row, h.start, { end_col = h.content, conceal = "" })
		-- Only an autolink has brackets, and only a `<` starts one. A heading with none is not
		-- parsed: its other links draw only in the views that lay it out (design.md リンク).
		if line:find("<", h.content + 1, true) then
			hide_brackets(buf, h.row, heading.links(line, h))
		end
	end
	-- nvim draws a conceal char in the mark's hl_group, not in Conceal (design.md リストの記号,
	-- チェックボックス).
	for _, b in ipairs(found.bullets) do
		mark(buf, ns, b.row, b.col, { end_col = b.col + 1, conceal = style.glyph(b.depth), hl_group = style.bullet })
	end
	for _, t in pairs(found.tasks) do
		local box = t.checked and style.checked or style.unchecked
		mark(buf, ns, t.row, t.start, {
			end_col = t.stop,
			conceal = box.icon,
			hl_group = box.group,
			priority = STYLE_PRIORITY,
		})
	end
	local links = buffers[buf].links
	for row = first, last - 1 do
		hide_brackets(buf, row, links[row] or {})
	end
end

-- Gives a window that shows an attached buffer a view that is laid out for the window's geometry
-- as it is now, and takes away a view that the window has of another buffer. Nothing else decides
-- that a view is stale (design.md 配置し直す時機).
---@return markdown_style.View? The view, when it was laid out for this geometry already.
local function sync_window(win)
	local buf = api.nvim_win_get_buf(win)
	local v = views[win]
	if v and v.buf ~= buf then
		forget_view(win)
		v = nil
	end
	if not buffers[buf] then
		return nil
	end
	if not v then
		v = new_view(win)
		views[win] = v
		lay_links(v, 0, api.nvim_buf_line_count(buf))
	end
	local geo = geometry.of(win)
	if v.geo and v.geo.key == geo.key then
		-- Only the images depend on the height, those in a drawn table's cells too.
		if v.geo.height ~= geo.height then
			v.geo.height = geo.height
			relay_view(v, 0, api.nvim_buf_line_count(v.buf))
		end
		return v
	end
	v.geo = geo
	local count = api.nvim_buf_line_count(v.buf)
	local b = buffers[v.buf]
	b.found = b.found or tree.scan(v.buf, 0, count)
	lay_rows(v, 0, count, b.found)
	lay_images(v, 0, count)
end

local function sync_windows(wins)
	for _, win in ipairs(wins) do
		if api.nvim_win_is_valid(win) then
			sync_window(win)
		end
	end
end

-- The rows [first, last) that nvim counts down from the window's topline to fill the window, when
-- drawn blocks of the view hide some of them. The topline is the one nvim drew the window with,
-- moved with the text since: reading the window's own changes its view or its curswant (design.md
-- 配置し直す時機).
---@return integer[]?
local function rows_to_count(v)
	local top = v.shifted or v.drawn
	if not top then
		return nil
	end
	local first = top.topline - 1
	local last = first + v.geo.height
	local spans = {}
	for _, b in pairs(v.blocks) do
		if drawn(b) and b.span.last >= first then
			spans[#spans + 1] = b.span
		end
	end
	table.sort(spans, function(a, b)
		return a.first < b.first
	end)
	for _, span in ipairs(spans) do
		if span.first >= last then
			break
		end
		last = last + span.last + 1 - math.max(span.first, first)
	end
	return last > first + v.geo.height and { first, last } or nil
end

-- Lays out the rows of buf that changed since the last call, and the rows that treesitter reports
-- changed, in every window. The text is whole here, where it may not be in on_lines.
local function refresh_dirty(buf)
	local b = buffers[buf]
	-- After :cd or a new name, relative paths start from another directory: every row reads again,
	-- so that the text and show_image name the same files (design.md 画像).
	if b and b.images and b.images.dir ~= image.dir_of(buf) then
		b.dirty = { 0, api.nvim_buf_line_count(buf) }
	end
	local dirty = b and b.dirty
	if not dirty then
		return
	end
	b.dirty = nil
	local first, last = dirty[1], dirty[2]
	local changed_first, changed_last = tree.take_changed(buf)
	if changed_first then
		first, last = math.min(first, changed_first), math.max(last, changed_last)
	end
	-- The links' rows reach to whole paragraphs. All the rows read go by their range, so that the
	-- shared marks of an autolink and what clears them meet the same rows.
	local lo, hi, links = link.find(buf, first, last)
	for row = lo, hi - 1 do
		b.links[row] = links[row]
	end
	first, last = math.min(first, lo), math.max(last, hi)
	local found = tree.scan(buf, first, last)
	style_rows(buf, first, last, found)
	if b.images then
		lo, hi = image.read(buf, b.images, first, last)
	end
	local wins = vim.fn.win_findbuf(buf)
	for _, win in ipairs(wins) do
		-- The change can bring a new geometry, which lays out every row: one more line can widen
		-- the number column. It lays out no link icon: those do not depend on it.
		local v = sync_window(win)
		if v then
			lay_rows(v, first, last, found)
			if b.images then
				lay_images(v, lo, hi)
			end
		end
		lay_links(views[win], first, last)
	end
	-- nvim scrolls by a count of the window's rows that it made before the marks changed their
	-- heights, and can draw the cursor's row below the window. getwininfo counts the rows again
	-- (design.md 配置し直す時機). nvim parses each row alone as it counts it, so the rows go to the
	-- parser first, together.
	local counted = {}
	for _, win in ipairs(wins) do
		counted[#counted + 1] = rows_to_count(views[win])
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

-- Has nvim draw the whole window when its view moves to or from a view that win_update miscounts:
-- one whose topline is a hidden row, or whose 'topfill' is above the topline's filler. From such a
-- view, nvim 0.13.0 scrolls the grid by filler that it drew already or does not draw, so rows of a
-- drawn block, or the - rows that nvim draws for 'topfill', stay where the rows below belong
-- (design.md 描くブロック, #60, #137). Runs in on_win, not on_start: nvim can draw the window twice
-- in one screen update, moving the topline when it finds the cursor below the window, and it reads
-- the redraw type after each on_win.
local function redraw_miscounted_top(v)
	local win = v.win
	local view = api.nvim_win_call(win, vim.fn.winsaveview)
	local top = view.topline - 1
	local h = api.nvim_win_text_height(win, { start_row = top, end_row = top })
	local now = { topline = view.topline, topfill = view.topfill, miscounted = h.all == h.fill or view.topfill > h.fill }
	local last = v.drawn
	v.drawn = now
	if last and (now.topline ~= last.topline or now.topfill ~= last.topfill) and (last.miscounted or now.miscounted) then
		api.nvim__redraw({ win = win, valid = false, flush = false })
	end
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

-- Shows the reserved row of an enlarged heading on the window's topline: nvim 0.12.7 draws the
-- virt_lines above the topline only when 'topfill' is above 0. While skipcol is above 0, the
-- heading's first row and its reserved row are above the window, so 'topfill' stays 0 (#88). After
-- the user scrolls just that row away with a key of ROW_SCROLLS, keeps it so. Runs in on_start, as
-- 'topfill' can change with no WinScrolled, and again in on_win for a topline it did not see:
-- another provider's later on_start can move the view (design.md 空きセルと予約行, #141).
---@param ctx markdown_style.Reveal
local function keep_topfill(v, ctx)
	api.nvim_win_call(v.win, function()
		local view = vim.fn.winsaveview()
		local last = v.top
		local sent_up = view.topfill == 0 and last ~= nil and last.topline == view.topline
			and (last.sent_up or row_scroll_pending and last.topfill > 0)
		lay_waiting(v, view.topline - 1, view.topline, ctx)
		local laid = v.laid[view.topline - 1]
		if laid and row_above(laid) and view.topfill == 0 and view.skipcol == 0 and not sent_up then
			vim.fn.winrestview({ topfill = 1 })
			view.topfill = 1
		end
		v.top = { topline = view.topline, topfill = view.topfill, sent_up = sent_up }
	end)
end

-- nvim 0.13.0 sets 'topfill' to 0 when another window adds or removes rows above the topline
-- (design.md 描くブロック, #134).
local function restore_topfill(v)
	local want = v.shifted
	if not want then
		return
	end
	v.shifted = nil
	if want.topfill > 0 then
		api.nvim_win_call(v.win, function()
			local view = vim.fn.winsaveview()
			if view.topline == want.topline and view.topfill == 0 then
				vim.fn.winrestview({ topfill = want.topfill })
			end
		end)
	end
end

-- Lays out again the headings and the blocks that were laid out with another reveal state than
-- they have now: the cursor came to them or left them. A block is laid out again too when a fold
-- over it or next to it opened or closed. A heading far from the cursor waits. So does a revealed
-- heading right above the topline while 'topfill' is above 0: its blank rows are the topline's
-- filler, and laid out again, it would move the rows below it (design.md conceal と見せる行).
---@param ctx markdown_style.Reveal
local function sync_reveal(v, ctx)
	-- The link icons of the rows that stopped being revealed, and of those that started.
	local s, e = reveal.span(v.win, ctx)
	local was = v.revealed
	if s ~= was[1] or e ~= was[2] then
		v.revealed = { s, e }
		if was[2] <= s or e <= was[1] then
			lay_links(v, was[1], was[2])
			lay_links(v, s, e)
		else
			lay_links(v, math.min(was[1], s), math.max(was[1], s))
			lay_links(v, math.min(was[2], e), math.max(was[2], e))
		end
	end
	for _, b in pairs(v.blocks) do
		if
			b.marks
			and (
				b.revealed ~= block.kinds[b.span.kind].reveal(v.win, b.span, ctx)
				or not vim.deep_equal(b.folds, closed_folds(v.win, b.span))
			)
		then
			lay_block(v, b, ctx)
		end
	end
	local far, view
	for row, laid in pairs(v.laid) do
		local was = laid.revealed
		if was ~= nil and was ~= reveal.rows(v.win, row, row, ctx) then
			view = view or api.nvim_win_call(v.win, vim.fn.winsaveview)
			if not (was and row == view.topline - 2 and view.topfill > 0) then
				api.nvim_buf_clear_namespace(v.buf, v.ns, row, row + 1)
				v.laid[row] = WAITING
				far = far or far_from_cursor(v)
				if not far(row, row) then
					lay_waiting(v, row, row + 1, ctx)
				end
			end
		end
	end
end

-- Sets the option to value where it holds another, and keeps in saved what detach puts back.
---@param opts vim.api.keyset.option The buffer, or a window's local value.
local function set_option(saved, name, value, opts)
	local now = api.nvim_get_option_value(name, opts)
	if now ~= value then
		saved[name] = saved[name] or { now, value }
		api.nvim_set_option_value(name, value, opts)
	end
end

-- The > of a quote and the list markers after them, for 'formatlistpat' (design.md 折り返した引用).
local QUOTE = [[^\s*>\%([ \t>]\|[-*+]\s\|\d\+\.\s\)*]]

-- A wrapped quoted line continues under its text (design.md 折り返した引用). A pattern that already
-- matches a quoted line, or does not compile, stays.
local function add_quote(buf)
	local flp = geometry.formatlistpat(buf)
	-- After the ftplugin's pattern, so that gq formats its list items as before.
	local ok, quoted = pcall(vim.fn.matchend, "> x", flp)
	if ok and quoted <= 0 then
		set_option(buffers[buf].saved, "formatlistpat", flp == "" and QUOTE or flp .. [[\|]] .. QUOTE, { buf = buf })
	end
end

-- A wrapped list item continues under its text (design.md 折り返したリスト). The user's own list
-- item stays.
local function setup_window(win, from)
	local buf = api.nvim_win_get_buf(win)
	local b, scope = buffers[buf], { scope = "local", win = win }
	-- nvim copies a window's options to its split, and can copy those of a window that showed the
	-- buffer to the next window that shows it, the plugin's values too. A new window that holds
	-- them puts back what the window it split from does, else what the first window does.
	if not b.wins[win] then
		b.wins[win] = {}
		for name, s in pairs(b.wins[from] or b.wins[b.first] or {}) do
			if api.nvim_get_option_value(name, scope) == s[2] then
				b.wins[win][name] = s
			end
		end
		b.first = b.first or win
	end
	local saved = b.wins[win]
	set_option(saved, "conceallevel", 2, scope)
	set_option(saved, "breakindent", true, scope)
	local briopt = api.nvim_get_option_value("breakindentopt", { win = win })
	if not ("," .. briopt):find(",list:", 1, true) then
		set_option(saved, "breakindentopt", briopt == "" and "list:-1" or briopt .. ",list:-1", scope)
	end
	add_quote(buf)
end

-- Puts back each option that still holds the value the plugin set: the buffer's 'formatlistpat',
-- and the window options of each window that shows the buffer. A value the user set stays.
---@param b markdown_style.Buffer
local function put_back(buf, b)
	local function restore(saved, opts)
		for name, s in pairs(saved) do
			if api.nvim_get_option_value(name, opts) == s[2] then
				api.nvim_set_option_value(name, s[1], opts)
			end
		end
	end
	restore(b.saved, { buf = buf })
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		restore(b.wins[win] or {}, { scope = "local", win = win })
	end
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

-- The rows [first, last) of span, after on_lines changed rows [first, last_old) of the text to rows
-- [first, last_new). An end in the changed rows moves out to theirs: those rows are laid out again.
---@param span integer[]
---@return integer[]
local function shift_span(span, first, last_old, last_new)
	local function at(row, inside)
		return row <= first and row or row >= last_old and row + last_new - last_old or inside
	end
	return { at(span[1], first), at(span[2], last_new) }
end

-- The views of a buffer share the spans that tree.scan found: a block that moves gets a new span.
local function shift_blocks(v, first, last_old, delta)
	forget_blocks(v, first, last_old)
	local blocks = {}
	for f, b in pairs(v.blocks) do
		if f >= last_old then
			f = f + delta
			b.span = vim.tbl_extend("force", b.span, { first = f, last = b.span.last + delta })
		end
		blocks[f] = b
	end
	v.blocks = blocks
end

-- Lays out nothing: nvim calls on_lines in the middle of some changes, and a parse of that text
-- leaves the tree out of step with the buffer (design.md D1). The rows wait for refresh_dirty.
local function on_lines(b, buf, first, last_old, last_new)
	b.found = nil
	-- The marks move with the text. The laid and waiting rows must too.
	local delta = last_new - last_old
	if delta ~= 0 then
		for _, v in pairs(views) do
			if v.buf == buf then
				v.laid = shift(v.laid, first, last_old, delta)
				shift_blocks(v, first, last_old, delta)
				v.undrawn = vim.tbl_map(function(rows)
					return shift_span(rows, first, last_old, last_new)
				end, v.undrawn)
				v.revealed = shift_span(v.revealed, first, last_old, last_new)
				local top = v.shifted or v.drawn
				if top and top.topline - 1 >= first then
					local kept = top.topline - 1 >= last_old and top.topfill or 0
					v.shifted = { topline = top.topline + delta, topfill = kept }
				end
			end
		end
		if b.images then
			b.images.rows = shift(b.images.rows, first, last_old, delta)
		end
		b.links = shift(b.links, first, last_old, delta)
	end
	-- The rows that wait already, as rows of the new text, with the new rows.
	local dirty = b.dirty or { first, last_old }
	b.dirty = { math.min(dirty[1], first), dirty[2] >= last_old and dirty[2] + delta or last_new }
end

local function forget(buf)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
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
	put_back(buf, b)
end

-- Lets a buffer that a window shows hold images, once image-preview.nvim's API is there. Not a
-- buffer with a 'buftype', as LSP hover and completion docs: they come up at each key, and the GUI
-- would load their images and fetch their URLs each time. Nor one that no window showed: bufload()
-- alone loads no image (design.md 画像). Every row waits to be read.
local function start_images(buf)
	local b = buffers[buf]
	if b.images or not image.api() or vim.bo[buf].buftype ~= "" or #vim.fn.win_findbuf(buf) == 0 then
		return
	end
	b.images = { rows = {}, held = {} }
	b.dirty = { 0, api.nvim_buf_line_count(buf) }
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
	local t, src, img = image.at(buf, b.images, cursor[1] - 1, cursor[2])
	if not t then
		return false
	end
	float.show(win, t.dest, src, img)
	return true
end

local function attach(buf)
	if buffers[buf] or not tree.supports(buf) then
		return
	end
	local b = { dirty = { 0, api.nvim_buf_line_count(buf) }, saved = {}, wins = {}, links = {} }
	buffers[buf] = b
	start_images(buf)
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
				-- nvim replaced every row, and left the marks of the old rows where they were. No on_lines
				-- moved the rows of the images either.
				forget(buf)
				b.found = nil
				if b.images then
					b.images.rows = {}
				end
				b.links = {}
				b.dirty = { 0, api.nvim_buf_line_count(buf) }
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
					add_quote(args.buf)
				end
			elseif buffers[args.buf] then
				detach(args.buf)
			end
		end,
	})
	api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
		group = group,
		callback = function(args)
			local win = api.nvim_get_current_win()
			local buf = api.nvim_win_get_buf(win)
			if buffers[buf] then
				-- In WinNew, the previous window is the one that the new window came from.
				setup_window(win, args.event == "WinNew" and vim.fn.win_getid(vim.fn.winnr("#")) or nil)
				start_images(buf)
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
	-- A buffer that gets a 'buftype' lets its images go and lays out every row without them, as one
	-- that has it from the start holds none. Back to none, it may hold them (design.md 画像).
	api.nvim_create_autocmd("OptionSet", {
		group = group,
		pattern = "buftype",
		callback = function()
			local buf = api.nvim_get_current_buf()
			local b = buffers[buf]
			if b and b.images and vim.bo[buf].buftype ~= "" then
				forget(buf)
				image.release_all(buf, b.images)
				b.images = nil
				b.dirty = { 0, api.nvim_buf_line_count(buf) }
			elseif b then
				start_images(buf)
			end
		end,
	})
	-- In insert mode, a table also takes the row below it (design.md 表), but nvim redraws nothing
	-- when only the mode changes.
	api.nvim_create_autocmd("ModeChanged", {
		group = group,
		callback = function()
			local v = current_view(api.nvim_get_current_win())
			if v then
				sync_reveal(v, reveal.context())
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
					if image.hold_waiting(buf, b.images) then
						relay(buf, 0, api.nvim_buf_line_count(buf))
					end
				end
			end
		end,
	})
	-- :cd draws nothing, and a buffer with no name reads its relative paths from the new directory.
	api.nvim_create_autocmd("DirChanged", {
		group = group,
		callback = function()
			for buf in pairs(buffers) do
				refresh_dirty(buf)
			end
		end,
	})
	-- image-preview.nvim tells that an image's cells changed: the GUI answered, the file changed, or
	-- the cell size did. The rows from the first that names it to the last, and the drawn tables that
	-- hold them, are placed again before the old id goes: once, as a table can name it on each row.
	api.nvim_create_autocmd("User", {
		group = group,
		pattern = "ImagePreviewChanged",
		callback = function(args)
			local src = type(args.data) == "table" and args.data.src
			for buf, b in pairs(buffers) do
				local first, last = math.huge, -1
				for row, refs in pairs(b.images and b.images.rows or {}) do
					if image.names(refs, src) then
						first, last = math.min(first, row), math.max(last, row + 1)
					end
				end
				if last >= 0 then
					relay(buf, first, last)
				end
			end
		end,
	})
	api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(args)
			forget_view(tonumber(args.match))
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
					restore_topfill(v)
					if ctx then
						keep_topfill(v, ctx)
					end
				end
			end
			if moved then
				row_scroll_pending = false
			end
		end,
		-- nvim draws the window's lines after on_win, with the cursor where it draws it. While
		-- 'incsearch' shows a match, the cursor is on the match only while nvim draws, and no event
		-- comes before the drawing.
		on_win = function(_, win, buf, toprow, botrow)
			local v = current_view(win)
			if not v then
				return
			end
			-- All with the geometry laid out with. Reading the window's makes nvim count its rows,
			-- and nvim must find after it draws that the rows laid out here grew, to keep the cursor
			-- in the window (design.md 配置し直す時機).
			local ctx = reveal.context()
			if scale and (not v.top or v.top.topline ~= toprow + 1) then
				keep_topfill(v, ctx)
			end
			sync_reveal(v, ctx)
			local height = api.nvim_win_get_height(win)
			lay_waiting(v, toprow - height, botrow + height + 1, ctx)
			lay_waiting_blocks(v, toprow - height, botrow + height + 1, ctx)
			draw_quotes(buf, v.geo, toprow, botrow + 1)
			redraw_miscounted_top(v)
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
