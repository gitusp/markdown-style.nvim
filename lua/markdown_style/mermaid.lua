-- Reads the diagram of a mermaid block, and draws it with the renderer of its kind (design.md
-- mermaid).
local M = {}

-- The renderer of each kind of diagram, by the first word of its header: a module whose draw(src)
-- returns virt_lines as wide as the diagram takes, or nil when the diagram shows as source.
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

-- The diagram drawn by the renderer of its kind, or nil, with the reason when the renderer gives
-- one.
---@param src string[]
---@return markdown_style.VirtLines?
---@return string?
function M.render(src)
	local module = RENDERERS[src[1] and src[1]:match("^[%w-]+") or ""]
	if not module then
		return nil
	end
	return require(module).draw(src)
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

-- The title above the drawing, centered over the drawing, or over the title when that is wider.
---@param drawing markdown_style.VirtLines
---@return markdown_style.VirtLines
local function titled(drawing, title)
	local wide = 0
	for _, chunk in ipairs(drawing[1]) do
		wide = wide + vim.api.nvim_strwidth(chunk[1])
	end
	local pad = math.max(0, math.floor((wide - vim.api.nvim_strwidth(title)) / 2))
	return vim.list_extend({ { { string.rep(" ", pad) .. title } } }, drawing)
end

-- The drawn diagrams, by 'ambiwidth', title and statements, in two generations, as pipe_table keeps
-- the glyphs of cells (design.md mermaid). false for one that shows as source.
---@type table<string, markdown_style.VirtLines|false>
local memo, old, fresh, MEMO = {}, {}, 0, 128

-- The block's diagram as virt_lines, or nil when it shows as source. The title of the front matter
-- goes above it. The caller must not change the lines.
---@param lines string[] The rows between the block's fences.
---@return markdown_style.VirtLines?
function M.draw(lines)
	if fresh >= MEMO then
		memo, old, fresh = {}, memo, 0
	end
	local src, title = M.source(lines)
	local key = table.concat({ vim.o.ambiwidth, title or "", table.concat(src, "\n") }, "\n")
	local found = memo[key]
	if found == nil then
		found = old[key]
		if found == nil then
			local drawing = M.render(src)
			found = drawing and (title and titled(drawing, title) or drawing) or false
			fresh = fresh + 1
		end
		memo[key] = found
	end
	return found or nil
end

return M
