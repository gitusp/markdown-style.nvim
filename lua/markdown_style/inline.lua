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
	local found = { conceal = {}, hl = {} }
	local parser = vim.treesitter.get_string_parser(text, "markdown_inline")
	parser:parse(true)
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

return M
