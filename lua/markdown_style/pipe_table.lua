-- Reads the cells of pipe tables, and draws tables framed by box-drawing lines, with the images and
-- the link icons of their cells (design.md 表).
local image = require("markdown_style.image")
local inline = require("markdown_style.inline")
local link = require("markdown_style.link")
local style = require("markdown_style.style")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.Glyph A grapheme as the drawn table shows it, after conceal.
---@field text string
---@field w integer The cells it takes.
---@field hl string[] The groups nvim's highlighter gives it, stacked, the highest last.
---@field s integer From 0, its first byte in the cell's text, the link's for a link's icon: the <img>
---tag of a placed image drops it.

---@alias markdown_style.Align "left"|"right"|"center"

---@class markdown_style.TableModel
---@field align markdown_style.Align[] One per cell of the delimiter row: the columns.
---@field rows markdown_style.Glyph[][][] Rows, then cells, then glyphs. The header row comes
---first, and the delimiter row is left out. Every row has one cell per column.
---@field refs table<integer, markdown_style.ImageRef[]> By row of rows: the images that the row
---names, in the order of its text. Only rows that name one.

-- The markdown tree's capture on a header cell. nvim stacks it below the cell's inline captures.
local HEADER = "@markup.heading.markdown"

-- The glyphs of cell texts, by 'ambiwidth', the groups below a text, and the text, in two
-- generations (design.md 表).
---@type table<string, markdown_style.Glyph[]>
local memo, old, fresh, MEMO = {}, {}, 0, 4096

---@param under string[] Groups that stack below the text's own.
---@return markdown_style.Glyph[]
local function glyphs(text, under)
	local key = vim.o.ambiwidth .. "|" .. table.concat(under, ",") .. "|" .. text
	local found = memo[key] or old[key]
	if found then
		memo[key] = found
		return found
	end
	local read = inline.read(text)
	-- A link draws its icon and the icon's space before its first byte, in MarkdownStyleLink over
	-- the groups below the text, and its text underlined. An autolink's < and > draw nothing
	-- (design.md 表, リンク).
	local icons, spans = {}, {}
	for _, l in ipairs(link.read(text)) do
		icons[l.col] = vim.fn.split(l.icon, [[\zs]])
		for _, b in ipairs(l.brackets or {}) do
			read.conceal[#read.conceal + 1] = { s = b, e = b + 1, char = "" }
		end
		vim.list_extend(spans, l.spans)
	end
	local over = vim.list_extend({}, under)
	over[#over + 1] = style.link
	found = {}
	local s = 0
	for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
		for _, icon in ipairs(icons[s] or {}) do
			found[#found + 1] = { text = icon, w = vim.api.nvim_strwidth(icon), hl = over, s = s }
		end
		local hidden
		for _, r in ipairs(read.conceal) do
			if s >= r.s and s < r.e then
				hidden = r
			end
		end
		local drawn = not hidden and ch or hidden.char ~= "" and s == hidden.s and hidden.char
		if drawn then
			local hl = vim.list_extend({}, under)
			for _, c in ipairs(read.hl) do
				if s >= c.s and s < c.e then
					hl[#hl + 1] = c.hl
				end
			end
			-- A cell's text is one row: each span is on row 0.
			for _, span in ipairs(spans) do
				if s >= span[2] and s < span[3] then
					hl[#hl + 1] = style.link_text
				end
			end
			found[#found + 1] = { text = drawn, w = vim.api.nvim_strwidth(drawn), hl = hl, s = s }
		end
		s = s + #ch
	end
	memo[key], fresh = found, fresh + 1
	return found
end

-- The border draws whole ─ over a column's text and its two padding cells (design.md 表).
local function whole(w, dash)
	return math.ceil((w + 2) / dash) * dash - 2
end

-- The cells of text below which a column of a table cut at the window's edge does not narrow
-- (design.md 表).
local CUT = 6

-- The cells of the table on span, read from its rows' text, and the images that they name
-- (design.md 表).
---@param span markdown_style.BlockSpan
---@param refs table<integer, markdown_style.ImageRef[]>? The buffer's images by row.
---@return markdown_style.TableModel
function M.read(buf, span, refs)
	if fresh >= MEMO then
		memo, old, fresh = {}, memo, 0
	end
	local lines = vim.api.nvim_buf_get_lines(buf, span.first, span.last + 1, false)
	local model = { align = {}, rows = {}, refs = {} }
	local rows = {}
	for i, line in ipairs(lines) do
		local texts = tree.cells(line:sub(span.cols[i] + 1))
		if i == 2 then
			for c, cell in ipairs(texts) do
				local left, right = vim.startswith(cell, ":"), vim.endswith(cell, ":")
				model.align[c] = left and right and "center" or right and "right" or "left"
			end
		else
			local under = i == 1 and { HEADER } or {}
			rows[#rows + 1] = { texts = texts, under = under, refs = refs and refs[span.first + i - 1] }
		end
	end
	for r, row in ipairs(rows) do
		local cells = {}
		for c = 1, #model.align do
			cells[c] = glyphs(row.texts[c] or "", row.under)
		end
		model.rows[r] = cells
		model.refs[r] = row.refs
	end
	return model
end

---@class markdown_style.CellImage An image that a drawn cell shows.
---@field ref markdown_style.ImageRef
---@field lines table[] Its cells as virt_lines, in its natural columns.
---@field cols integer Its natural columns: those it takes under a row of the window.

---@class markdown_style.CellContent What a drawn cell shows.
---@field glyphs markdown_style.Glyph[]
---@field images markdown_style.CellImage[]

-- What the cell of column c shows: its images that have cells, and its glyphs but those of the
-- images' <img> tags, with the blanks then left at either end dropped. A `![](...)` keeps its alt,
-- as conceal leaves it. An image with no cells yet keeps its syntax as text (design.md 表).
---@param glyphs markdown_style.Glyph[]
---@param refs markdown_style.ImageRef[]?
---@return markdown_style.CellContent
local function content(glyphs, refs, c, width, height)
	local images = {}
	for _, ref in ipairs(refs or {}) do
		if ref.cell and ref.cell.col == c then
			local lines, cols = image.place(ref, width, height)
			if lines then
				images[#images + 1] = { ref = ref, lines = lines, cols = cols }
			end
		end
	end
	if #images == 0 then
		return { glyphs = glyphs, images = images }
	end
	local kept = {}
	for _, g in ipairs(glyphs) do
		local in_tag = false
		for _, img in ipairs(images) do
			local tag = img.ref.cell.tag
			in_tag = in_tag or tag ~= nil and g.s >= tag[1] and g.s < tag[2]
		end
		if not in_tag then
			kept[#kept + 1] = g
		end
	end
	local i, j = 1, #kept
	while i <= j and not kept[i].text:find("%S") do
		i = i + 1
	end
	while j >= i and not kept[j].text:find("%S") do
		j = j - 1
	end
	return { glyphs = vim.list_slice(kept, i, j), images = images }
end

-- An image counts its natural columns in its column's natural width, and sets no floor: it
-- narrows to any width (design.md 表).
---@param cells markdown_style.CellContent[][] Rows, then cells.
---@return integer[] The text width of each column.
local function fit(cells, columns, width, dash, bar)
	local widths, floors, natural = {}, {}, {}
	local total = bar
	for c = 1, columns do
		widths[c], floors[c] = 1, 1
		for _, row in ipairs(cells) do
			local w = 0
			for _, g in ipairs(row[c].glyphs) do
				w = w + g.w
				floors[c] = math.max(floors[c], g.w)
			end
			widths[c] = math.max(widths[c], w)
			for _, img in ipairs(row[c].images) do
				widths[c] = math.max(widths[c], img.cols)
			end
		end
		widths[c], floors[c] = whole(widths[c], dash), whole(floors[c], dash)
		natural[c] = widths[c]
		-- A column takes its text, its two padding cells and the │ at its left.
		total = total + widths[c] + 2 + bar
	end
	while total > width do
		local widest
		for c = 1, #widths do
			if widths[c] > floors[c] and (not widest or widths[c] > widths[widest]) then
				widest = c
			end
		end
		if not widest then
			for c = 1, #widths do
				widths[c] = math.min(natural[c], math.max(floors[c], whole(CUT, dash)))
			end
			break
		end
		widths[widest] = widths[widest] - dash
		total = total - dash
	end
	return widths
end

---@class markdown_style.CellLine A line of a drawn cell: glyphs, or one row of an image's cells.
---@field glyphs markdown_style.Glyph[]
---@field w integer The cells it takes.
---@field image table? The one chunk of the image's row, as image-preview.nvim makes it.

-- The glyphs of a cell in lines of at most `width` cells. No glyph is wider: fit keeps a column at
-- least as wide as its widest glyph.
---@param cell markdown_style.Glyph[]
---@return markdown_style.CellLine[]
local function wrap(cell, width)
	local lines = { { glyphs = {}, w = 0 } }
	for _, g in ipairs(cell) do
		local line = lines[#lines]
		if line.w + g.w > width then
			line = { glyphs = {}, w = 0 }
			lines[#lines + 1] = line
		end
		line.glyphs[#line.glyphs + 1] = g
		line.w = line.w + g.w
	end
	return lines
end

-- The lines of a cell in a column `w` cells wide: its text wrapped, then its images, one under
-- another, each in at most w columns and in its aspect ratio. A cell with images and no text has no
-- text line (design.md 表).
---@param cell markdown_style.CellContent
---@return markdown_style.CellLine[]
local function stack(cell, w, width, height)
	local lines = (#cell.glyphs > 0 or #cell.images == 0) and wrap(cell.glyphs, w) or {}
	for _, img in ipairs(cell.images) do
		local placed, cols = img.lines, img.cols
		if cols > w then
			placed, cols = image.place(img.ref, width, height, w)
		end
		for _, line in ipairs(placed) do
			lines[#lines + 1] = { glyphs = {}, w = cols, image = line[1] }
		end
	end
	return lines
end

local function push(chunks, text, hl)
	local last = chunks[#chunks]
	if last and vim.deep_equal(last[2], hl) then
		last[1] = last[1] .. text
	else
		chunks[#chunks + 1] = { text, hl }
	end
end

local function border(widths, dash, left, middle, right)
	local parts = {}
	for c, w in ipairs(widths) do
		parts[c] = string.rep("─", (w + 2) / dash)
	end
	return { { left .. table.concat(parts, middle) .. right, style.rule } }
end

-- The table as virt_lines that take at most `width` cells. When it cannot fit, no column is
-- narrower than CUT cells unless its text is, and nvim cuts each virt_line at the window's edge. A
-- cell's image takes the frame of an image under a row of a window whose text is `width` ×
-- `height` cells (design.md 表).
---@param model markdown_style.TableModel
---@return markdown_style.VirtLines
function M.draw(model, width, height)
	-- Read at each draw: 'ambiwidth' double or setcellwidths() can widen ─ and │, and every corner
	-- takes what │ takes (design.md 表).
	local dash, bar = vim.api.nvim_strwidth("─"), vim.api.nvim_strwidth("│")
	local cells = {}
	for r, row in ipairs(model.rows) do
		cells[r] = {}
		for c, cell in ipairs(row) do
			cells[r][c] = content(cell, model.refs[r], c, width, height)
		end
	end
	local widths = fit(cells, #model.align, width, dash, bar)
	local lines = { border(widths, dash, "┌", "┬", "┐") }
	for r, row in ipairs(cells) do
		local stacked, rows = {}, 1
		for c, cell in ipairs(row) do
			stacked[c] = stack(cell, widths[c], width, height)
			rows = math.max(rows, #stacked[c])
		end
		for k = 1, rows do
			local chunks = { { "│", style.rule } }
			for c, w in ipairs(widths) do
				local line = stacked[c][k] or { glyphs = {}, w = 0 }
				local extra = w - line.w
				local before = model.align[c] == "right" and extra
					or model.align[c] == "center" and math.floor(extra / 2)
					or 0
				push(chunks, string.rep(" ", 1 + before))
				if line.image then
					push(chunks, line.image[1], line.image[2])
				end
				for _, g in ipairs(line.glyphs) do
					push(chunks, g.text, #g.hl > 0 and g.hl or nil)
				end
				push(chunks, string.rep(" ", extra - before + 1))
				push(chunks, "│", style.rule)
			end
			lines[#lines + 1] = chunks
		end
		if r < #cells then
			lines[#lines + 1] = border(widths, dash, "├", "┼", "┤")
		end
	end
	lines[#lines + 1] = border(widths, dash, "└", "┴", "┘")
	return lines
end

return M
