-- A window projects one document into its scoped extmarks.
local api = vim.api
local block = require("markdown_style.block")
local document = require("markdown_style.document")
local geometry = require("markdown_style.geometry")
local heading = require("markdown_style.heading")
local image = require("markdown_style.image")
local mark = require("markdown_style.marks").put
local plan = require("markdown_style.plan")
local quote = require("markdown_style.quote")
local reveal = require("markdown_style.reveal")
local style = require("markdown_style.style")

local M = {}
local qns = api.nvim_create_namespace("markdown_style.quotes")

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
---@field doc markdown_style.Document
---@field scale boolean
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

-- nvim keeps namespace ids for the session. Rebind each set to one live view at a time.
local free, allocated = {}, 0

---@return markdown_style.View
function M.new(win, doc, scale)
	local ids = table.remove(free)
	if not ids then
		allocated = allocated + 1
		ids = {
			api.nvim_create_namespace("markdown_style.win" .. allocated),
			api.nvim_create_namespace("markdown_style.blocks" .. allocated),
			api.nvim_create_namespace("markdown_style.images" .. allocated),
			api.nvim_create_namespace("markdown_style.links" .. allocated),
		}
	end
	for _, id in ipairs(ids) do
		api.nvim__ns_set(id, { wins = { win } })
	end
	return {
		doc = doc,
		scale = scale,
		ns = ids[1],
		bns = ids[2],
		ins = ids[3],
		lns = ids[4],
		win = win,
		buf = doc.buf,
		laid = {},
		blocks = {},
		revealed = { reveal.span(win, reveal.context()) },
		undrawn = {},
	}
end

function M.clear(v)
	local ids = { v.ns, v.bns, v.ins, v.lns }
	for _, id in ipairs(ids) do
		api.nvim_buf_clear_namespace(v.buf, id, 0, -1)
		api.nvim__ns_set(id, { wins = {} })
	end
	free[#free + 1] = ids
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
	local percent = v.scale and style.levels[h.level].percent or 100
	local line = api.nvim_buf_get_lines(v.buf, h.row, h.row + 1, false)[1]
	local conceals = percent ~= 100 and geo.conceallevel > 0
	local links = heading.links(line, h, conceals and vim.treesitter.highlighter.active[v.buf])
	local revealed = reveal.rows(v.win, h.row, h.row, ctx)
	local laid = {} ---@type markdown_style.Laid
	v.laid[h.row] = laid
	-- A revealed row shows its source, where an icon would push the text that the user edits
	-- (design.md リンク).
	if #links > 0 then
		laid.revealed = revealed
		laid.links = not revealed and links or nil
	end
	if percent ~= 100 then
		laid.conceal = conceals and heading.hidden(v.buf, h, links) or {}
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

local function drawn_block(v, row)
	for _, b in pairs(v.blocks) do
		if drawn(b) and b.span.first <= row and row <= b.span.last then
			return b
		end
	end
end

-- The rows that an image on `row` may take: the window's text rows, less the one text row that
-- nvim keeps, less the reserved row of an enlarged heading right below. With the next row as the
-- topline, nvim draws the image above that reserved row (design.md 画像).
local function room(v, row)
	local height = v.geo.height - 1
	local next_head = v.scale and v.doc.heads[row + 1]
	if next_head and style.levels[next_head.level].percent > 100 then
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

local function place_images(v, row, refs)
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

local function lay_images(v, first, last)
	api.nvim_buf_clear_namespace(v.buf, v.ins, first, last)
	local imgs = v.doc.images
	if not imgs then
		return
	end
	for row, refs in pairs(imgs.rows) do
		if row >= first and row < last and not drawn_block(v, row) then
			place_images(v, row, refs)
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
	local links = v.doc.links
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
	local imgs = v.doc.images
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
	if not drew and drawn(b) then
		api.nvim_buf_clear_namespace(v.buf, v.ins, b.span.first, b.span.last + 1)
	elseif drew and not drawn(b) then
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
---@param found markdown_style.Found|markdown_style.Document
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

-- A single image can occupy many cells. Finish each affected table once per
-- window before image-preview unloads the previous id.
function M.relay(v, rows)
	local blocks = {}
	for row in pairs(rows) do
		local b = drawn_block(v, row)
		if b then
			blocks[b] = true
		else
			api.nvim_buf_clear_namespace(v.buf, v.ins, row, row + 1)
			place_images(v, row, v.doc.images.rows[row])
		end
	end
	if next(blocks) then
		local ctx = reveal.context()
		for b in pairs(blocks) do
			lay_block(v, b, ctx)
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
	for row = first, last - 1 do
		if v.laid[row] == WAITING then
			lay(v, v.doc.heads[row], ctx)
		end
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

-- The rows [first, last) that nvim counts down from the window's topline to fill the window, when
-- drawn blocks of the view hide some of them. The topline is the one nvim drew the window with,
-- moved with the text since: reading the window's own changes its view or its curswant (design.md
-- 配置し直す時機).
---@return integer[]?
function M.rows_to_count(v)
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

-- Shows the reserved row of an enlarged heading on the window's topline: nvim 0.12.7 draws the
-- virt_lines above the topline only when 'topfill' is above 0. While skipcol is above 0, the
-- heading's first row and its reserved row are above the window, so 'topfill' stays 0 (#88). After
-- the user scrolls just that row away with a key of ROW_SCROLLS, keeps it so. Runs in on_start, as
-- 'topfill' can change with no WinScrolled, and again in on_win for a topline it did not see:
-- another provider's later on_start can move the view (design.md 空きセルと予約行, #141).
---@param ctx markdown_style.Reveal
local function keep_topfill(v, ctx, row_scroll_pending)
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

-- At EOF nvim can leave less than 'scrolloff' above the cursor. Changing
-- the height of a heading above the window then scrolls back into it (#88).
local function short_margin()
	return vim.wo.smoothscroll and vim.fn.winline() <= vim.wo.scrolloff and vim.fn.line("w$") == vim.fn.line("$")
end

-- Lays out again the headings and the blocks that were laid out with another reveal state than
-- they have now: the cursor came to them or left them. A block is laid out again too when a fold
-- over it or next to it opened or closed. A heading far from the cursor waits. So does a revealed
-- heading right above the topline while 'topfill' is above 0: its blank rows are the topline's
-- filler, and laid out again, it would move the rows below it (design.md conceal と見せる行).
---@param ctx markdown_style.Reveal
function M.reveal(v, ctx)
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
	local far, view, short
	for row, laid in pairs(v.laid) do
		local was = laid.revealed
		if was ~= nil and was ~= reveal.rows(v.win, row, row, ctx) then
			view = view or api.nvim_win_call(v.win, vim.fn.winsaveview)
			local keep = was and row == view.topline - 2 and view.topfill > 0
			if not keep and was and laid.kept and row < view.topline - 1 then
				if short == nil then
					short = api.nvim_win_call(v.win, short_margin)
				end
				keep = short
			end
			if not keep then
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

function M.shift(v, first, last_old, last_new)
	local delta = last_new - last_old
	v.laid = document.shift(v.laid, first, last_old, delta)
	forget_blocks(v, first, last_old)
	v.blocks = document.shift(v.blocks, first, last_old, delta)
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

-- A change of geometry supersedes any pending partial layout. Link icons
-- depend on the document and the reveal span alone.
function M.sync(v, change)
	local geo = geometry.of(v.win)
	if not v.geo then
		lay_links(v, 0, math.huge)
	elseif change then
		lay_links(v, change.first, change.last)
	end
	if not v.geo or v.geo.key ~= geo.key then
		local count = api.nvim_buf_line_count(v.buf)
		v.geo = geo
		lay_rows(v, 0, count, v.doc)
		lay_images(v, 0, count)
		return
	end
	local resized = v.geo.height ~= geo.height
	v.geo = geo
	if change then
		lay_rows(v, change.first, change.last, change)
		-- The image above may have gained or lost a heading reservation.
		lay_images(v, math.max((change.image_first or change.first) - 1, 0), change.image_last or change.last)
	end
	if resized and v.doc.images then
		M.relay(v, v.doc.images.rows)
	end
end

function M.start(v, ctx, row_scroll_pending)
	restore_topfill(v)
	if ctx then
		keep_topfill(v, ctx, row_scroll_pending)
	end
end

-- on_win runs after nvim has positioned the cursor, including incsearch.
function M.draw(v, toprow, botrow, row_scroll_pending)
	local ctx = reveal.context()
	if v.scale and (not v.top or v.top.topline ~= toprow + 1) then
		keep_topfill(v, ctx, row_scroll_pending)
	end
	M.reveal(v, ctx)
	local height = api.nvim_win_get_height(v.win)
	lay_waiting(v, toprow - height, botrow + height + 1, ctx)
	lay_waiting_blocks(v, toprow - height, botrow + height + 1, ctx)
	draw_quotes(v.buf, v.geo, toprow, botrow + 1)
	redraw_miscounted_top(v)
end

return M
