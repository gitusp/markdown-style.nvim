-- Draws the mermaid diagrams of .mmd and .md files as the renderers do, as plain text.
--
--   nvim -l tests/mermaid.lua [--width N] [--time] FILE...
--
-- A .mmd file is one diagram, a .md file holds one per mermaid block that the plugin finds. Each
-- diagram prints under its name and its size in cells, as its drawing or as `(source)` with the
-- reason when its renderer gives one. --width fits each diagram to N cells as the plugin fits it to
-- the window; without it, each draws as wide as its texts take. --time adds two draw times: the
-- first draw's, which for the first diagram of a kind also loads its renderer, and the least of 5
-- more.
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

local width, timed, files = nil, false, {}
local i = 1
while arg[i] do
	if arg[i] == "--width" then
		width, i = assert(tonumber(arg[i + 1]), "usage: --width N"), i + 1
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
		local lines, why, first, least
		for run = 0, timed and 5 or 0 do
			local start = vim.uv.hrtime()
			lines, why = mermaid.render(d.src, width)
			local ms = (vim.uv.hrtime() - start) / 1e6
			first, least = first or ms, run > 0 and math.min(least or ms, ms) or nil
		end
		local texts, wide = {}, nil
		for _, chunks in ipairs(lines or {}) do
			local text = {}
			for _, c in ipairs(chunks) do
				text[#text + 1] = c[1]
			end
			text = table.concat(text)
			local w = vim.api.nvim_strwidth(text)
			wide = wide or w
			if w ~= wide then
				error(("%s: a line of %d cells, the first of %d"):format(d.name, w, wide))
			end
			texts[#texts + 1] = text
		end
		local about = { lines and ("%d x %d"):format(wide, #lines) or "source" }
		if timed then
			about[2] = ("%.2f ms, then %.2f ms"):format(first, least)
		end
		say(("== %s (%s)"):format(d.name, table.concat(about, ", ")))
		if not lines then
			say(why and "(source) " .. why or "(source)")
		end
		for _, text in ipairs(texts) do
			say(text)
		end
	end
end
