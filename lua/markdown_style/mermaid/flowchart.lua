-- Reads the source of a mermaid `flowchart` or `graph` into a Graph, and draws it.
local graph = require("markdown_style.mermaid.graph")

local M = {}

local DIRS = { TB = "TB", TD = "TB", BT = "BT", LR = "LR", RL = "RL" }

-- The brackets of a node's text, the longer opener first, and the shape they draw as. The slanted
-- and the flag shapes draw as a rectangle.
local SHAPES = {
	{ "(((", { ")))" }, "round" },
	{ "((", { "))" }, "round" },
	{ "([", { "])" }, "round" },
	{ "[(", { ")]" }, "round" },
	{ "[[", { "]]" }, "round" },
	{ "[/", { "/]", "\\]" }, "rect" },
	{ "[\\", { "\\]", "/]" }, "rect" },
	{ "{{", { "}}" }, "decision" },
	{ "(", { ")" }, "round" },
	{ "[", { "]" }, "rect" },
	{ "{", { "}" }, "decision" },
	{ ">", { "]" }, "rect" },
}

local ENTITIES = { quot = '"', amp = "&", lt = "<", gt = ">", nbsp = " " }

local STYLING = { classDef = true, class = true, style = true, linkStyle = true, click = true }

-- The lines of a label, or nil for markup that would show as its source: a tag other than <br>, a
-- markdown string, an entity it does not know.
---@param raw string
---@return string[]?
local function text(raw)
	local s = vim.trim(raw)
	if s:sub(1, 1) == '"' and s:sub(-1) == '"' and #s > 1 then
		s = s:sub(2, -2)
	end
	if s:sub(1, 1) == "`" or s:find('"', 1, true) then
		return nil
	end
	s = s:gsub("<[bB][rR]%s*/?>", "\n")
	if s:find("</?%a[^>]*>") then
		return nil
	end
	local known = true
	s = s:gsub("#(%w+);", function(name)
		local ch = ENTITIES[name] or name:match("^%d+$") and vim.fn.nr2char(tonumber(name))
		known = known and ch ~= nil
		return ch or ""
	end)
	if not known then
		return nil
	end
	local lines = {}
	for _, line in ipairs(vim.split(s, "\n")) do
		lines[#lines + 1] = vim.trim(line)
	end
	return lines
end

-- Splits a source line at the `;` outside quotes and brackets.
---@return string[]
local function statements(line)
	local out, depth, quoted, from = {}, 0, false, 1
	for i = 1, #line do
		local c = line:sub(i, i)
		if c == '"' then
			quoted = not quoted
		elseif not quoted then
			if c == "[" or c == "(" or c == "{" then
				depth = depth + 1
			elseif c == "]" or c == ")" or c == "}" then
				depth = math.max(depth - 1, 0)
			elseif c == ";" and depth == 0 then
				out[#out + 1] = vim.trim(line:sub(from, i - 1))
				from = i + 1
			end
		end
	end
	out[#out + 1] = vim.trim(line:sub(from))
	return out
end

-- Mermaid's lexer takes the blanks around a link into it, newlines too: a link that starts or ends
-- a line joins it to the line before or after.
local STARTS, ENDS = {}, {}
for i, link in ipairs({ "<?%-%-+>?", "<?==+>?", "<?%-?%.+%->?", "<?%-%.", "~~~+" }) do
	STARTS[i], ENDS[i] = "^" .. link, link .. "$"
end

local function matches(line, patterns)
	for _, pattern in ipairs(patterns) do
		if line:find(pattern) then
			return true
		end
	end
	return false
end

---@class markdown_style.FlowState
---@field graph markdown_style.Graph
---@field nodes table<string, markdown_style.GraphNode>
---@field open { index: integer, seen: string[] }[] The subgraphs the statement is in, the
---innermost last.
---@field auto integer

---@param st markdown_style.FlowState
---@param label string[]?
local function declare(st, id, label, shape)
	local node = st.nodes[id]
	if not node then
		node = { id = id, label = { id }, shape = "rect" }
		st.nodes[id] = node
		table.insert(st.graph.nodes, node)
	end
	if label then
		node.label, node.shape = label, shape
	end
	local inner = st.open[#st.open]
	if inner then
		table.insert(inner.seen, id)
	end
end

local function idchar(s, i)
	local b = s:byte(i)
	return b and (b >= 128 or b == 95 or (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122))
end

-- Reads `A`, `A[text]`, `A & B --> C -->|label| D` and the like. False for what it does not know.
---@param st markdown_style.FlowState
---@param s string
---@return boolean
local function chain(st, s)
	local i = 1
	local function blank()
		i = s:find("%S", i) or #s + 1
	end

	local function node()
		local from = i
		while idchar(s, i) or ((s:sub(i, i) == "-" or s:sub(i, i) == ".") and i > from and idchar(s, i + 1)) do
			i = i + 1
		end
		if i == from then
			return nil
		end
		local id, label, shape = s:sub(from, i - 1), nil, nil
		for _, def in ipairs(SHAPES) do
			if s:sub(i, i + #def[1] - 1) == def[1] then
				local at, stop, close = i + #def[1], nil, nil
				local quote = s:match('^%s*()"', at)
				local search = quote and s:find('"', quote + 1, true)
				if quote and not search then
					return nil
				end
				for _, closer in ipairs(def[2]) do
					local a = s:find(closer, search or at, true)
					if a and (not stop or a < stop) then
						stop, close = a, closer
					end
				end
				if not stop then
					return nil
				end
				label, shape = text(s:sub(at, stop - 1)), def[3]
				if not label then
					return nil
				end
				i = stop + #close
				break
			end
		end
		local class = s:match("^:::[%w_-]+()", i)
		i = class or i
		declare(st, id, label, shape)
		return id
	end

	local function nodes()
		local ids = {}
		repeat
			blank()
			local id = node()
			if not id then
				return nil
			end
			ids[#ids + 1] = id
			blank()
			local more = s:sub(i, i) == "&"
			if more then
				i = i + 1
			end
		until not more
		return ids
	end

	---@return { line: string?, head: boolean, tail: boolean, length: integer, label: string? }?
	local function link()
		local tail = s:sub(i, i) == "<"
		if tail then
			i = i + 1
		end
		local c, line, head, length, label = s:sub(i, i), nil, false, 1, nil
		if (c == "-" or c == "=") and s:sub(i + 1, i + 1) == c then
			line = c == "-" and "solid" or "thick"
			local run = s:match("^" .. (c == "-" and "%-+" or "=+"), i)
			i = i + #run
			if s:sub(i, i) == ">" then
				head, length, i = true, #run - 1, i + 1
			elseif #run >= 3 then
				length = #run - 2
			else
				local a, b = s:find(c == "-" and "%-%-+>?" or "==+>?", i)
				if not a or s:sub(i, i):find("[xo]") then
					return nil
				end
				label, head, length = s:sub(i, a - 1), s:sub(b, b) == ">", b - a - 1
				if not head and b - a < 2 then
					return nil
				end
				i = b + 1
			end
		elseif c == "-" or c == "." then
			line = "dotted"
			local a, b, dots, arrow = s:find("^%-?(%.+)%-(>?)", i)
			if not a and s:sub(i, i + 1) == "-." then
				local from = i + 2
				a, b, dots, arrow = s:find("(%.+)%-(>?)", from)
				label = a and s:sub(from, a - 1)
			end
			if not a then
				return nil
			end
			head, length, i = arrow == ">", #dots, b + 1
		elseif s:match("^~~~+", i) then
			local run = s:match("^~+", i)
			length, i = #run - 2, i + #run
		else
			return nil
		end
		-- `--x` and `--o` end an edge with a cross or a circle, which are not drawn.
		if (not head and s:sub(i, i):find("[xo]")) or (tail and not head) then
			return nil
		end
		blank()
		if s:sub(i, i) == "|" then
			local close = s:find("|", i + 1, true)
			if not close or label then
				return nil
			end
			label, i = s:sub(i + 1, close - 1), close + 1
		end
		local lines = label and text(label)
		if label and not lines then
			return nil
		end
		label = lines and table.concat(lines, "\n")
		return { line = line, head = head, tail = tail, length = length, label = label ~= "" and label or nil }
	end

	local from = nodes()
	while from and i <= #s do
		local edge = link()
		local to = edge and nodes()
		if not to then
			return false
		end
		-- `~~~` joins nodes by a link that is not drawn.
		if edge.line then
			for _, a in ipairs(from) do
				for _, b in ipairs(to) do
					table.insert(st.graph.edges, {
						from = a,
						to = b,
						label = edge.label,
						line = edge.line,
						head = edge.head,
						tail = edge.tail,
						length = edge.length,
					})
				end
			end
		end
		from = to
	end
	return from ~= nil
end

-- The graph of a flowchart, or nil for a source that is not one or that holds a statement this
-- does not read in full.
---@param src string[] The statement lines, the header first.
---@return markdown_style.Graph?
function M.parse(src)
	---@type markdown_style.FlowState
	local st = { graph = { direction = "TB", nodes = {}, edges = {}, groups = {} }, nodes = {}, open = {}, auto = 0 }
	local g, header = st.graph, false
	local lines = {}
	for i, line in ipairs(src) do
		if i > 2 and (matches(line, STARTS) or matches(lines[#lines], ENDS)) then
			lines[#lines] = lines[#lines] .. " " .. line
		else
			lines[#lines + 1] = line
		end
	end
	for _, line in ipairs(lines) do
		for _, s in ipairs(statements(line)) do
			local word, rest = s:match("^(%S+)%s*(.-)$")
			if not header then
				local dir = DIRS[rest == "" and "TB" or rest]
				if (word ~= "flowchart" and word ~= "graph") or not dir then
					return nil, s
				end
				g.direction, header = dir, true
			elseif not word or (STYLING[word] and rest:find("^[^%-=.<~&]")) or s:find("^acc%a+%s*:") then
				-- These set colors, links and texts for screen readers only. A node may still
				-- have the name of one: `style --> B`.
			elseif word == "subgraph" then
				local id, title = rest:match("^([^%s%[]+)%s*%[(.*)%]$")
				if not id then
					title = rest
					id = not rest:find("[%s\"]") and rest ~= "" and rest
				end
				local label = text((title or ""):gsub("<[bB][rR]%s*/?>", " "))
				if not label then
					return nil, s
				end
				st.auto = st.auto + 1
				local inner = st.open[#st.open]
				table.insert(g.groups, {
					id = id or ("\0subgraph" .. st.auto),
					label = label[1],
					parent = inner and inner.index,
				})
				table.insert(st.open, { index = #g.groups, seen = {} })
			elseif s == "end" then
				-- A subgraph takes the nodes its lines name that no subgraph closed before it took.
				local closed = table.remove(st.open)
				if not closed then
					return nil, s
				end
				for _, id in ipairs(closed.seen) do
					st.nodes[id].group = st.nodes[id].group or closed.index
				end
			elseif word == "direction" then
				local inner = st.open[#st.open]
				if not inner or not DIRS[rest] then
					return nil, s
				end
				g.groups[inner.index].direction = DIRS[rest]
			elseif not chain(st, s) then
				return nil, s
			end
		end
	end
	if not header or st.open[1] then
		return nil
	end
	-- A name that is a subgraph's is the subgraph, also where a line used it as a node.
	local groups = {}
	for _, group in ipairs(g.groups) do
		groups[group.id] = true
	end
	for i = #g.nodes, 1, -1 do
		if groups[g.nodes[i].id] then
			table.remove(g.nodes, i)
		end
	end
	return g
end

-- The flowchart read and prepared to place, or nil and why when it must show as source.
---@param src string[]
---@return markdown_style.GraphDiagram?
---@return string?
function M.prepare(src)
	local parsed, why = M.parse(src)
	if not parsed then
		return nil, why
	end
	return graph.prepare(parsed)
end

M.place, M.render = graph.place, graph.render

return M
