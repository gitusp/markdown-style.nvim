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

---@class markdown_style.ImageSource
---@field src string Resolved path or URL.
---@field rows table<integer, true> Rows naming this source, once per row.
---@field img table? Not held yet while typing a new URL.

---@class markdown_style.ImageRef : markdown_style.ImageText
---@field source markdown_style.ImageSource

---@class markdown_style.Images
---@field dir string? Base of relative paths.
---@field rows table<integer, markdown_style.ImageRef[]> By end row, in text order.
---@field sources table<string, markdown_style.ImageSource>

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

function M.may_hold(text)
	return text:find("![", 1, true) or text:find("<", 1, true) and text:find("<[iI][mM][gG]")
end

-- The images of inline text, parsed alone with markdown_inline: each `![](...)` with a destination
-- and each <img> tag, in the order of the text, with ranges in the text.
---@return markdown_style.ImageText[]
function M.read_text(text, root)
	local found = {}
	image_query = image_query or vim.treesitter.query.parse("markdown_inline", "[(image) (html_tag)] @image")
	for _, image in image_query:iter_captures(root, text) do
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

-- Appends to found the <img> tags of an (html_block) node, outside its comments, by the row of the
-- `>` that ends each (design.md 画像).
---@param found table<integer, markdown_style.ImageText[]>
function M.read_block(node, lines, top, found)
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
-- with a scheme, as zipfile:// or scp://, has none.
---@return string?
function M.directory(buf)
	local name = api.nvim_buf_get_name(buf)
	if name ~= "" then
		return name:sub(1, 1) == "/" and vim.fs.dirname(name) or nil
	end
	if api.nvim_get_current_buf() == buf then
		return vim.fn.getcwd()
	end
	local win = vim.fn.win_findbuf(buf)[1]
	if win then
		local tab, nr = unpack(vim.fn.win_id2tabwin(win))
		return vim.fn.getcwd(nr, tab)
	end
end

-- A row owns the occurrences. The source owns the single hold and the inverse index.
function M.clear(imgs, first, last)
	for row, refs in pairs(imgs.rows) do
		if row >= first and row < last then
			for _, ref in ipairs(refs) do
				ref.source.rows[row] = nil
			end
			imgs.rows[row] = nil
		end
	end
end

function M.shift(imgs, first, last_old, delta)
	local rows = {}
	for row, refs in pairs(imgs.rows) do
		if row < first then
			rows[row] = refs
		else
			for _, ref in ipairs(refs) do
				ref.source.rows[row] = nil
			end
			if row >= last_old then
				rows[row + delta] = refs
			end
		end
	end
	-- Finish removing old positions before adding any moved rows of the same source.
	imgs.rows = rows
	for row, refs in pairs(rows) do
		if row >= first then
			for _, ref in ipairs(refs) do
				ref.source.rows[row] = true
			end
		end
	end
end

-- The GUI may still be loading an image deleted from the text. Keep it for undo.
local function release_unnamed(buf, imgs)
	local ip = M.api()
	for src, source in pairs(imgs.sources) do
		if not next(source.rows) and not (source.img and ip.loaded(source.img)) then
			imgs.sources[src] = nil
			if source.img then
				ip.release(source.img, buf)
			end
		end
	end
end

---@param imgs markdown_style.Images
function M.update(buf, imgs, first, last, found)
	M.clear(imgs, first, last)
	local mode = api.nvim_get_mode().mode
	local typing = mode:find("^[iR]") or mode:find("^ni")
	local pending, queued = {}, {}
	for row, texts in pairs(found) do
		local refs = {}
		for _, t in ipairs(texts) do
			local src, url = resolve(t.dest, imgs.dir)
			if src then
				local source = imgs.sources[src]
				if not source then
					source = { src = src, rows = {} }
					imgs.sources[src] = source
				end
				source.rows[row] = true
				t.source = source
				-- Keep the start relative to the end row so edits above do not invalidate it.
				t.range[1], t.range[3] = t.range[1] - row, 0
				refs[#refs + 1] = t
				if not (url and typing) and not queued[src] then
					queued[src] = true
					pending[#pending + 1] = source
				end
			end
		end
		imgs.rows[row] = #refs > 0 and refs or nil
	end
	-- hold can synchronously report a deleted file. Both indexes must be complete.
	for _, source in ipairs(pending) do
		source.img = M.api().hold(source.src, buf)
	end
	release_unnamed(buf, imgs)
end

-- The cursor sees the same resolved occurrence as the view, even in a multiline tag.
---@return markdown_style.ImageRef?
function M.at(imgs, row, col)
	for last, refs in pairs(imgs.rows) do
		if row <= last then
			for _, ref in ipairs(refs) do
				local r = ref.range
				local first = last + r[1]
				if (row > first or row == first and col >= r[2]) and (row < last or col < r[4]) then
					return ref
				end
			end
		end
	end
end

function M.hold_waiting(buf, imgs)
	local rows = {}
	for src, source in pairs(imgs.sources) do
		if not source.img and next(source.rows) then
			source.img = M.api().hold(src, buf)
			for row in pairs(source.rows) do
				rows[row] = true
			end
		end
	end
	return rows
end

function M.release_all(buf, imgs)
	local ip = M.api()
	for _, source in pairs(imgs.sources) do
		if source.img then
			ip.release(source.img, buf)
		end
	end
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

-- The cells of ref's image as virt_lines, in the frame its source asks for in a window's frame of
-- `width` × `height` cells. In at most `cols` columns when cols is given: the image keeps its aspect
-- ratio. Also returns the columns that the lines take. Nil while the image has no cells yet.
---@param ref markdown_style.ImageRef
---@param cols integer?
---@return table[]?, integer?
function M.place(ref, width, height, cols)
	if not ref.source.img then
		return nil
	end
	local ip = M.api()
	local cell_width, cell_height
	if ip.cell_size then
		cell_width, cell_height = ip.cell_size()
	end
	local w, h = frame(ref.ask, width, height, cell_width, cell_height)
	local lines = ip.lines(ref.source.img, cols and math.min(cols, w) or w, h)
	return lines, lines and api.nvim_strwidth(lines[1][1][1])
end

-- The cells of a row's images as virt_lines, one image under another in the order of the text,
-- each as M.place places it. Nil when none of them is shown yet.
---@param refs markdown_style.ImageRef[]
---@return table[]?
function M.lines(refs, width, height)
	local out
	for _, ref in ipairs(refs) do
		local lines = M.place(ref, width, height)
		if lines then
			out = out or {}
			vim.list_extend(out, lines)
		end
	end
	return out
end

return M
