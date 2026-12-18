-- Reads the diagram of a mermaid block, and draws it with the renderer of its kind, as narrow as
-- the window needs (design.md mermaid).
local screen = require("markdown_style.screen")
local wrap = require("markdown_style.mermaid.wrap").wrap

local M = {}

-- The renderer of each kind of diagram, by the first word of its header: a module of three steps.
-- prepare(src) reads the statements once, and returns the diagram, or for one that shows as source
-- nil, and why when it can tell. place(diagram, limit) lays the diagram out with each line of a text
-- wrapped at limit cells, and returns the drawing's width and the widest line of its texts. With no
-- limit, the texts take the width that the kind gives them. render(diagram, limit) returns that
-- drawing as rows of chunks, or nil and why when it cannot be drawn right. Placing again at another
-- limit leaves nothing that the next placement trips over.
local RENDERERS = {
	flowchart = "markdown_style.mermaid.flowchart",
	graph = "markdown_style.mermaid.flowchart",
	sequenceDiagram = "markdown_style.mermaid.sequence",
	stateDiagram = "markdown_style.mermaid.state",
	["stateDiagram-v2"] = "markdown_style.mermaid.state",
}

-- The statements of a diagram as the renderers take them, and the title in its front matter. The
-- statements come trimmed, with no front matter, and no blank or `%%` line.
---@param lines string[] The rows between the block's fences.
---@return string[], string?
function M.source(lines)
	local i, title = 1, nil
	while lines[i] and vim.trim(lines[i]) == "" do
		i = i + 1
	end
	if lines[i] and vim.trim(lines[i]) == "---" then
		i = i + 1
		while lines[i] and vim.trim(lines[i]) ~= "---" do
			local value = lines[i]:match("^%s*title:%s*(.-)%s*$")
			title = value and (value:match('^"(.*)"$') or value:match("^'(.*)'$") or value) or title
			i = i + 1
		end
		i = i + 1
	end
	local src = {}
	for k = i, #lines do
		local line = vim.trim(lines[k])
		if line ~= "" and not vim.startswith(line, "%%") then
			src[#src + 1] = line
		end
	end
	return src, title ~= "" and title or nil
end

-- The narrowest that texts wrap at to fit a diagram in the window. Narrower, a label breaks into
-- lines of a few letters.
local FLOOR = 6

---@param drawing markdown_style.Chunks[]
local function cells(drawing)
	local w = 0
	for _, chunk in ipairs(drawing[1]) do
		w = w + vim.api.nvim_strwidth(chunk[1])
	end
	return w
end

-- The limit to wrap texts at to fit a diagram in width cells, from the widths that place gives, or
-- nil for the texts as the kind draws them.
---@param place fun(limit: integer?): integer, integer
---@param width integer?
---@return integer?
local function fit(place, width)
	local wide, widest = place(nil)
	if not width or wide <= width or widest <= FLOOR then
		return nil
	end
	local narrow = place(FLOOR)
	if narrow > width then
		return FLOOR
	end
	-- A narrower limit draws a narrower diagram. The limit lo draws one that fits, and hi one that
	-- does not. The next limit to place is where the line through the two drawings' widths
	-- meets width, which is below hi, or the limit after lo. Every limit from the widest line of a
	-- drawing's texts up to the limit it was placed at draws the same, so a drawing that does not fit
	-- moves hi down to that line, or to the limit when a character wider than the limit makes the
	-- line wider.
	local lo, hi, wlo, whi = FLOOR, widest, narrow, wide
	while hi - lo > 1 do
		local mid = lo + math.max(1, math.floor((width - wlo) * (hi - lo) / (whi - wlo)))
		local w, longest = place(mid)
		if w <= width then
			lo, wlo = mid, w
		else
			hi, whi = math.min(longest, mid), w
		end
	end
	return lo
end

-- Each diagram as its renderer prepared it, by the renderer, what gives chars their cells
-- (screen.cells_key) and the statements, in two generations, with its drawings by the limit its
-- texts wrap at: a diagram drawn at two widths is read once, and drawn once for each limit that
-- fit finds.
---@type table<string, { diagram: table?, why: string?, drawn: table<integer|string, { lines: markdown_style.Chunks[]?, why: string? }> }>
local prepared, prepared_old, prepared_fresh, PREPARED = {}, {}, 0, 128

-- The diagram drawn by the renderer of its kind, to fit in width cells. When it does not fit with
-- its texts as the kind draws them, its texts wrap at the widest limit whose drawing fits. When no
-- limit down to FLOOR fits, it is the drawing at FLOOR, the narrowest, and the window cuts it. Nil,
-- with the reason when the renderer gives one, for a diagram that shows as source.
-- With kept, the diagram is read and drawn at each limit once while `prepared` keeps it, and the
-- caller must not change the rows.
---@param src string[]
---@param width integer?
---@param kept boolean
---@return markdown_style.Chunks[]?
---@return string?
local function render(src, width, kept)
	local module = RENDERERS[src[1] and src[1]:match("^[%w-]+") or ""]
	if not module then
		return nil
	end
	local kind = require(module)
	local found
	if kept then
		if prepared_fresh >= PREPARED then
			prepared, prepared_old, prepared_fresh = {}, prepared, 0
		end
		local key = table.concat({ module, screen.cells_key(), table.concat(src, "\n") }, "\n")
		found = prepared[key] or prepared_old[key]
		if not found then
			local diagram, why = kind.prepare(src)
			found, prepared_fresh = { diagram = diagram, why = why, drawn = {} }, prepared_fresh + 1
		end
		prepared[key] = found
	else
		local diagram, why = kind.prepare(src)
		found = { diagram = diagram, why = why, drawn = {} }
	end
	local diagram = found.diagram
	if not diagram then
		return nil, found.why
	end
	local limit = fit(function(l)
		return kind.place(diagram, l, width)
	end, width)
	local drawn = found.drawn[limit or ""]
	if not drawn then
		local lines, why = kind.render(diagram, limit)
		drawn = { lines = lines, why = why }
		found.drawn[limit or ""] = drawn
	end
	return drawn.lines, drawn.why
end

---@param src string[]
---@param width integer? Nil draws the texts as the kind draws them, however wide.
---@return markdown_style.Chunks[]?
---@return string?
function M.render(src, width)
	return render(src, width, false)
end

-- The rows between the block's fences, after the `> ` or the indent of the block quote or list
-- item that holds the block.
---@param span markdown_style.BlockSpan
---@return string[]
function M.rows(buf, span)
	local lines = vim.api.nvim_buf_get_lines(buf, span.first + 1, span.last, false)
	for i, line in ipairs(lines) do
		lines[i] = line:sub(span.cols[i + 1] + 1)
	end
	return lines
end

-- The title above the drawing, wrapped at width cells. Each row is centered over the part of the
-- drawing that the window shows, or over the title when that is wider.
---@param drawing markdown_style.Chunks[]
---@return markdown_style.Chunks[]
local function titled(drawing, title, width)
	local rows = wrap(title, width)
	local wide = math.min(cells(drawing), width)
	for _, row in ipairs(rows) do
		wide = math.max(wide, vim.api.nvim_strwidth(row))
	end
	local out = {}
	for i, row in ipairs(rows) do
		out[i] = { { string.rep(" ", math.floor((wide - vim.api.nvim_strwidth(row)) / 2)) .. row } }
	end
	return vim.list_extend(out, drawing)
end

-- The drawn diagrams, by what gives chars their cells, width, title and statements, in two
-- generations, as pipe_table keeps the glyphs of cells (design.md mermaid). false for one that shows
-- as source.
---@type table<string, markdown_style.Chunks[]|false>
local memo, old, fresh, MEMO = {}, {}, 0, 128

-- The block's diagram as rows of chunks, as narrow as width cells need, or nil when it shows as
-- source. The title of the front matter goes above it. The caller must not change the rows.
---@param lines string[] The rows between the block's fences.
---@param width integer The cells of the window's text area.
---@return markdown_style.Chunks[]?
function M.draw(lines, width)
	if fresh >= MEMO then
		memo, old, fresh = {}, memo, 0
	end
	local src, title = M.source(lines)
	local key = table.concat({ screen.cells_key(), width, title or "", table.concat(src, "\n") }, "\n")
	local found = memo[key]
	if found == nil then
		found = old[key]
		if found == nil then
			local drawing = render(src, width, true)
			found = drawing and (title and titled(drawing, title, width) or drawing) or false
			fresh = fresh + 1
		end
		memo[key] = found
	end
	return found or nil
end

return M
