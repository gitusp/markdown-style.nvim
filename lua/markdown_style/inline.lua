-- Inline markdown for paragraphs, table cells and headings (design.md リンク, 画像, 表).
local cache = require("markdown_style.cache")
local image = require("markdown_style.image")
local link = require("markdown_style.link")
local tree = require("markdown_style.tree")

local M = {}

---@class markdown_style.Hidden A byte range on a row that nvim conceals.
---@field s integer
---@field e integer The byte after the range.
---@field char string The replacement char, or "" when nvim shows nothing.

---@class markdown_style.Capture A byte range on a row that nvim highlights.
---@field s integer
---@field e integer The byte after the range.
---@field hl string The group, named as nvim's highlighter names it: "@" .. capture .. "." .. lang.
---@field priority integer

---@class markdown_style.Captures
---@field links markdown_style.Link[]?
---@field conceal markdown_style.Hidden[]
---@field hl markdown_style.Capture[] In the order add found them. read sorts them as nvim stacks
---them, the highest last.
---@field lines boolean? Whether a capture hides the whole row, with conceal_lines metadata.

local function before(r1, c1, r2, c2)
	return r1 < r2 or (r1 == r2 and c1 < c2)
end

---@param range Range6
---@param region Range6
---@return integer?, integer? The bytes [s, e) of range inside region on `row`.
local function clip(range, region, row)
	local sr, sc, er, ec = range[1], range[2], range[4], range[5]
	if before(sr, sc, region[1], region[2]) then
		sr, sc = region[1], region[2]
	end
	if before(region[4], region[5], er, ec) then
		er, ec = region[4], region[5]
	end
	if row < sr or row > er then
		return nil
	end
	local s, e = sr < row and 0 or sc, er > row and math.huge or ec
	if s < e then
		return s, e
	end
end

-- Adds to found the captures of tree on `row` of source, as nvim 0.12.7's highlighter applies
-- them: each capture of the tree's highlights query at its range after directives such as
-- #offset!, cut to the tree's region. A capture with conceal metadata conceals, and one with
-- conceal_lines metadata hides the row. A capture whose name does not start with "_" highlights.
---@param found markdown_style.Captures
---@param tree TSTree
---@param source integer|string
function M.add(found, tree, lang, source, row)
	local query = vim.treesitter.query.get(lang, "highlights")
	if not query then
		return
	end
	local regions = tree:included_ranges(true)
	for id, node, metadata in query:iter_captures(tree:root(), source, row, row + 1) do
		local name = query.captures[id]
		local char = metadata.conceal or metadata[id] and metadata[id].conceal
		local lines = metadata.conceal_lines or metadata[id] and metadata[id].conceal_lines
		local priority = tonumber(metadata.priority or metadata[id] and metadata[id].priority)
			or vim.hl.priorities.treesitter
		if name == "nospell" then
			priority = priority + 1
		end
		local range = vim.treesitter.get_range(node, source, metadata[id])
		for _, region in ipairs(regions) do
			local s, e = clip(range, region, row)
			if s then
				if char then
					found.conceal[#found.conceal + 1] = { s = s, e = e, char = char }
				end
				found.lines = found.lines or lines ~= nil
				if not vim.startswith(name, "_") then
					local hl = "@" .. name .. "." .. lang
					found.hl[#found.hl + 1] = { s = s, e = e, hl = hl, priority = priority }
				end
			end
		end
	end
end

-- The captures of inline markdown text, parsed alone. nvim injects markdown_inline over each
-- heading text and each table cell alone, so a parser of that text gives the trees nvim's
-- highlighter has.
---@return markdown_style.Captures
function M.read(text)
	local parser = vim.treesitter.get_string_parser(text, "markdown_inline")
	local root = parser:parse(true)[1]:root()
	local found = { conceal = {}, hl = {}, links = link.read(text, root) }
	parser:for_each_tree(function(tree, ltree)
		M.add(found, tree, ltree:lang(), text, 0)
	end)
	local order = {}
	for i, c in ipairs(found.hl) do
		order[c] = i
	end
	table.sort(found.hl, function(a, b)
		if a.priority ~= b.priority then
			return a.priority < b.priority
		end
		return order[a] < order[b]
	end)
	return found
end

local function parse(text)
	return vim.treesitter.get_string_parser(text, "markdown_inline"):parse()[1]:root()
end

local function add(rows, row, item)
	rows[row] = rows[row] or {}
	table.insert(rows[row], item)
end

-- Appends to found the images in the cells of a table row: nvim injects markdown_inline into each
-- cell alone, and the drawn table reads each cell's text alone (design.md 表).
---@param span markdown_style.BlockSpan
---@param found table<integer, markdown_style.ImageText[]>
local function read_row(span, row, line, found)
	local col = span.cols[row - span.first + 1]
	local cells, starts = tree.cells(line:sub(col + 1))
	for c, cell in ipairs(cells) do
		for _, img in ipairs(image.may_hold(cell) and image.read_text(cell, parse(cell)) or {}) do
			local r = img.range
			local tag = cell:sub(r[2] + 1, r[2] + 1) == "<"
			img.cell = { col = c, tag = tag and { r[2], r[4] } or nil }
			img.range = { row, col + starts[c] + r[2], row, col + starts[c] + r[4] }
			add(found, row, img)
		end
	end
end

-- A fence can hide and reveal the same paragraphs in one keystroke. Their
-- link offsets depend only on the paragraph text, including its leading spaces.
local paragraphs = cache.new(1024, 1024 * 1024)

local function paragraph(node, lines, top, links, images)
	local text = tree.text_of(node, lines, top)
	local sr = node:start()
	local root = images and image.may_hold(text) and parse(text)
	if node:parent():type() ~= "atx_heading" then
		local found = paragraphs:get(text)
		if not found then
			found = link.read(text, root or parse(text))
			paragraphs:put(text, found, 64 + 256 * #found)
		end
		for _, l in ipairs(found) do
			add(links, sr + l.row, l)
		end
	end
	if root then
		for _, img in ipairs(image.read_text(text, root)) do
			local r = img.range
			r[1], r[3] = sr + r[1], sr + r[3]
			add(images, r[3], img)
		end
	end
end

-- Parse each candidate paragraph once, even if it has both links and images.
-- Table cells use exactly the same spans as the view.
---@param change markdown_style.Found
function M.scan(buf, root, lines, change)
	local links, images = {}, change.image_first and {} or nil
	local first = change.image_first or change.first
	local span
	local i = 1
	while i <= #lines do
		local line, row = lines[i], first + i - 1
		local col = link.mark(line)
		local img = images and image.may_hold(line)
		local node = col and root:named_descendant_for_range(row, col - 1, row, col - 1)
		if img and (not node or node:type() ~= "inline") and not (span and row <= span.last) then
			node = tree.node_on(root, buf, row)
		end
		if node and node:type() == "inline" then
			if img or node:parent():type() ~= "atx_heading" then
				paragraph(node, lines, first, links, images)
			end
			local _, last = tree.rows_of(node)
			i = last - first + 1
		elseif node and node:type() == "html_block" then
			local _, last = tree.rows_of(node)
			if images then
				for j = i, last - first + 1 do
					if image.may_hold(lines[j]) then
						image.read_block(node, lines, first, images)
						break
					end
				end
			end
			i = last - first + 1
		elseif img then
			if not span or row > span.last then
				span = nil
				for _, b in pairs(change.blocks) do
					if b.kind == "table" and b.first <= row and row <= b.last then
						span = b
						break
					end
				end
			end
			if span then
				read_row(span, row, line, images)
			end
		end
		i = i + 1
	end
	return links, images
end

return M
