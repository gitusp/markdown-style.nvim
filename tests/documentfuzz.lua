-- nvim -l tests/documentfuzz.lua [number of seeds] [first seed]
-- Compare each batch of one to four edits with a full read of the resulting text.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. package.path

-- No GUI or I/O. Only the current references should survive a batch.
package.loaded.image_preview = {
	api = 1,
	hold = function(src) return src end,
	release = function() end,
	loaded = function() return false end,
}
local api = vim.api
local document = require("markdown_style.document")
local buf = api.nvim_get_current_buf()
local fragments = {
	"a", "![a](a.png)", "> ![a](x.png)", "[foo](bar)", "> abc", "# hey", "## [a](x)", "---", "---",
	"![](", "a.png)", "| a | b |", "|---|---|", "| | ![a](t.png) |", "- <img", 'src="a.png">',
	'<img src="a.png">', "<div>", "</div>", "```", "```mermaid", "A-->B", "flowchart LR",
	"", "", "", "abc", "xxx", "![foo", "xy](x.png)",
}

local function fragment()
	return fragments[math.random(#fragments)]
end

local function fresh()
	local doc = document.new(buf)
	doc:sync_images()
	doc:read()
	return doc
end

local doc
api.nvim_buf_attach(buf, false, {
	on_lines = function(_, _, _, first, last_old, last_new)
		if doc then
			doc:change(first, last_old, last_new)
		end
	end,
})

local seeds, first = tonumber(arg[1]) or 400, tonumber(arg[2]) or 1
for seed = first, first + seeds - 1 do
	math.randomseed(seed)
	local text = {
		"# Hi", "", "![a](a.png)", "> foo", "", "| a | b |", "|---|---|", "| | ![a](t.png) |",
		"", "# hey", "", "```mermaid", "flowchart LR", "a-->b", "```", "", "![foo", "xy](x.png)", "[x](y)", "",
	}
	for _ = 1, 10 do
		text[#text + 1] = fragment()
	end
	doc = nil
	api.nvim_buf_set_lines(buf, 0, -1, false, text)
	doc = fresh()
	for step = 1, 100 do
		for _ = 1, math.random(4) do
			local n = api.nvim_buf_line_count(buf)
			local row, kind = math.random(n), math.random(4)
			local last = kind == 1 and row - 1 or kind == 2 and math.min(row + 1, n) or row
			api.nvim_buf_set_lines(buf, row - 1, last, false, kind == 3 and {} or { fragment() })
		end
		doc:read()
		local want = fresh()
		for _, key in ipairs({ "heads", "blocks", "links", "images" }) do
			if not vim.deep_equal(doc[key], want[key]) then
				error(("seed %d, step %d, %s: %s, expected %s"):format(
					seed, step, key, vim.inspect(doc[key]), vim.inspect(want[key])
				))
			end
		end
	end
end
print(("%d batches matched a full read"):format(seeds * 100))
