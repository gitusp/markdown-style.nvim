-- What nvim hides of a heading, its links, the units that the layout places, and the marks of its
-- screen rows (design.md conceal と見せる行, 空きセルと予約行, 折り返し, リンク).
local inline = require("markdown_style.inline")
local link = require("markdown_style.link")
local plan = require("markdown_style.plan")
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

-- The links of the heading text, at bytes of its row (design.md リンク).
---@param h markdown_style.Heading
---@return markdown_style.Link[]
function M.links(line, h)
	local found = link.read(line:sub(h.content + 1, h.stop))
	for _, l in ipairs(found) do
		l.row, l.col = h.row, h.content + l.col
		for i, b in ipairs(l.brackets or {}) do
			l.brackets[i] = h.content + b
		end
	end
	return found
end

-- What nvim hides of the heading when it conceals the row: the `#` marker and the < and > of its
-- autolinks, which the plugin conceals itself, and the treesitter conceal (design.md
-- conceal と見せる行, リンク).
---@param h markdown_style.Heading
---@param links markdown_style.Link[] The heading's.
---@return markdown_style.Hidden[]
function M.hidden(buf, h, links)
	local conceal = { { s = h.start, e = h.content, char = "" } }
	for _, l in ipairs(links) do
		for _, b in ipairs(l.brackets or {}) do
			conceal[#conceal + 1] = { s = b, e = b + 1, char = "" }
		end
	end
	if not vim.treesitter.highlighter.active[buf] then
		return conceal
	end
	local rows = {}
	inline.add(rows, tree.parse(buf), "markdown", buf, h.row, h.row + 1)
	vim.list_extend(conceal, rows[h.row] and rows[h.row].conceal or {})
	local text = vim.api.nvim_buf_get_text(buf, h.row, h.content, h.row, h.stop, {})[1]
	for _, r in ipairs(inline.read(text).conceal) do
		conceal[#conceal + 1] = { s = r.s + h.content, e = r.e + h.content, char = r.char }
	end
	return conceal
end

---@class markdown_style.Unit A grapheme nvim draws, or hides, or a conceal it draws as one char, or
---a char of a link's icon that the plugin draws.
---@field start integer The first byte.
---@field stop integer The byte after the unit. The same as start for an icon's char.
---@field text string? The char of a link's icon, or the icon's space, that the plugin draws before
---byte start (design.md リンク).
---@field w integer The cells nvim draws, and wraps the line in: 0 when hidden.
---@field unprintable boolean? Whether nvim draws other chars in its place: a tab's spaces, `^A` or `<80>`.
---@field plain boolean? Whether nvim draws it at 1x with no marker, which ends the GUI's run: an
---unprintable char, or the char of a range hidden without its own at 'conceallevel' 1.
---@field brk boolean? Whether 'linebreak' may break the line after it (design.md 折り返し).

-- The units of text from byte `from` on (design.md 空きセルと予約行). hidden is what nvim conceals
-- at 'conceallevel' cole. A conceal with a replacement char is one unit over its whole range,
-- unless cole is 3, which hides the char too. At cole 1, so is a conceal without one, which nvim
-- draws as concealchar. breakat holds the bytes of 'breakat' when the window has 'linebreak'. Each
-- link puts its icon and the icon's space before the unit of its first byte.
---@param hidden markdown_style.Hidden[]
---@param concealchar string
---@param breakat table<integer, true>?
---@param links markdown_style.Link[] The heading's, in the order of the text.
---@return markdown_style.Unit[]
function M.units(text, from, hidden, cole, concealchar, breakat, links)
	local chars = {}
	local stop = from
	for _, ch in ipairs(vim.fn.split(text:sub(from + 1), [[\zs]])) do
		chars[#chars + 1] = { start = stop, stop = stop + #ch, w = vim.api.nvim_strwidth(ch), unprintable = vim.fn.strtrans(ch) ~= ch }
		stop = stop + #ch
	end
	local units = {}
	local drawn_byte = {}
	local k, l = 1, 1
	while chars[k] do
		local c = chars[k]
		while links[l] and links[l].col <= c.start do
			local col = links[l].col
			for _, ch in ipairs(vim.fn.split(links[l].icon, [[\zs]])) do
				units[#units + 1] = { start = col, stop = col, w = vim.api.nvim_strwidth(ch), text = ch }
			end
			l = l + 1
		end
		local range
		for _, r in ipairs(hidden) do
			if c.start >= r.s and c.start < r.e then
				range = r
			end
		end
		if range and (range.char ~= "" or cole == 1) and cole < 3 then
			local last = k
			while chars[last] and chars[last].start < range.e do
				last = last + 1
			end
			local char = range.char ~= "" and range.char or concealchar
			units[#units + 1] = {
				start = c.start,
				stop = chars[last - 1].stop,
				w = vim.api.nvim_strwidth(char),
				plain = range.char == "" or nil,
			}
			drawn_byte[#units] = char:byte()
			k = last
		else
			local unprintable = not range and c.unprintable or nil
			units[#units + 1] = {
				start = c.start,
				stop = c.stop,
				w = range and 0 or c.w,
				unprintable = unprintable,
				plain = unprintable,
			}
			drawn_byte[#units] = text:byte(c.start + 1)
			k = k + 1
		end
	end
	if breakat then
		-- nvim may break after a drawn char in 'breakat' that the next drawn char is not in, past the
		-- line's leading 'breakat' chars (charsize_regular). It reads the text's chars alone: it breaks
		-- after no char of an icon, and reads past one (design.md 折り返し).
		local lead = 0
		while breakat[text:byte(lead + 1)] do
			lead = lead + 1
		end
		local after
		for i = #units, 1, -1 do
			if units[i].w > 0 and not units[i].text then
				units[i].brk = units[i].start >= lead and breakat[drawn_byte[i]] and not breakat[after] or nil
				after = drawn_byte[i]
			end
		end
	end
	return units
end

-- ------------------------------------------------------------------ rows

-- Above treesitter's highlights, so that the H6 color wins.
local STYLE_PRIORITY = vim.hl.priorities.treesitter + 1

---@class markdown_style.Mark An extmark of a unit, at byte col of the unit's first row.
---@field col integer
---@field opts vim.api.keyset.set_extmark

---@class markdown_style.Drawing The marks of a heading in a window, in its two forms. Both take the
---same screen rows, so the rows below do not move when nvim starts or stops revealing the heading
---(design.md conceal と見せる行).
---@field drawn markdown_style.Mark[] While nvim conceals the row.
---@field revealed markdown_style.Mark[] While nvim shows the row's source.
---@field rows integer The screen rows of the line in either form.
---@field form "enlarged"|"plain"|"bare"

-- Inline chunks by byte: one mark holds the chunks of a byte, as nvim draws several marks of one
-- byte in an order of its own (screen.lua).
---@alias markdown_style.Inline table<integer, [string, any][]>

---@param at markdown_style.Inline
local function put(at, byte, chunks, first)
	local list = at[byte] or {}
	at[byte] = list
	for i, c in ipairs(chunks) do
		table.insert(list, first and i or #list + 1, c)
	end
end

---@param at markdown_style.Inline
local function decor(conceal, at)
	local list = {}
	for byte, chunks in pairs(at) do
		list[#list + 1] = { byte, chunks }
	end
	return { conceal = conceal, inline = list }
end

local function rowcol(g, p)
	if p < g.first then
		return 0, p
	end
	return 1 + math.floor((p - g.first) / g.next), (p - g.first) % g.next
end

-- Whether nvim draws each unit of the text where the plan puts it: segment s on screen row 2s, from
-- cell start on row 0 and cell head on later rows, each unit at the plan's cells from there. nvim can
-- draw a plain unit in other cells than the plan counts (a TAB), so the run after one is checked
-- from where it starts. screen.layout counts a char that starts a later row from the row's start,
-- before nvim's 'breakindent' and 'showbreak' cells.
---@param L markdown_style.ScreenLayout
---@param units markdown_style.Unit[]
---@param p markdown_style.Plan
---@param rows markdown_style.Rows
local function landed(g, L, units, p, rows, head, start)
	local seg, x, shift, rebase = 0, 0, 0, false
	for i, u in ipairs(units) do
		if u.w > 0 and not u.text then
			local at = L.after[u.start]
			if not at then
				return false
			end
			local r, c = rowcol(g, at)
			if r > 0 and c < head then
				c = head
			end
			local want = (seg == 0 and start or head) + x
			if rebase then
				shift, rebase = c - want, false
			end
			if r ~= 2 * seg or c ~= want + shift then
				return false
			end
		end
		rebase = rebase or u.plain == true
		x = x + u.w + p.pads[i]
		if x > (seg == 0 and rows.first or rows.next) then
			seg, x, shift = seg + 1, 0, 0
		end
	end
	return true
end

-- The chunks at the end of the line that end its last row, add `blanks` blank rows, the rows
-- `under`, then the rule row; {} when they add nothing. Nil when screen.rows cannot promise the
-- rows.
local function tail(g, line, d, blanks, under, rule)
	local rows = {}
	for _ = 1, blanks do
		rows[#rows + 1] = {}
	end
	vim.list_extend(rows, under)
	if rule then
		rows[#rows + 1] = { { string.rep("─", g.next), style.rule } }
	end
	if #rows == 0 then
		return {}
	end
	return screen.rows(g, line, d, #line, rows, nil)
end

-- Ends both forms with the same rows: the form with fewer rows gets blank rows after its text, and
-- both the rows `under`, its images, then the rule row (design.md conceal と見せる行, 画像). Returns
-- the rows, or nil when screen.lua cannot promise them. L is the layout of the drawn form. Rows go
-- only where screen.lua places them exactly. A form that adds none needs only nvim's count of its
-- rows, which a layout keeps where nvim draws the line otherwise than it counts it (a TAB that
-- 'linebreak' measures).
---@param concealed markdown_style.Inline
---@param shown markdown_style.Inline
---@param L markdown_style.ScreenLayout
---@return integer?
local function finish(g, line, conceal, concealed, shown, L, under, rule)
	local S = screen.layout(g, line, decor(nil, shown))
	local n = math.max(L.rows, S.rows)
	local dt = tail(g, line, decor(conceal, concealed), n - L.rows, under, rule)
	local st = tail(g, line, decor(nil, shown), n - S.rows, under, rule)
	if not dt or not st then
		return nil
	end
	put(concealed, #line, dt)
	put(shown, #line, st)
	return n + #under + (rule and 1 or 0)
end

-- The marks that both forms have: the level's decoration group over the heading.
---@return markdown_style.Mark[]
local function base(line, h)
	return { { col = h.start, opts = { end_col = #line, hl_group = style.group(h.level), priority = STYLE_PRIORITY } } }
end

-- Hides the `#` marker and the < and > of the autolinks (design.md D3, リンク).
local function hide(marks, h, links)
	marks[#marks + 1] = { col = h.start, opts = { end_col = h.content, conceal = "" } }
	for _, l in ipairs(links) do
		for _, b in ipairs(l.brackets or {}) do
			marks[#marks + 1] = { col = b, opts = { end_col = b + 1, conceal = "" } }
		end
	end
end

-- The scale marker over the heading, but for its unprintable units: nvim draws those at 1x, and the
-- GUI ends a run there. nvim draws a conceal's own char in the Conceal group, which has no marker
-- and would cut the run: the same conceal with the marker, at a higher priority, draws it in the
-- run (design.md 空きセルと予約行, conceal と見せる行).
local function mark_scale(marks, line, h, units, marker, conceal, cole)
	local from = h.start
	for _, u in ipairs(units) do
		if u.unprintable then
			if u.start > from then
				marks[#marks + 1] = { col = from, opts = { end_col = u.start, hl_group = marker } }
			end
			from = u.stop
		end
	end
	if #line > from then
		marks[#marks + 1] = { col = from, opts = { end_col = #line, hl_group = marker } }
	end
	if conceal and cole > 0 and cole < 3 then
		for _, r in ipairs(conceal) do
			if r[3] then
				marks[#marks + 1] = { col = r[1], opts = { end_col = r[2], conceal = r[3], hl_group = marker, priority = 200 } }
			end
		end
	end
end

-- The inline chunks as marks. The chunks at the line's end follow the text typed there, and the
-- cursor after the text is drawn before them (insert mode). The rest stay before the text typed at
-- their byte, as a link's icon must stay before its link.
---@param at markdown_style.Inline
local function mark_inline(marks, at, len)
	for byte, chunks in pairs(at) do
		marks[#marks + 1] = {
			col = byte,
			opts = { virt_text = chunks, virt_text_pos = "inline", right_gravity = byte == len },
		}
	end
end

-- The cells before the heading's `#` on the line's first row: a quote's > or a list's bullet keep
-- theirs there. Nil when they fill the row. conceal is what the form hides.
---@return integer?
local function lead(g, line, conceal, mark)
	if mark == 0 then
		return 0
	end
	local L = screen.layout(g, line, { conceal = conceal })
	local pre = L.exact and L.after[mark]
	if not pre or pre >= g.first then
		return nil
	end
	return pre
end

-- The enlarged form (design.md 空きセルと予約行, 折り返し): each segment of the text, then its
-- reserved row, a row of pads; the rule as the line's last row. No chunk sits before the text, so
-- a cursor column means the same char in both forms, but where a reserved row would start under
-- the text (below). Revealed, the heading is its source at 1x on the same first row, then blank
-- rows (D16). Nil when the plan does not fit or nvim would not draw it where the plan puts it.
---@param try fun(units: markdown_style.Unit[], percent: integer, rows: markdown_style.Rows): markdown_style.Plan?
---@return markdown_style.Drawing?
local function enlarged(line, h, links, hidden, conceal, g, percent, rule, under, try)
	local units = M.units(line, h.start, hidden, g.conceallevel, g.concealchar, g.breakat or nil, links)
	local head = screen.head(g, line)
	local mark = (line:find("#", h.start + 1, true) or 1) - 1
	local pre = lead(g, line, conceal, mark)
	if not pre then
		return nil
	end
	-- A reserved row is a continuation row, which starts with nvim's 'breakindent' and 'showbreak'
	-- cells. Under the first segment's run, the GUI would draw them over its lower half: blank
	-- cells before the text move it right of them. The form hides an indent that 'breakindent'
	-- keeps; 'cpoptions' n starts later rows numcol cells left.
	local start = math.max(pre, head - g.numcol)
	if start >= g.first then
		return nil
	end
	local rows = { first = g.first - start, next = g.next - head, breaks = true }
	local p = try(units, percent, rows)
	if not p then
		return nil
	end
	local marker = style.marker(p.percent)
	local concealed = {} ---@type markdown_style.Inline
	if start > pre then
		put(concealed, mark, { { string.rep(" ", start - pre) } })
	end
	for i, u in ipairs(units) do
		if u.text then
			put(concealed, u.start, { { u.text, { marker, style.link } } })
		end
		if p.pads[i] > 0 then
			put(concealed, u.stop, { { string.rep(" ", p.pads[i]), style.pad } })
		end
	end
	-- The plan's pads hold the reserved rows of the segments before the last. The last segment's
	-- text row ends in unmarked cells, so that its run ends at its last char, and its reserved row
	-- follows.
	local fill = screen.rows(g, line, decor(conceal, concealed), #line, {}, nil)
	if not fill then
		return nil
	end
	put(concealed, #line, fill)
	local reserved = screen.rows(g, line, decor(conceal, concealed), #line, { {} }, style.pad)
	if not reserved then
		return nil
	end
	put(concealed, #line, reserved)
	local L = screen.layout(g, line, decor(conceal, concealed))
	if not L.exact or L.rows ~= 1 + p.rows or not landed(g, L, units, p, rows, head, start) then
		return nil
	end
	local shown = {} ---@type markdown_style.Inline
	local n = finish(g, line, conceal, concealed, shown, L, under, rule)
	if not n then
		return nil
	end
	local drawn = base(line, h)
	hide(drawn, h, links)
	mark_scale(drawn, line, h, units, marker, conceal, g.conceallevel)
	mark_inline(drawn, concealed, #line)
	local revealed = base(line, h)
	mark_inline(revealed, shown, #line)
	return { drawn = drawn, revealed = revealed, rows = n, form = "enlarged" }
end

-- The marks of a heading in a window with geometry g, in both forms (design.md 空きセルと予約行,
-- 折り返し, conceal と見せる行). hidden is what nvim hides of the line when it conceals it
-- (M.hidden). The forms, in the order tried:
-- - enlarged, for H1 to H3 when the GUI follows the scale contract and the window wraps;
-- - plain: 1x, `#` hidden, H5 and H6 shrunk, the rule as the line's last row. Without the rule and
--   the images where screen.lua cannot place them in both forms: the form with fewer rows still
--   gets its blank rows;
-- - bare: where screen.lua cannot place even those, as in a window whose wrap it cannot predict,
--   nothing that changes the line's cells: both forms are the source, which nvim still conceals.
-- Without 'wrap', a line takes one row: the plain form, with no rule. The rows `under`, the
-- heading's images, come right above the rule in the forms that wrap (design.md 画像).
---@param g markdown_style.ScreenGeo
---@param under table[]? Rows of chunks.
---@return markdown_style.Drawing
function M.draw(line, h, links, hidden, g, scale, under)
	under = under or {}
	local level = style.levels[h.level]
	local percent = scale and level.percent or 100
	local rule = level.rule and g.wrap
	local conceal = screen.conceal(hidden, #line)
	if percent > 100 and g.wrap and g.conceallevel > 0 then
		for _, try in ipairs({ plan.plan, plan.shrink }) do
			local d = enlarged(line, h, links, hidden, conceal, g, percent, rule, under, try)
			if d then
				return d
			end
		end
	end
	local marker = percent < 100 and style.marker(percent) or nil
	local concealed = {} ---@type markdown_style.Inline
	for _, l in ipairs(links) do
		put(concealed, l.col, { { l.icon, marker and { marker, style.link } or style.link } })
	end
	local shown = {} ---@type markdown_style.Inline
	local n, form = 1, "plain"
	if g.wrap then
		local L = screen.layout(g, line, decor(conceal, concealed))
		n = finish(g, line, conceal, concealed, shown, L, under, rule)
			or finish(g, line, conceal, concealed, shown, L, {}, false)
		if not n then
			n, form = screen.layout(g, line, {}).rows, "bare"
		end
	end
	local drawn = base(line, h)
	local revealed = base(line, h)
	if marker then
		mark_scale(drawn, line, h, {}, marker, form == "plain" and conceal, g.conceallevel)
		mark_scale(revealed, line, h, {}, marker)
	end
	if form == "plain" then
		hide(drawn, h, links)
		mark_inline(drawn, concealed, #line)
		mark_inline(revealed, shown, #line)
	end
	return { drawn = drawn, revealed = revealed, rows = n, form = form }
end

return M
