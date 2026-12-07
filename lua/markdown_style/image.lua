-- The images of markdown buffers: where each `![](...)` ends, what it names, and the images of
-- image-preview.nvim that a buffer holds (design.md 画像).
local api = vim.api
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.ImageText An image as the text writes it, by the row where its syntax ends.
---@field dest string What it names, as its reader unescapes it: no `<>` or `\` of markdown.
---@field ask markdown_style.ImageAsk? The size that the source asks for. Nil for none.

---@class markdown_style.ImageAsk The size of an image that its source asks for (design.md 画像).
---@field width number? In CSS px, one point each.
---@field share number? A share of the window's text width. Never with width.
---@field height number? In CSS px.

---@class markdown_style.ImageRef An image that the text names.
---@field src string The absolute path, or the http or https URL.
---@field ask markdown_style.ImageAsk?
---@field img table? The image-preview.nvim image while the buffer holds it. Nil for a URL read
---while M.typing, until it ends: each char of a URL being typed names another URL.

---@class markdown_style.Images The images of a buffer that may hold them.
---@field rows table<integer, markdown_style.ImageRef[]> By the row where their syntax ends, in the
---order of the text.
---@field held table<string, table> The image-preview.nvim images the buffer holds, by src.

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

local inline_query ---@type vim.treesitter.Query?
local image_query ---@type vim.treesitter.Query?

-- The (inline) nodes on rows [first, last) of the tree.
---@return TSNode[]
local function inlines(root, buf, first, last)
	inline_query = inline_query or vim.treesitter.query.parse("markdown", "(inline) @inline")
	local nodes = {}
	for _, node in inline_query:iter_captures(root, buf, first, last) do
		nodes[#nodes + 1] = node
	end
	return nodes
end

-- The rows [sr, er] of an (inline) node. A node that ends at column 0 ends on the row before.
---@return integer, integer
local function rows_of(node)
	local sr, _, er, ec = node:range()
	if ec == 0 and er > sr then
		er = er - 1
	end
	return sr, er
end

-- Appends to found the images of an (inline) node, by the row where each ends. lines are the
-- buffer's rows from row `top`.
---@param found table<integer, markdown_style.ImageText[]>
local function read_inline(node, lines, top, found)
	local sr, sc, er, ec = node:range()
	local rows = vim.list_slice(lines, sr - top + 1, er - top + 1)
	if #rows == 0 then
		return
	end
	rows[#rows] = rows[#rows]:sub(1, ec)
	-- Blanks keep the columns of the rows.
	rows[1] = string.rep(" ", sc) .. rows[1]:sub(sc + 1)
	-- As nvim's injection does, the inline parser does not see the `> ` and the indent of the
	-- continuation rows.
	for child in node:iter_children() do
		if child:type() == "block_continuation" then
			local row, c1, row2, c2 = child:range()
			if row == row2 and c2 > c1 then
				local k = row - sr + 1
				rows[k] = rows[k]:sub(1, c1) .. string.rep(" ", c2 - c1) .. rows[k]:sub(c2 + 1)
			end
		end
	end
	local text = table.concat(rows, "\n")
	local parsed = vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]
	if not parsed then
		return
	end
	image_query = image_query or vim.treesitter.query.parse("markdown_inline", "(image) @image")
	for _, image in image_query:iter_captures(parsed:root(), text) do
		for child in image:iter_children() do
			if child:type() == "link_destination" then
				local _, _, row = image:range()
				local dest = vim.treesitter.get_node_text(child, text)
				dest = (dest:match("^<(.*)>$") or dest):gsub("\\(%p)", "%1")
				found[sr + row] = found[sr + row] or {}
				table.insert(found[sr + row], { dest = dest })
				break
			end
		end
	end
end

-- The images on rows [first, last) and the row above them, whose image can fit another room when
-- the row below changes (design.md 画像). The rows reach to whole (inline) nodes: the row where
-- an image ends can change with the row where it starts. Returns the rows [lo, hi) it read, and
-- their images by row. Only an (inline) node with `![` is parsed.
---@return integer lo, integer hi, table<integer, markdown_style.ImageText[]> found
function M.find(buf, first, last)
	local found = {}
	local parsed = tree.parse(buf)
	local lo, hi = math.max(first - 1, 0), math.min(last, api.nvim_buf_line_count(buf))
	if not parsed or lo >= hi then
		return lo, math.max(lo, hi), found
	end
	local root = parsed:root()
	-- A node that reaches out of the rows holds the first row or the last one.
	for _, row in ipairs({ lo, hi - 1 }) do
		for _, node in ipairs(inlines(root, buf, row, row + 1)) do
			local sr, er = rows_of(node)
			lo, hi = math.min(lo, sr), math.max(hi, er + 1)
		end
	end
	local lines = api.nvim_buf_get_lines(buf, lo, hi, false)
	local seen = {}
	for i, line in ipairs(lines) do
		if line:find("![", 1, true) then
			local row = lo + i - 1
			for _, node in ipairs(inlines(root, buf, row, row + 1)) do
				local sr = rows_of(node)
				if not seen[sr] then
					seen[sr] = true
					read_inline(node, lines, lo, found)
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
function M.resolve(dest, dir)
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

-- Whether the mode is one of typing: insert, Replace, or a command that <C-o> runs from them.
function M.typing(mode)
	return mode:find("^[iR]") ~= nil or mode:find("^ni") ~= nil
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
-- read while M.typing waits for M.hold_waiting, unless the buffer holds it already: typing on the
-- row below a shown URL image reads the image's row again. Returns the rows [lo, hi) read.
---@param imgs markdown_style.Images
---@return integer lo, integer hi
function M.read(buf, imgs, first, last)
	local lo, hi, found = M.find(buf, first, last)
	for row in pairs(imgs.rows) do
		if row >= lo and row < hi then
			imgs.rows[row] = nil
		end
	end
	-- A name with a scheme, as zipfile:// or scp://, has no directory for a relative path.
	local name = api.nvim_buf_get_name(buf)
	local dir = name == "" and vim.fn.getcwd() or name:sub(1, 1) == "/" and vim.fs.dirname(name) or nil
	local typing = M.typing(api.nvim_get_mode().mode)
	for row, texts in pairs(found) do
		local refs = {}
		for _, t in ipairs(texts) do
			local src, url = M.resolve(t.dest, dir)
			if src then
				local ref = { src = src, ask = t.ask }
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

-- The cells of a row's images as virt_lines, one image under another in the order of the text,
-- each in `width` × `height` cells at most. Nil when none of them is shown yet.
---@param refs markdown_style.ImageRef[]
---@return table[]?
function M.lines(refs, width, height)
	local ip = M.api()
	local out
	for _, ref in ipairs(refs) do
		local lines = ref.img and ip.lines(ref.img, width, height)
		if lines then
			out = out or {}
			vim.list_extend(out, lines)
		end
	end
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
