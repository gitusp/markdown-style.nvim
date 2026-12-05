-- Draws the mermaid diagrams of .mmd and .md files as the renderers do, as plain text.
--
--   nvim -l tests/mermaid.lua [--width N] [--time] FILE...
--
-- A .mmd file is one diagram, a .md file holds one per mermaid block that the plugin finds. Each
-- diagram prints under its name, as its drawing or as `(source)` when its renderer returns nil.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. package.path

local mermaid = require("markdown_style.mermaid")
local tree = require("markdown_style.tree")

local function diagrams(path)
	local lines = vim.fn.readfile(path)
	local name = vim.fn.fnamemodify(path, ":t")
	if not path:match("%.md$") then
		return { { name = name, src = mermaid.source(lines) } }
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	local found = {}
	for _, span in pairs(tree.scan(buf, 0, #lines).blocks) do
		if span.kind == "mermaid" then
			local d = { first = span.first, name = name .. ":" .. span.first + 1 }
			d.src = mermaid.source(mermaid.rows(buf, span))
			found[#found + 1] = d
		end
	end
	table.sort(found, function(a, b)
		return a.first < b.first
	end)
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
		local start = vim.uv.hrtime()
		local lines = mermaid.render(d.src, width)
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
