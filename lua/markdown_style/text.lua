-- The rows of text that no heading or block holds: the bullet and the checkbox of a list item, the
-- icons of links, the < and > of autolinks (design.md リストの記号, チェックボックス, リンク); and the
-- `>` of block quotes on the later rows of every line (design.md 折り返した引用). A row takes as many
-- screen rows whether nvim conceals it or shows its source: the form with fewer rows gets blank
-- rows after its text, as a heading's revealed form does (design.md conceal と見せる行).
local screen = require("markdown_style.screen")
local style = require("markdown_style.style")

local M = {}

-- Above treesitter's highlights, as a heading's.
local STYLE_PRIORITY = vim.hl.priorities.treesitter + 1

-- What the plugin hides of a row: its bullets, its task's marker and box, and the < and > of its
-- autolinks. As ranges that screen.lua lays out, and as marks. nvim draws a conceal char in the
-- mark's hl_group (design.md リストの記号, チェックボックス). Both forms of a row hold the marks: on
-- the rows it reveals, nvim shows the source.
---@param m markdown_style.Items?
---@param links markdown_style.Link[]?
---@return markdown_style.Hidden[], markdown_style.Mark[]
function M.conceal(m, links)
	local hidden, marks = {}, {}
	local function hide(s, e, char, opts)
		hidden[#hidden + 1] = { s = s, e = e, char = char }
		opts.end_col, opts.conceal = e, char
		marks[#marks + 1] = { col = s, opts = opts }
	end
	for _, b in ipairs(m and m.bullets or {}) do
		hide(b.col, b.col + 1, style.glyph(b.depth), { hl_group = style.bullet })
	end
	local task = m and m.task
	if task then
		local box = task.checked and style.checked or style.unchecked
		hide(task.start, task.stop, box.icon, { hl_group = box.group, priority = STYLE_PRIORITY })
	end
	for _, l in ipairs(links or {}) do
		for _, b in ipairs(l.brackets or {}) do
			hide(b, b + 1, "", {})
		end
	end
	return hidden, marks
end

-- The `>` of a quote, as treesitter colors the source's (design.md 折り返した引用).
local QUOTE = { ">", style.quote_mark }

-- The `>` at the bytes `quotes` of a line again on each later row of the line, where it falls in
-- the blank cells that 'breakindent' starts the row with: after 'showbreak' with sbr, before it
-- without, from the number column with 'cpoptions' n. nvim draws an overlay that repeats on each
-- later row at the cell it has on the first row, whatever the later row holds: wrapped text, or
-- the plugin's chunks (design.md 折り返した引用).
---@param quotes integer[]?
---@return markdown_style.Mark[]
function M.quotes(g, line, quotes)
	if not quotes or not g.wrap or not g.bri then
		return {}
	end
	local head = screen.head(g, line)
	local from = g.bri.sbr and g.sbr or 0
	local to = g.bri.sbr and head or head - g.sbr
	local L = screen.layout(g, line, {})
	local marks = {}
	for _, byte in ipairs(quotes) do
		local at = L.after[byte]
		if at and at < g.first and at + g.numcol >= from and at + g.numcol < to then
			marks[#marks + 1] = {
				col = byte,
				opts = {
					virt_text = { QUOTE },
					virt_text_pos = "overlay",
					virt_text_repeat_linebreak = true,
					hl_mode = "combine",
				},
			}
		end
	end
	return marks
end

---@class markdown_style.LineForm The marks of a row of text in a window, in its two forms.
---@field drawn markdown_style.Mark[] While nvim conceals the row.
---@field revealed markdown_style.Mark[] While nvim shows its source.
---@field rows integer The screen rows of its text in the form that takes more, before its images.

---@class markdown_style.Shown Rows of chunks that a line shows under its text: its images.
---@field rows table[]
---@field key string Names the rows.

-- Blank rows at the end of the line, after its text and the chunks at its end in decor, that make
-- its text take n rows, then the rows `under`. Nil when screen.lua cannot promise them, and false
-- when there are none to add.
---@param L markdown_style.ScreenLayout The layout of line with decor.
---@return markdown_style.Mark|false|nil
local function pad(g, line, decor, L, n, under)
	local rows = {}
	for i = 1, n - L.rows do
		rows[i] = {}
	end
	vim.list_extend(rows, under)
	if #rows == 0 then
		return false
	end
	local chunks = screen.rows(g, line, decor, #line, rows, nil)
	if not chunks then
		return nil
	end
	local inline = vim.list_extend({ { #line, chunks } }, decor.inline or {})
	if screen.layout(g, line, { conceal = decor.conceal, inline = inline }).rows ~= n + #under then
		return nil
	end
	return { col = #line, opts = { virt_text = chunks, virt_text_pos = "inline", right_gravity = true } }
end

---@param m markdown_style.Items?
---@param t markdown_style.Text?
---@param shown markdown_style.Shown?
---@return markdown_style.LineForm
local function form(g, line, m, t, active, shown)
	local links = t and t.links or {}
	local hidden, marks = M.conceal(m, links)
	local revealed = vim.list_slice(marks)
	-- At 'conceallevel' 0, nvim reveals every row: both forms are the source.
	local icons, drawn = {}, revealed
	if g.conceallevel > 0 then
		drawn = vim.list_slice(marks)
		-- The icon of each link before its first byte, which nvim hides (design.md リンク).
		for _, l in ipairs(links) do
			local chunks = { { l.icon, style.link } }
			icons[#icons + 1] = { l.col, chunks }
			drawn[#drawn + 1] = { col = l.col, opts = { virt_text = chunks, virt_text_pos = "inline" } }
		end
		if active then
			vim.list_extend(hidden, t and t.hidden or {})
		end
	else
		hidden = {}
	end
	local under = shown and shown.rows or {}
	if not g.wrap or not g.exact or #hidden + #icons + #under == 0 then
		return { drawn = drawn, revealed = revealed, rows = g.wrap and screen.layout(g, line, {}).rows or 1 }
	end
	local concealed = { conceal = screen.conceal(hidden, #line), inline = icons }
	local D, R = screen.layout(g, line, concealed), screen.layout(g, line, {})
	-- Both forms take n rows of text: the one that takes fewer gets blank rows after its text. The
	-- images come under those n rows, so that they stay where they are when nvim reveals the row.
	-- Rows go only where screen.lua places them exactly. A form that adds none needs only nvim's
	-- count of its rows, which a layout keeps where nvim draws the line otherwise than it counts it
	-- (a TAB that 'linebreak' measures).
	local n = math.max(D.rows, R.rows)
	local function finish(with)
		local d = pad(g, line, concealed, D, n, with)
		local r = drawn == revealed and d or pad(g, line, {}, R, n, with)
		if d == nil or r == nil then
			return nil
		end
		local out = { drawn = drawn, revealed = revealed, rows = n }
		if d then
			out.drawn = vim.list_extend(vim.list_slice(drawn), { d })
		end
		if r and drawn ~= revealed then
			out.revealed = vim.list_extend(vim.list_slice(revealed), { r })
		elseif r then
			out.revealed = out.drawn
		end
		return out
	end
	return finish(under) or finish({}) or { drawn = drawn, revealed = revealed, rows = n }
end

-- Forms by every input, in two generations of FORMS: a row keeps its form while another row
-- changes, and in each window of one geometry.
---@type table<string, markdown_style.LineForm>
local forms, forms_old, forms_fresh, FORMS = {}, {}, 0, 4000

-- The marks of a row of text in a window with geometry g, in both forms, which take the same
-- screen rows. m and t are what the row holds of list items and of inline text; active is whether
-- nvim's treesitter highlighter conceals in the buffer. shown are the rows of its images, which
-- come under its text in both forms (design.md 画像).
---@param m markdown_style.Items?
---@param t markdown_style.Text?
---@param shown markdown_style.Shown?
---@return markdown_style.LineForm
function M.form(g, line, m, t, active, shown)
	local parts = { g.key, active and "a" or "", shown and shown.key or "", line }
	for _, b in ipairs(m and m.bullets or {}) do
		parts[#parts + 1] = ("b%d:%d"):format(b.col, b.depth)
	end
	local task = m and m.task
	if task then
		parts[#parts + 1] = ("t%d:%d:%s"):format(task.start, task.stop, tostring(task.checked))
	end
	for _, l in ipairs(t and t.links or {}) do
		parts[#parts + 1] = ("l%d:%s:%s"):format(l.col, l.icon, table.concat(l.brackets or {}, ","))
	end
	if active then
		for _, h in ipairs(t and t.hidden or {}) do
			parts[#parts + 1] = ("h%d:%d:%s"):format(h.s, h.e, h.char)
		end
	end
	local key = table.concat(parts, "\0")
	local f = forms[key] or forms_old[key]
	if not f then
		f = form(g, line, m, t, active, shown)
		if forms_fresh >= FORMS then
			forms, forms_old, forms_fresh = {}, forms, 0
		end
		forms_fresh = forms_fresh + 1
	end
	forms[key] = f
	return f
end

return M
