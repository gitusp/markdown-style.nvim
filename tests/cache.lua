-- nvim -l tests/cache.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. package.path
local cache = require("markdown_style.cache")

-- Even when every lookup promotes a key, the two generations together retain at most twice the
-- count and byte limits. Read the live values through weak references, without touching the cache.
local function stress(count, bytes, limit)
	local c = cache.new(count, bytes)
	local live = setmetatable({}, { __mode = "v" })
	for i = 1, 100 do
		for j = 1, i - 1 do
			c:get(tostring(j))
		end
		local value = { i }
		c:put(tostring(i), value, 5)
		assert(c:get(tostring(i)) == value)
		live[i] = value
		collectgarbage("collect")
		assert(vim.tbl_count(live) <= limit)
	end
end

stress(3, 10000, 6)
stress(100, 12, 4)

-- A cached failure differs from a miss. Adding a drawing to a cached placement may put it over
-- budget. Drop that value, even if its previous version still fits.
local c = cache.new(2, 10)
c:put("x", false, 0)
c:put("y", 42, 8)
assert(c:get("x") == false)
c:put("oversized", true, 2)
assert(c:get("oversized") == nil and c:get("y") == 42)
c:put("y", 99, 10)
assert(c:get("y") == nil)
assert(c:get("x") == false)

-- Reuse a shape across edits to its edge and node labels without changing a previous drawing.
local mermaid = require("markdown_style.mermaid")
local function graph(label, edge)
	local lines = assert(mermaid.render({ "flowchart TD", "a[" .. label .. "] -->|" .. edge .. "| b" }, 60))
	local text = {}
	for _, line in ipairs(lines) do
		for _, chunk in ipairs(line) do
			text[#text + 1] = chunk[1]
		end
	end
	local shown = table.concat(text)
	assert(shown:find(label, 1, true) and shown:find(edge, 1, true))
	return lines
end

local first = graph("one", "foo")
local snapshot = vim.deepcopy(first)
graph("two", "bar")
graph("two", "foo")
assert(vim.deep_equal(first, snapshot))
assert(vim.deep_equal(graph("one", "foo"), snapshot))
