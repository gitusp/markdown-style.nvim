-- Reads the diagram of a mermaid block, and draws it with the renderer of its kind (design.md
-- mermaid).
local M = {}

-- The renderer of each kind of diagram, by the first word of its header: a module whose
-- draw(src, width) returns virt_lines no wider than width, or nil when the diagram shows as source.
local RENDERERS = {
	sequenceDiagram = "markdown_style.mermaid.sequence",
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

-- The diagram drawn by the renderer of its kind, or nil.
---@param src string[]
---@return markdown_style.VirtLines?
function M.render(src, width)
	local module = RENDERERS[src[1] and src[1]:match("^[%w-]+") or ""]
	return module and require(module).draw(src, width)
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

-- The title above the drawing. A title wider than `width` wraps at char boundaries, as a table's
-- cell does. Each of its rows is centered over the drawing, or over the title's widest row when
-- that is wider.
---@param drawing markdown_style.VirtLines
---@return markdown_style.VirtLines
local function titled(drawing, title, width)
	local wide = 0
	for _, chunk in ipairs(drawing[1]) do
		wide = wide + vim.api.nvim_strwidth(chunk[1])
	end
	local rows, row = {}, { text = "", w = 0 }
	for _, ch in ipairs(vim.fn.split(title, [[\zs]])) do
		local w = vim.api.nvim_strwidth(ch)
		if row.w + w > width and row.w > 0 then
			rows[#rows + 1], row = row, { text = "", w = 0 }
		end
		-- The spaces at a break go.
		if row.w > 0 or ch ~= " " then
			row.text, row.w = row.text .. ch, row.w + w
		end
	end
	rows[#rows + 1] = row
	for _, r in ipairs(rows) do
		r.text = r.text:gsub(" +$", "")
		r.w = vim.api.nvim_strwidth(r.text)
		wide = math.max(wide, r.w)
	end
	local lines = {}
	for i, r in ipairs(rows) do
		lines[i] = { { string.rep(" ", math.floor((wide - r.w) / 2)) .. r.text } }
	end
	return vim.list_extend(lines, drawing)
end

-- The drawn diagrams, by 'ambiwidth', width, title and statements, in two generations, as
-- pipe_table keeps the glyphs of cells (design.md mermaid). false for one that shows as source.
---@type table<string, markdown_style.VirtLines|false>
local memo, old, fresh, MEMO = {}, {}, 0, 128

-- The block's diagram as virt_lines that take at most `width` cells, or nil when it shows as
-- source. The title of the front matter goes above it. The caller must not change the lines.
---@param lines string[] The rows between the block's fences.
---@return markdown_style.VirtLines?
function M.draw(lines, width)
	if fresh >= MEMO then
		memo, old, fresh = {}, memo, 0
	end
	local src, title = M.source(lines)
	local key = table.concat({ vim.o.ambiwidth, width, title or "", table.concat(src, "\n") }, "\n")
	local found = memo[key]
	if found == nil then
		found = old[key]
		if found == nil then
			local drawing = M.render(src, width)
			found = drawing and (title and titled(drawing, title, width) or drawing) or false
			fresh = fresh + 1
		end
		memo[key] = found
	end
	return found or nil
end

return M
