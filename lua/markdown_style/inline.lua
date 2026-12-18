-- Reads what nvim's treesitter highlighter applies to a row: the conceal and the highlight
-- captures (design.md conceal と見せる行, 表).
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
---@field conceal markdown_style.Hidden[]
---@field hl markdown_style.Capture[] In the order add found them. read sorts them as nvim stacks
---them, the highest last.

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

-- Adds to found, by row, the captures of tree on rows [first, last) of source, as nvim 0.13's
-- highlighter applies them (on_range_impl in treesitter/highlighter.lua): each capture of the
-- tree's highlights query at its range after directives such as #offset!, cut to each range of the
-- tree's region and to the row, as nvim cuts the conceal it adds for 'wrap' (_on_conceal). A
-- capture with conceal metadata, on the pattern or on the capture, conceals. One whose name does
-- not start with "_" highlights. No query of nvim's runtime has a `noconceal` capture, which nvim
-- shows even where another capture conceals: it reads as a highlight only.
---@param found table<integer, markdown_style.Captures>
---@param tree TSTree
---@param source integer|string
function M.add(found, tree, lang, source, first, last)
	local query = vim.treesitter.query.get(lang, "highlights")
	if not query then
		return
	end
	local regions = tree:included_ranges(true)
	for id, node, metadata in query:iter_captures(tree:root(), source, first, last) do
		local name = query.captures[id]
		local char = metadata.conceal or metadata[id] and metadata[id].conceal
		local priority = tonumber(metadata.priority or metadata[id] and metadata[id].priority)
			or vim.hl.priorities.treesitter
		if name == "nospell" then
			priority = priority + 1
		end
		local range = vim.treesitter.get_range(node, source, metadata[id])
		for row = math.max(range[1], first), math.min(range[4], last - 1) do
			for _, region in ipairs(regions) do
				local s, e = clip(range, region, row)
				if s then
					local f = found[row] or { conceal = {}, hl = {} }
					found[row] = f
					if char then
						f.conceal[#f.conceal + 1] = { s = s, e = e, char = char }
					end
					if not vim.startswith(name, "_") then
						f.hl[#f.hl + 1] = { s = s, e = e, hl = "@" .. name .. "." .. lang, priority = priority }
					end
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
	local by_row = {}
	local parser = vim.treesitter.get_string_parser(text, "markdown_inline")
	parser:parse(true)
	parser:for_each_tree(function(tree, ltree)
		M.add(by_row, tree, ltree:lang(), text, 0, 1)
	end)
	local found = by_row[0] or { conceal = {}, hl = {} }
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

return M
