-- The images of markdown buffers: where each `![](...)` and <img> ends, what it names, the size it
-- asks for, and the images of image-preview.nvim that a buffer holds (design.md 画像).
local api = vim.api
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.ImageText An image as the text writes it.
---@field dest string What it names, as its reader unescapes it: no `<>` or `\` of markdown.
---@field ask markdown_style.ImageAsk? The size that the source asks for.
---@field range integer[] Where its syntax is in the buffer, as a treesitter node's range.
---@field cell markdown_style.CellSpot? For an image in a table cell.

---@class markdown_style.CellSpot Where an image is in a table cell (design.md 表).
---@field col integer The cell's column, from 1.
---@field tag integer[]? For an <img> tag, from 0, its first byte in the cell's trimmed text and the
---byte after it. Nil for `![](...)`.

---@class markdown_style.ImageAsk The size of an image that its source asks for (design.md 画像).
---@field width number? In CSS px, one point each.
---@field share number? A share of the window's text width. Never with width.
---@field height number? In CSS px.

---@class markdown_style.ImageRef An image that the text names.
---@field src string The absolute path, or the http or https URL.
---@field ask markdown_style.ImageAsk?
---@field img table? The image-preview.nvim image while the buffer holds it. Nil for a URL read
---while typing, until it ends: each char of a URL being typed names another URL.
---@field cell markdown_style.CellSpot? For an image in a table cell.

---@class markdown_style.Images The images of a buffer that may hold them.
---@field rows table<integer, markdown_style.ImageRef[]> By the row where their syntax ends, in the
---order of the text.
---@field held table<string, table> The image-preview.nvim images the buffer holds, by src.
---@field dir string? The directory that the relative paths of every row read from (M.dir_of).

local preview ---@type table?

-- image-preview.nvim's API, when the plugin is there and found a GUI that follows the image
-- contract: its api is 1. An older image-preview.nvim has no api, and places the images itself.
-- The plugin can reach 'runtimepath' later, as by packadd.
---@return table?
function M.api()
	if not preview then
		local ok, mod = pcall(require, "image_preview")
		preview = ok and type(mod) == "table" and mod or nil
	end
	return preview and preview.api == 1 and preview or nil
end

local image_query ---@type vim.treesitter.Query?

-- Whether an <img start tag begins at s[i] (design.md 画像).
local function img_at(s, i)
	return s:find("^<[iI][mM][gG][\t\n\f\r />]", i) ~= nil
end

local NAMED = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

-- An attribute's value with its character references read: the five named ones above, and the
-- numeric ones. Other named references stay as they are.
---@param value string
---@return string
local function unescape(value)
	return (value:gsub("&(#?)(%w+);", function(hash, body)
		if hash == "" then
			return NAMED[body]
		end
		local n = body:match("^%d+$") and tonumber(body) or body:match("^[xX]%x+$") and tonumber(body:sub(2), 16)
		if n and n > 0 and n <= 0x10FFFF then
			return vim.fn.nr2char(n)
		end
	end))
end

-- The attributes of a start tag in s, read from s[i] right after the tag's name, by lower-case
-- name, and where the `>` that ends the tag is. Nil when no `>` ends it (design.md 画像).
---@return table<string, string>?, integer?
local function attributes(s, i)
	local attrs = {}
	while true do
		i = s:find("[^\t\n\f\r /]", i)
		if not i then
			return nil
		end
		if s:sub(i, i) == ">" then
			return attrs, i
		end
		local name, j = s:match("^([^\t\n\f\r />][^\t\n\f\r />=]*)()", i)
		local value = ""
		local k = s:find("[^\t\n\f\r ]", j)
		if k and s:sub(k, k) == "=" then
			k = s:find("[^\t\n\f\r ]", k + 1)
			if not k then
				return nil
			end
			local quote = s:match("^[\"']", k)
			if quote then
				local close = s:find(quote, k + 1, true)
				if not close then
					return nil
				end
				value, j = s:sub(k + 1, close - 1), close + 1
			else
				value, j = s:match("^([^\t\n\f\r >]*)()", k)
			end
		end
		name = name:lower()
		if attrs[name] == nil then
			attrs[name] = value
		end
		i = j
	end
end

-- An HTML dimension value: the number, and whether it is a percentage. Nil for one that does not
-- parse or is not positive (design.md 画像).
---@return number?, boolean?
local function dimension(value)
	local digits, percent = unescape(value or ""):match("^[\t\n\f\r ]*(%d+%.?%d*)(%%?)")
	local n = tonumber(digits)
	if n and n > 0 then
		return n, percent == "%"
	end
end

-- The image of an <img> tag's attributes, or nil for one with no src or an empty one (design.md
-- 画像).
---@param attrs table<string, string>
---@return markdown_style.ImageText?
local function img_of(attrs)
	local src = attrs.src and unescape(attrs.src):match("^[\t\n\f\r ]*(.-)[\t\n\f\r ]*$")
	if not src or src == "" then
		return nil
	end
	local ask = {}
	local width, share = dimension(attrs.width)
	if share then
		ask.share = width / 100
	else
		ask.width = width
	end
	local height, percent = dimension(attrs.height)
	if not percent then
		ask.height = height
	end
	return { dest = src, ask = ask }
end

---@param found table<integer, markdown_style.ImageText[]>
local function add(found, row, image)
	found[row] = found[row] or {}
	table.insert(found[row], image)
end

local function may_hold_image(text)
	return text:find("![", 1, true) or text:find("<", 1, true) and text:find("<[iI][mM][gG]")
end

-- The images of inline text, parsed alone with markdown_inline: each `![](...)` with a destination
-- and each <img> tag, in the order of the text, with ranges in the text.
---@return markdown_style.ImageText[]
local function read_text(text)
	local found = {}
	local parsed = vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]
	image_query = image_query or vim.treesitter.query.parse("markdown_inline", "[(image) (html_tag)] @image")
	for _, image in image_query:iter_captures(parsed:root(), text) do
		local range = { image:range() }
		if image:type() == "html_tag" then
			local tag = vim.treesitter.get_node_text(image, text)
			local attrs = img_at(tag, 1) and attributes(tag, 5)
			local img = attrs and img_of(attrs)
			if img then
				img.range = range
				found[#found + 1] = img
			end
		else
			for child in image:iter_children() do
				if child:type() == "link_destination" then
					local dest = vim.treesitter.get_node_text(child, text)
					found[#found + 1] = { dest = (dest:match("^<(.*)>$") or dest):gsub("\\(%p)", "%1"), range = range }
					break
				end
			end
		end
	end
	return found
end

-- Appends to found the images of an (inline) node, `![](...)` and <img> tags, by the row where each
-- ends. lines are the buffer's rows from row `top`.
---@param found table<integer, markdown_style.ImageText[]>
local function read_inline(node, lines, top, found)
	local sr = node:range()
	for _, image in ipairs(read_text(tree.text_of(node, lines, top))) do
		local r = image.range
		image.range = { sr + r[1], r[2], sr + r[3], r[4] }
		add(found, sr + r[3], image)
	end
end

-- Appends to found the images in the cells of a table row: nvim injects markdown_inline into each
-- cell alone, and the drawn table reads each cell's text alone (design.md 表).
---@param span markdown_style.BlockSpan
---@param found table<integer, markdown_style.ImageText[]>
local function read_row(span, row, line, found)
	local col = span.cols[row - span.first + 1]
	local cells, starts = tree.cells(line:sub(col + 1))
	for c, cell in ipairs(cells) do
		for _, image in ipairs(may_hold_image(cell) and read_text(cell) or {}) do
			local r = image.range
			local tag = cell:sub(r[2] + 1, r[2] + 1) == "<"
			image.cell = { col = c, tag = tag and { r[2], r[4] } or nil }
			image.range = { row, col + starts[c] + r[2], row, col + starts[c] + r[4] }
			add(found, row, image)
		end
	end
end

-- Appends to found the <img> tags of an (html_block) node, outside its comments, by the row of the
-- `>` that ends each (design.md 画像).
---@param found table<integer, markdown_style.ImageText[]>
local function read_block(node, lines, top, found)
	local text = tree.text_of(node, lines, top)
	local row, row_start = node:range(), 1
	-- The buffer's row and column of byte j, at or after the last byte asked for.
	local function at(j)
		local nl = text:find("\n", row_start, true)
		while nl and nl < j do
			row, row_start = row + 1, nl + 1
			nl = text:find("\n", row_start, true)
		end
		return row, j - row_start
	end
	local i = text:find("<", 1, true)
	while i do
		if text:sub(i, i + 3) == "<!--" then
			local _, close = text:find("-->", i + 4, true)
			if not close then
				return
			end
			i = close + 1
		elseif img_at(text, i) then
			local attrs, close = attributes(text, i + 4)
			if not attrs then
				return
			end
			local img = img_of(attrs)
			if img then
				local r1, c1 = at(i)
				local r2, c2 = at(close)
				img.range = { r1, c1, r2, c2 + 1 }
				add(found, r2, img)
			end
			i = close + 1
		else
			i = i + 1
		end
		i = text:find("<", i, true)
	end
end

-- The images on rows [first, last) and the row above them, whose image can fit another room when
-- the row below changes (design.md 画像). The rows reach to whole (inline) and (html_block) nodes:
-- the row where an image ends can change with the row where it starts. A table row is no such
-- node: its cells are read. Returns the rows [lo, hi) it read, and their images by row.
---@return integer lo, integer hi, table<integer, markdown_style.ImageText[]> found
function M.find(buf, first, last)
	local found = {}
	local lo, hi = math.max(first - 1, 0), math.min(last, api.nvim_buf_line_count(buf))
	if lo >= hi then
		return lo, lo, found
	end
	local root = tree.parse(buf):root()
	-- A row holds one node at most (tree.node_on), so no node reaches out past these.
	for _, row in ipairs({ lo, hi - 1 }) do
		local node = tree.node_on(root, buf, row)
		if node then
			local sr, er = tree.rows_of(node)
			lo, hi = math.min(lo, sr), math.max(hi, er + 1)
		end
	end
	local lines = api.nvim_buf_get_lines(buf, lo, hi, false)
	local seen = {}
	local span ---@type markdown_style.BlockSpan?
	for i, line in ipairs(lines) do
		if may_hold_image(line) then
			local row = lo + i - 1
			local node = tree.node_on(root, buf, row)
			if not node then
				if not span or row > span.last then
					span = tree.table_on(buf, row)
				end
				if span then
					read_row(span, row, line, found)
				end
			elseif not seen[node:id()] then
				seen[node:id()] = true
				if node:type() == "inline" then
					read_inline(node, lines, lo, found)
				else
					read_block(node, lines, lo, found)
				end
			end
		end
	end
	return lo, hi, found
end

-- What an unescaped destination names: the absolute path or the URL, and whether it is a URL. Nil
-- for one that names no image to place. `dir` is the directory that a relative path starts from,
-- nil when there is none.
---@return string?, boolean?
local function resolve(dest, dir)
	local scheme = dest:match("^(%a[%w+.-]*):")
	if scheme then
		scheme = scheme:lower()
		if scheme == "http" or scheme == "https" then
			return dest, true
		end
		return nil
	end
	if dest == "" then
		return nil
	end
	local path = dest:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end)
	if path:sub(1, 1) ~= "/" then
		if not dir then
			return nil
		end
		path = vim.fs.joinpath(dir, path)
	end
	return vim.fs.normalize(path, { expand_env = false }), false
end

-- The directory that a relative path in the buffer starts from, nil when there is none. A name
-- with a scheme, as zipfile:// or scp://, has none. A buffer with no name starts from the working
-- directory of the first window that shows it: an :lcd of another window does not move it.
---@return string?
function M.dir_of(buf)
	local name = api.nvim_buf_get_name(buf)
	if name == "" then
		local tabwin = vim.fn.win_id2tabwin(vim.fn.win_findbuf(buf)[1] or 0)
		return vim.fn.getcwd(tabwin[1] > 0 and tabwin[2] or -1, tabwin[1])
	end
	return name:sub(1, 1) == "/" and vim.fs.dirname(name) or nil
end

---@param imgs markdown_style.Images
---@param ref markdown_style.ImageRef
local function hold(buf, imgs, ref)
	ref.img = M.api().hold(ref.src, buf)
	imgs.held[ref.src] = ref.img
end

-- The buffer lets go of the images that its text no longer names and that the GUI does not have.
-- It keeps the others until it stops: `dd` and then `u` or `p` load nothing again (design.md 画像).
---@param imgs markdown_style.Images
local function release_unnamed(buf, imgs)
	local named = {}
	for _, refs in pairs(imgs.rows) do
		for _, ref in ipairs(refs) do
			if ref.img then
				named[ref.src] = true
			end
		end
	end
	local ip = M.api()
	for src, img in pairs(imgs.held) do
		if not named[src] and not ip.loaded(img) then
			imgs.held[src] = nil
			ip.release(img, buf)
		end
	end
end

-- Reads the images of rows [first, last) and around them again, as M.find, and holds them. A URL
-- read while typing waits for M.hold_waiting, unless the buffer holds it already: typing on the
-- row below a shown URL image reads the image's row again. Typing is insert mode, Replace mode, or
-- a command that <C-o> runs from them. Returns the rows [lo, hi) read.
---@param imgs markdown_style.Images
---@return integer lo, integer hi
function M.read(buf, imgs, first, last)
	local lo, hi, found = M.find(buf, first, last)
	for row in pairs(imgs.rows) do
		if row >= lo and row < hi then
			imgs.rows[row] = nil
		end
	end
	imgs.dir = M.dir_of(buf)
	local mode = api.nvim_get_mode().mode
	local typing = mode:find("^[iR]") or mode:find("^ni")
	for row, texts in pairs(found) do
		local refs = {}
		for _, t in ipairs(texts) do
			local src, url = resolve(t.dest, imgs.dir)
			if src then
				local ref = { src = src, ask = t.ask, cell = t.cell }
				if url and typing then
					ref.img = imgs.held[src]
				else
					hold(buf, imgs, ref)
				end
				refs[#refs + 1] = ref
			end
		end
		imgs.rows[row] = #refs > 0 and refs or nil
	end
	release_unnamed(buf, imgs)
	return lo, hi
end

-- The image whose syntax holds byte col of row: as the text writes it, what it names, and the
-- image-preview.nvim image while the buffer holds it. Nil when there is none, or it names no image
-- to place.
---@param imgs markdown_style.Images
---@return markdown_style.ImageText?, string?, table?
function M.at(buf, imgs, row, col)
	local _, _, found = M.find(buf, row, row + 1)
	for _, texts in pairs(found) do
		for _, t in ipairs(texts) do
			local r = t.range
			if (row > r[1] or row == r[1] and col >= r[2]) and (row < r[3] or row == r[3] and col < r[4]) then
				local src = resolve(t.dest, imgs.dir)
				if not src then
					return nil
				end
				return t, src, imgs.held[src]
			end
		end
	end
end

-- Holds the URLs that waited for typing to end. Returns whether there were any.
---@param imgs markdown_style.Images
function M.hold_waiting(buf, imgs)
	local any = false
	for _, refs in pairs(imgs.rows) do
		for _, ref in ipairs(refs) do
			if not ref.img then
				hold(buf, imgs, ref)
				any = true
			end
		end
	end
	return any
end

-- The buffer lets go of every image it holds. Its marks are gone already.
---@param imgs markdown_style.Images
function M.release_all(buf, imgs)
	local ip = M.api()
	for _, img in pairs(imgs.held) do
		ip.release(img, buf)
	end
	imgs.held, imgs.rows = {}, {}
end

-- x rounded up, past the error of a double (design.md 画像).
local function ceil(x)
	return math.ceil(x - x * 1e-12)
end

-- The frame in columns and rows of an image that asks for `ask`, in a window's frame of `width` ×
-- `height` cells (design.md 画像, D13).
---@param ask markdown_style.ImageAsk?
---@return integer cols, integer rows
local function frame(ask, width, height, cell_width, cell_height)
	if not ask then
		return width, height
	end
	local cols, rows = width, height
	if ask.share then
		cols = math.min(width, ceil(width * ask.share))
	elseif ask.width and cell_width then
		cols = math.min(width, ceil(ask.width / cell_width))
	end
	if ask.height and cell_height then
		rows = math.min(height, ceil(ask.height / cell_height))
	end
	return cols, rows
end

-- The cells of ref's image as rows of one chunk, in the frame its source asks for in a window's
-- frame of `width` × `height` cells. In at most `cols` columns when cols is given: the image keeps
-- its aspect ratio. Also returns the columns that the rows take. Nil while the image has no cells
-- yet.
---@param ref markdown_style.ImageRef
---@param cols integer?
---@return table[]?, integer?
function M.place(ref, width, height, cols)
	if not ref.img then
		return nil
	end
	local ip = M.api()
	local cell_width, cell_height
	if ip.cell_size then
		cell_width, cell_height = ip.cell_size()
	end
	local w, h = frame(ref.ask, width, height, cell_width, cell_height)
	local lines = ip.lines(ref.img, cols and math.min(cols, w) or w, h)
	return lines, lines and api.nvim_strwidth(lines[1][1][1])
end

-- The cells of a row's images as rows of one chunk, one image under another in the order of the
-- text, each as M.place places it in a frame of `width` × `height` cells, and a key that names the
-- rows. Nil when none of them has cells yet.
---@param refs markdown_style.ImageRef[]
---@return table[]?, string?
function M.rows(refs, width, height)
	local out, key
	for _, ref in ipairs(refs) do
		local lines = M.place(ref, width, height)
		if lines then
			out, key = out or {}, key or {}
			vim.list_extend(out, lines)
			-- image-preview.nvim's rows of an image follow from their count and their first row,
			-- which holds the image's id and columns.
			key[#key + 1] = #lines .. "\1" .. lines[1][1][1]
		end
	end
	return out, key and table.concat(key, "\2")
end

-- Placed images as rows of chunks, in their order: side by side, one cell apart, and under the
-- ones before when they do not fit in `width` cells. Nil when there are none.
---@param placed { lines: table[], cols: integer }[] Each image's cells as M.place places them.
---@return table[]?
function M.beside(placed, width)
	local out, band, used = nil, {}, 0
	local function flush()
		local tall = 0
		for _, item in ipairs(band) do
			tall = math.max(tall, #item.lines)
		end
		for k = 1, tall do
			local row = {}
			for j, item in ipairs(band) do
				if j > 1 then
					row[#row + 1] = { " " }
				end
				row[#row + 1] = item.lines[k] and item.lines[k][1] or { string.rep(" ", item.cols) }
			end
			out = out or {}
			out[#out + 1] = row
		end
		band, used = {}, 0
	end
	for _, item in ipairs(placed) do
		if #band > 0 and used + 1 + item.cols > width then
			flush()
		end
		band[#band + 1] = item
		used = used + (used > 0 and 1 or 0) + item.cols
	end
	flush()
	return out
end

-- Whether the row holds a ref to src.
---@param refs markdown_style.ImageRef[]
function M.names(refs, src)
	for _, ref in ipairs(refs) do
		if ref.src == src then
			return true
		end
	end
	return false
end

return M
