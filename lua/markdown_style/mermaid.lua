-- Reads the diagram of a mermaid block, and draws it with the renderer of its kind (design.md
-- mermaid).
local M = {}

-- The renderer of each kind of diagram, by the first word of its header: a module whose
-- draw(src, width) returns virt_lines no wider than width, or nil when the diagram shows as source.
local RENDERERS = {
	sequenceDiagram = "markdown_style.mermaid.sequence",
}

-- The statements of a diagram as the renderers take them: trimmed, with no front matter, and no
-- blank or `%%` line.
---@param lines string[] The rows between the block's fences.
---@return string[]
function M.source(lines)
	local i = 1
	while lines[i] and vim.trim(lines[i]) == "" do
		i = i + 1
	end
	if lines[i] and vim.trim(lines[i]) == "---" then
		repeat
			i = i + 1
		until not lines[i] or vim.trim(lines[i]) == "---"
		i = i + 1
	end
	local src = {}
	for k = i, #lines do
		local line = vim.trim(lines[k])
		if line ~= "" and not vim.startswith(line, "%%") then
			src[#src + 1] = line
		end
	end
	return src
end

-- The diagram drawn by the renderer of its kind, or nil.
---@param src string[]
---@return markdown_style.VirtLines?
function M.render(src, width)
	local module = RENDERERS[src[1] and src[1]:match("^[%w-]+") or ""]
	return module and require(module).draw(src, width)
end

return M
