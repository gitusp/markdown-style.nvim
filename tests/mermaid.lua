-- Draws the mermaid diagrams of .mmd and .md files as the renderers do, as plain text.
--
--   nvim -l tests/mermaid.lua [--width N] [--time] FILE...
--
-- A .mmd file is one diagram, a .md file holds one per ```mermaid block. Each diagram prints under
-- its name, as its drawing or as `(source)` when its renderer returns nil.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. package.path

local renderers = {
	sequenceDiagram = "markdown_style.mermaid.sequence",
}

-- The statements as the plugin hands them to a renderer: no front matter, no blank or %% lines,
-- each line trimmed.
local function statements(lines)
	local found, i = {}, 1
	while lines[i] and vim.trim(lines[i]) == "" do
		i = i + 1
	end
	if lines[i] and vim.trim(lines[i]) == "---" then
		repeat
			i = i + 1
		until not lines[i] or vim.trim(lines[i]) == "---"
		i = i + 1
	end
	for k = i, #lines do
		local line = vim.trim(lines[k])
		if line ~= "" and not vim.startswith(line, "%%") then
			found[#found + 1] = line
		end
	end
	return found
end

local function diagrams(path)
	local lines = vim.fn.readfile(path)
	local name = vim.fn.fnamemodify(path, ":t")
	if not path:match("%.md$") then
		return { { name = name, src = statements(lines) } }
	end
	local found, block, fence = {}, nil, nil
	for n, line in ipairs(lines) do
		if block then
			if vim.trim(line) == fence then
				found[#found + 1] = { name = name .. ":" .. block.from, src = statements(block.lines) }
				block = nil
			else
				block.lines[#block.lines + 1] = line
			end
		else
			local f = line:match("^%s*(```+)%s*mermaid%s*$") or line:match("^%s*(~~~+)%s*mermaid%s*$")
			if f then
				block, fence = { from = n, lines = {} }, f
			end
		end
	end
	return found
end

local width, timed, files = 80, false, {}
local i = 1
while arg[i] do
	if arg[i] == "--width" then
		width, i = tonumber(arg[i + 1]), i + 1
	elseif arg[i] == "--time" then
		timed = true
	else
		files[#files + 1] = arg[i]
	end
	i = i + 1
end

-- print writes to stderr under nvim -l.
local function say(line)
	io.stdout:write(line, "\n")
end

for _, path in ipairs(files) do
	for _, d in ipairs(diagrams(path)) do
		local module = renderers[(d.src[1] or ""):match("^[%w-]+")]
		local draw = module and require(module).draw
		local start = vim.uv.hrtime()
		local lines = draw and draw(d.src, width)
		local ms = (vim.uv.hrtime() - start) / 1e6
		say(("== %s%s"):format(d.name, timed and (" (%.2f ms)"):format(ms) or ""))
		if not lines then
			say("(source)")
		end
		local first
		for _, chunks in ipairs(lines or {}) do
			local text = {}
			for _, c in ipairs(chunks) do
				text[#text + 1] = c[1]
			end
			text = table.concat(text)
			local w = vim.api.nvim_strwidth(text)
			first = first or w
			if w > width or w ~= first then
				error(("%s: a line of %d cells, the first of %d, width %d"):format(d.name, w, first, width))
			end
			say(text)
		end
	end
end
