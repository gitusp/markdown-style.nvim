-- Reads the source of a mermaid `stateDiagram` or `stateDiagram-v2` into a Graph, and draws it.
local graph = require("markdown_style.mermaid.graph")

local M = {}

local DIRS = { TB = "TB", TD = "TB", BT = "BT", LR = "LR", RL = "RL" }

local STYLING = { classDef = true, class = true, style = true }

---@return string[]
local function lines(raw)
	local out = {}
	for _, line in ipairs(vim.split((raw:gsub("<[bB][rR]%s*/?>", "\n")), "\n")) do
		out[#out + 1] = vim.trim(line)
	end
	return out
end

---@class markdown_style.StateScope The diagram, or a composite state whose `{` is open.
---@field group integer? The composite state's group.
---@field start string? The id of its `[*]` that transitions leave.
---@field stop string? The id of its `[*]` that transitions reach.

-- The graph of a state diagram, or nil for a source that is not one or that holds a statement
-- this does not read in full: a fork, a join, a choice, a note, a `--` of concurrent regions.
---@param src string[] The statement lines, the header first.
---@return markdown_style.Graph?
function M.parse(src)
	if src[1] ~= "stateDiagram" and src[1] ~= "stateDiagram-v2" then
		return nil
	end
	---@type markdown_style.Graph
	local g = { direction = "TB", nodes = {}, edges = {}, groups = {} }
	---@type table<string, markdown_style.GraphNode>
	local nodes = {}
	---@type table<string, integer>
	local groups = {}
	---@type table<string, string[]> The texts of `id : text` lines.
	local described = {}
	---@type markdown_style.StateScope[]
	local scopes = { {} }

	local function valid(id)
		return id:find("^[%w_\128-\255][%w_%-%.\128-\255]*$") ~= nil
	end

	-- A state belongs to the scope that names it first.
	local function state(id)
		if not nodes[id] then
			nodes[id] = { id = id, label = { id }, shape = "round", group = scopes[#scopes].group }
			table.insert(g.nodes, nodes[id])
		end
		return nodes[id]
	end

	-- The id of the state an end of a transition names. `[*]` is the scope's start when the
	-- transition leaves it, and the scope's end when the transition reaches it.
	local function endpoint(name, leaves)
		local id = name:gsub(":::[%w_-]+$", "")
		if id == "[*]" then
			local scope, key = scopes[#scopes], leaves and "start" or "stop"
			if not scope[key] then
				scope[key] = ("\0%s%d"):format(key, #scopes > 1 and scope.group or 0)
				local shape = leaves and "start" or "end"
				nodes[scope[key]] = { id = scope[key], label = {}, shape = shape, group = scope.group }
				table.insert(g.nodes, nodes[scope[key]])
			end
			return scope[key]
		elseif valid(id) then
			state(id)
			return id
		end
	end

	for i = 2, #src do
		local s = src[i]
		local word, rest = s:match("^(%S+)%s*(.-)$")
		local from, to = s:match("^(.-)%s*%-%->%s*(.-)$")
		if from then
			-- The target, then a class it may carry, then the label after a colon.
			local target, after = to:match("^(%[%*%])(.*)$")
			if not target then
				target, after = to:match("^([^%s:]+)(.*)$")
			end
			after = (after or ""):gsub("^:::[%w_-]+", "")
			local label = after:match("^%s*:%s*(.*)$")
			local a, b = endpoint(from, true), target and endpoint(target, false)
			if not a or not b or (not label and after:find("%S")) then
				return nil, s
			end
			label = label and table.concat(lines(label), "\n")
			table.insert(g.edges, {
				from = a,
				to = b,
				label = label ~= "" and label or nil,
				line = "solid",
				head = true,
				tail = false,
			})
		elseif word == "direction" then
			local scope = scopes[#scopes]
			if not DIRS[rest] then
				return nil, s
			elseif scope.group then
				g.groups[scope.group].direction = DIRS[rest]
			else
				g.direction = DIRS[rest]
			end
		elseif word == "state" then
			local opens = rest:sub(-1) == "{"
			local decl = opens and vim.trim(rest:sub(1, -2)) or rest
			local desc, id = decl:match('^"(.*)"%s+as%s+(%S+)$')
			id = id or decl
			if not valid(id) then
				return nil, s
			end
			local node = state(id)
			if desc then
				node.label = lines(desc)
			end
			if opens then
				if groups[id] then
					return nil, s
				end
				table.insert(g.groups, { id = id, label = id, parent = scopes[#scopes].group })
				groups[id] = #g.groups
				table.insert(scopes, { group = #g.groups })
			end
		elseif s == "}" then
			if #scopes == 1 then
				return nil, s
			end
			table.remove(scopes)
		elseif STYLING[word] or s == "hide empty description" or s:find("^acc%a+%s*:") then
			-- These set colors and texts for screen readers only.
		else
			local id, desc = s:match("^([^%s:]+)%s*:%s*(.*)$")
			id = (id or s):gsub(":::[%w_-]+$", "")
			if word == "note" or not valid(id) then
				return nil, s
			end
			local node = state(id)
			if desc then
				described[id] = described[id] or {}
				vim.list_extend(described[id], lines(desc))
				node.label = described[id]
			end
		end
	end
	if #scopes > 1 then
		return nil
	end
	-- A composite state is its group, wherever a line named it first.
	for i = #g.nodes, 1, -1 do
		local group = groups[g.nodes[i].id]
		if group then
			g.groups[group].label = table.concat(g.nodes[i].label, " ")
			table.remove(g.nodes, i)
		end
	end
	return g
end

-- The state diagram as virt_lines and the widest line of its labels, or nil and why when it must
-- show as source.
---@param src string[]
---@param limit integer? The cells a line of a label wraps at.
---@return markdown_style.VirtLines?
---@return (string|integer)?
function M.draw(src, limit)
	local parsed, why = M.parse(src)
	if not parsed then
		return nil, why
	end
	return graph.draw(parsed, limit)
end

return M
