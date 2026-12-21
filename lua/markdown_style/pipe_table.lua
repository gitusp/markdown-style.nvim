-- Reads the cells of pipe tables, and draws tables framed by box-drawing lines, with the images and
-- the link icons of their cells (design.md 表).
local cache = require("markdown_style.cache")
local image = require("markdown_style.image")
local inline = require("markdown_style.inline")
local link = require("markdown_style.link")
local screen = require("markdown_style.screen")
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

-- The glyphs of cell texts, by what gives chars their cells (screen.cells_key), the groups below a
-- text, and the text. A generation ends between two reads of a table only, however many cells the
-- table has (design.md 表).
local cell_memo, MEMO = cache.new(math.huge), 4096

---@class markdown_style.Cell A cell's text as the drawn table shows it, and what nvim hides of it.
---@field glyphs markdown_style.Glyph[]
---@field hidden markdown_style.Hidden[] What nvim's highlighter conceals of the text.

---@param under string[] Groups that stack below the text's own.
---@param widths string screen.cells_key() now.
---@return markdown_style.Cell
local function read_cell(text, under, widths)
	local key = widths .. table.concat(under, ",") .. "|" .. text
	local cell = cell_memo:get(key)
	if cell then
		return cell
	end
	local read = inline.read(text)
	local conceal = vim.list_slice(read.conceal)
	-- A link draws its icon and the icon's space before its first byte, in MarkdownStyleLink over
	-- the groups below the text. An autolink's < and > draw nothing (design.md 表, リンク).
	local icons = {}
	for _, l in ipairs(link.read(text)) do
		icons[l.col] = vim.fn.split(l.icon, [[\zs]])
		for _, b in ipairs(l.brackets or {}) do
			conceal[#conceal + 1] = { s = b, e = b + 1, char = "" }
		end
	end
	local over = vim.list_extend({}, under)
	over[#over + 1] = style.link
	local found = {}
	local s = 0
	for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
		for _, icon in ipairs(icons[s] or {}) do
			found[#found + 1] = { text = icon, w = vim.api.nvim_strwidth(icon), hl = over, s = s }
		end
		local hidden
		for _, r in ipairs(conceal) do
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
			found[#found + 1] = { text = drawn, w = vim.api.nvim_strwidth(drawn), hl = hl, s = s }
		end
		s = s + #ch
	end
	return cell_memo:put(key, { glyphs = found, hidden = read.conceal })
end

-- What nvim's highlighter conceals of a table row's text after the block's prefix, at bytes of the
-- text: the markdown_inline conceal of each cell, which nvim parses alone (design.md 表).
---@param header boolean Whether the row is the table's header row.
---@return markdown_style.Hidden[]
function M.hidden(text, header)
	local found = {}
	local texts, starts = tree.cells(text)
	local widths = screen.cells_key()
	for c, cell in ipairs(texts) do
		for _, r in ipairs(read_cell(cell, header and { HEADER } or {}, widths).hidden) do
			found[#found + 1] = { s = starts[c] + r.s, e = starts[c] + r.e, char = r.char }
		end
	end
	return found
end

-- The glyphs of each cell of a row, by what gives chars their cells, whether the row is the header,
-- the table's columns and the row's text, in generations as `cell_memo`.
local row_memo = cache.new(math.huge)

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
	cell_memo:turn(MEMO)
	row_memo:turn(MEMO)
	local lines = vim.api.nvim_buf_get_lines(buf, span.first, span.last + 1, false)
	local model = { align = {}, rows = {}, refs = {} }
	local widths = screen.cells_key()
	for c, cell in ipairs(tree.cells(lines[2]:sub(span.cols[2] + 1))) do
		local left, right = vim.startswith(cell, ":"), vim.endswith(cell, ":")
		model.align[c] = left and right and "center" or right and "right" or "left"
	end
	for i, line in ipairs(lines) do
		if i ~= 2 then
			local text = line:sub(span.cols[i] + 1)
			local key = widths .. (i == 1 and "h" or "") .. "|" .. #model.align .. "|" .. text
			local row = row_memo:get(key)
			if not row then
				local texts = tree.cells(text)
				local under = i == 1 and { HEADER } or {}
				row = {}
				for c = 1, #model.align do
					row[c] = read_cell(texts[c] or "", under, widths).glyphs
				end
				row_memo:put(key, row)
			end
			model.rows[#model.rows + 1] = row
			model.refs[#model.rows] = refs and refs[span.first + i - 1]
		end
	end
	return model
end

---@class markdown_style.CellImage An image that a drawn cell shows.
---@field ref markdown_style.ImageRef
---@field lines table[] Its cells as rows of one chunk, in its natural columns.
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

-- Whether two chunks have the same highlight: none, a group, or a list of groups.
local function same_hl(a, b)
	if a == b then
		return true
	elseif type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
		return false
	end
	for k = 1, #a do
		if a[k] ~= b[k] then
			return false
		end
	end
	return true
end

local function push(chunks, text, hl)
	local last = chunks[#chunks]
	if last and same_hl(last[2], hl) then
		last[1] = last[1] .. text
	else
		chunks[#chunks + 1] = { text, hl }
	end
end

---@class markdown_style.GlyphsSum
---@field w integer The cells of the glyphs.
---@field floor integer The cells of the widest glyph, 0 for none.
---@field runs markdown_style.Chunks The glyphs as chunks, one per run of one group.

-- Each list of glyphs summed up, by the list: read_cell keeps a cell's glyphs while its text stays.
---@type table<markdown_style.Glyph[], markdown_style.GlyphsSum>
local sums = setmetatable({}, { __mode = "k" })

---@param glyphs markdown_style.Glyph[]
---@return markdown_style.GlyphsSum
local function sum(glyphs)
	local found = sums[glyphs]
	if not found then
		found = { w = 0, floor = 0, runs = {} }
		for _, g in ipairs(glyphs) do
			found.w, found.floor = found.w + g.w, math.max(found.floor, g.w)
			push(found.runs, g.text, #g.hl > 0 and g.hl or nil)
		end
		sums[glyphs] = found
	end
	return found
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
			local glyphs = sum(row[c].glyphs)
			floors[c] = math.max(floors[c], glyphs.floor)
			widths[c] = math.max(widths[c], glyphs.w)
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
	-- The usual cell fits on one line, and keeps its glyphs' sum.
	if #cell > 0 and sum(cell).w <= width then
		return { { glyphs = cell, w = sum(cell).w } }
	end
	local lines = {}
	for _, g in ipairs(cell) do
		local line = lines[#lines]
		if not line or line.w + g.w > width then
			line = { glyphs = {}, w = 0 }
			lines[#lines + 1] = line
		end
		line.glyphs[#line.glyphs + 1] = g
		line.w = line.w + g.w
	end
	return lines
end

-- The lines of a cell in a column `w` cells wide: its text wrapped, then its images, one under
-- another, each in at most w columns and in its aspect ratio. A cell with no text has no text line
-- (design.md 表). Adds each image's cells, as placed, to `shown`.
---@param cell markdown_style.CellContent
---@return markdown_style.CellLine[]
local function stack(cell, w, width, height, shown)
	local lines = wrap(cell.glyphs, w)
	for _, img in ipairs(cell.images) do
		local placed, cols = img.lines, img.cols
		if cols > w then
			placed, cols = image.place(img.ref, width, height, w)
		end
		shown[#shown + 1] = { lines = placed, cols = cols }
		for _, line in ipairs(placed) do
			lines[#lines + 1] = { glyphs = {}, w = cols, image = line[1] }
		end
	end
	return lines
end

local function border(widths, dash, left, middle, right)
	local parts = {}
	for c, w in ipairs(widths) do
		parts[c] = string.rep("─", (w + 2) / dash)
	end
	return { { left .. table.concat(parts, middle) .. right, style.rule } }
end

---@alias markdown_style.Chunks [string, any][]

-- The rows that each table row without images drew last, and the columns it drew them in, by its
-- glyphs: `row_memo` keeps those while its text stays. A key that leaves the columns as wide as they
-- were draws its own row only, and block.lua knows the rest of the rows again.
---@type table<markdown_style.Glyph[][], { columns: string, rows: markdown_style.Chunks[] }>
local drawn = setmetatable({}, { __mode = "k" })

---@class markdown_style.BlockLine What a drawn block shows on one of its lines (block.lua).
---@field top markdown_style.Chunks? The block's first line only: the row of the drawing that goes on
---the blank line right above the block, and nowhere without one.
---@field rows markdown_style.Chunks[] The line's rows of the drawing.
---@field tail markdown_style.Chunks[]? Rows that end the line, after the rows that pad it.
---@field fill markdown_style.Chunks? The row that pads the line where its source takes more rows,
---blank when nil.
---@field shown markdown_style.Chunks[]? Rows under the line's source while the block shows as
---source: the images of a table row.

-- The table, line by line of its source, in rows of at most `width` cells. The header's line takes
-- the header row, the delimiter row's line the border under the header, each body row's line its
-- own rows, and the last line the bottom border after them. A line that takes more rows pads with
-- rows of empty cells, before its border. The top border goes on no line of the table: above the
-- header row, it would put the drawn header a row under the header's source, which starts on its
-- line's first row (design.md D24). No border runs
-- between body rows: a row of the drawing that no source line has would show as a blank row under
-- the source of a table that the cursor enters (design.md 表). When the table cannot fit, no column
-- is narrower than CUT cells unless its text is, and nvim cuts each row at the window's edge. A
-- cell's image in row r of the model takes at most height(r) rows. Without 'wrap', each line takes
-- one row: no border above or below, no cell wraps, and no image shows.
---@param model markdown_style.TableModel
---@param height fun(r: integer): integer
---@return markdown_style.BlockLine[]
function M.draw(model, width, height, wrap)
	-- Read at each draw: 'ambiwidth' double or setcellwidths() can widen ─ and │, and every corner
	-- takes what │ takes (design.md 表).
	local dash, bar = vim.api.nvim_strwidth("─"), vim.api.nvim_strwidth("│")
	local cells = {}
	for r, row in ipairs(model.rows) do
		cells[r] = {}
		for c, cell in ipairs(row) do
			cells[r][c] = content(cell, wrap and model.refs[r], c, width, height(r))
		end
	end
	local widths = fit(cells, #model.align, wrap and width or math.huge, dash, bar)
	local function chunks_of(lines, k)
		local chunks = { { "│", style.rule } }
		for c, w in ipairs(widths) do
			local line = (lines[c] or {})[k] or { glyphs = {}, w = 0 }
			local extra = w - line.w
			local before = model.align[c] == "right" and extra
				or model.align[c] == "center" and math.floor(extra / 2)
				or 0
			push(chunks, string.rep(" ", 1 + before))
			if line.image then
				push(chunks, line.image[1], line.image[2])
			end
			for _, run in ipairs(sum(line.glyphs).runs) do
				push(chunks, run[1], run[2])
			end
			push(chunks, string.rep(" ", extra - before + 1))
			push(chunks, "│", style.rule)
		end
		return chunks
	end
	local fill = chunks_of({}, 1)
	local columns = table.concat(widths, ",") .. table.concat(model.align, ",") .. tostring(wrap)
	local out = {}
	for r, row in ipairs(cells) do
		local glyphs, refs, shown = model.rows[r], model.refs[r], {}
		local last = not refs and drawn[glyphs]
		if not last or last.columns ~= columns then
			local stacked, count = {}, 1
			for c, cell in ipairs(row) do
				stacked[c] = stack(cell, widths[c], width, height(r), shown)
				count = math.max(count, #stacked[c])
			end
			last = { columns = columns, rows = {} }
			for k = 1, wrap and count or 1 do
				last.rows[k] = chunks_of(stacked, k)
			end
			drawn[glyphs] = not refs and last or nil
		end
		-- Under the row's source, its images take the cells they take in the drawn table.
		local line = { rows = last.rows, fill = fill, shown = #shown > 0 and image.beside(shown, width) or nil }
		out[#out + 1] = line
		if r == 1 then
			line.top = wrap and border(widths, dash, "┌", "┬", "┐") or nil
			-- The border ends the delimiter row's line: where the line's source takes more rows, the
			-- header's cells grow down to it. A table of no body row has the bottom border there.
			out[#out + 1] = { rows = {}, tail = { border(widths, dash, "├", "┼", "┤") }, fill = fill }
		end
	end
	if wrap then
		out[#out].tail = { border(widths, dash, "└", "┴", "┘") }
	end
	return out
end

return M
