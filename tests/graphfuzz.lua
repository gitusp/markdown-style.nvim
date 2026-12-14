-- Draws random flowcharts and state diagrams, reads each drawing back into edges, and checks them
-- against the edges of the source.
--
--   nvim -l tests/graphfuzz.lua [--seeds N] [--graphs N] [--first SEED] [--limit N]
--
-- The lines that meet in junctions make a net. A net's ends are the places where it meets a box
-- or a frame with no arrowhead, the start marks it leaves, and its arrowheads. A net reads as
-- edges only when its ends say which joins which: two ends, one arrowhead and the ends that lead
-- to it, or one end with no arrowhead and the arrowheads it leads to. The edges read so, with
-- their labels and line styles, must be the edges of the source. A seed that fails prints its
-- diagrams, so that `--first SEED --seeds 1` draws them again. --limit wraps the labels at N
-- cells, as the plugin does to fit a diagram in a narrow window. Each graph is drawn at another
-- limit first, and must then draw at N as a graph placed only at N draws.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
package.path = root .. "/lua/?.lua;" .. package.path

local CHAR = "[%z\1-\127\194-\244][\128-\191]*"
local U, D, L, R = 1, 2, 4, 8
local OPP = { [U] = D, [D] = U, [L] = R, [R] = L }
local STEP = { [U] = { -1, 0 }, [D] = { 1, 0 }, [L] = { 0, -1 }, [R] = { 0, 1 } }

-- The arms of each line glyph, and the style it shows: a straight line's, or a heavy bend's.
-- Solid and dotted lines bend alike.
local ARMS, STYLE = {}, {}
for _, def in ipairs({
	{ "─", L + R, "solid" },
	{ "│", U + D, "solid" },
	{ "━", L + R, "thick" },
	{ "┃", U + D, "thick" },
	{ "┄", L + R, "dotted" },
	{ "┆", U + D, "dotted" },
	{ "┌", R + D },
	{ "┐", L + D },
	{ "└", U + R },
	{ "┘", U + L },
	{ "├", U + D + R },
	{ "┤", U + D + L },
	{ "┬", L + R + D },
	{ "┴", L + R + U },
	{ "┏", R + D, "thick" },
	{ "┓", L + D, "thick" },
	{ "┗", U + R, "thick" },
	{ "┛", U + L, "thick" },
	{ "┣", U + D + R, "thick" },
	{ "┫", U + D + L, "thick" },
	{ "┳", L + R + D, "thick" },
	{ "┻", L + R + U, "thick" },
	{ "┼┿╂╋", U + D + L + R },
}) do
	for ch in def[1]:gmatch(CHAR) do
		ARMS[ch], STYLE[ch] = def[2], def[3]
	end
end
local CROSS = { ["┼"] = true, ["╋"] = true, ["┿"] = true, ["╂"] = true }
-- The heavy axes of a crossing.
local HEAVY = { ["┿"] = L + R, ["╂"] = U + D, ["╋"] = U + D + L + R }
local HEADS = { ["▲"] = U, ["▼"] = D, ["◀"] = L, ["▶"] = R }
local TL = { ["┌"] = true, ["╭"] = true, ["╱"] = true }
local TR = { ["┐"] = true, ["╮"] = true, ["╲"] = true }
local BL = { ["└"] = true, ["╰"] = true, ["╲"] = true }
local BR = { ["┘"] = true, ["╯"] = true, ["╱"] = true }

local function has(arms, d)
	return arms ~= nil and math.floor(arms / d) % 2 == 1
end

local function key(r, c)
	return r * 10000 + c
end

-- The cells of a drawing, by row and column from 1. A wide character's second cell is "".
local function grid(lines)
	local g = {}
	for r, chunks in ipairs(lines) do
		local row = {}
		for _, chunk in ipairs(chunks) do
			for ch in chunk[1]:gmatch(CHAR) do
				row[#row + 1] = ch
				for _ = 2, vim.api.nvim_strwidth(ch) do
					row[#row + 1] = ""
				end
			end
		end
		g[r] = row
	end
	return g
end

local function at(g, r, c)
	return g[r] and g[r][c]
end

-- The boxes and frames of a drawing, and the box of each border cell. A box has box corners,
-- vertical lines for sides, and horizontal lines for its top and bottom. A frame has its title in
-- its top border.
local function boxes(g)
	local found, owner = {}, {}
	for r, row in ipairs(g) do
		for c, ch in ipairs(row) do
			for c1 = TL[ch] and c + 2 or math.huge, #row do
				if TL[row[c1]] then
					break
				end
				local r1 = TR[row[c1]] and r + 1 or nil
				for x = c + 1, r1 and c1 - 1 or 0 do
					local top = row[x]
					r1 = (has(ARMS[top], L) and has(ARMS[top], R) or not ARMS[top] and not HEADS[top]) and r1 or nil
				end
				while r1 and not (BL[at(g, r1, c)] and BR[at(g, r1, c1)]) do
					local a, b = ARMS[at(g, r1, c)], ARMS[at(g, r1, c1)]
					r1 = has(a, U) and has(a, D) and has(b, U) and has(b, D) and r1 + 1 or nil
				end
				for x = c + 1, r1 and c1 - 1 or 0 do
					r1 = r1 and has(ARMS[g[r1][x]], L) and r1 or nil
				end
				if r1 then
					local box, title = { r = r, c = c, r1 = r1, c1 = c1 }, {}
					for x = c + 1, c1 - 1 do
						title[#title + 1] = not ARMS[row[x]] and row[x] or nil
					end
					local text = table.concat(title):gsub("%s", "")
					box.frame = text ~= ""
					for y = r + 1, box.frame and 0 or r1 - 1 do
						text = text .. table.concat(g[y], "", c + 1, c1 - 1):gsub("%s", "")
					end
					box.name = text
					found[#found + 1] = box
					for y = r, r1 do
						for x = c, c1, (y == r or y == r1) and 1 or c1 - c do
							owner[key(y, x)] = box
						end
					end
					break
				end
			end
		end
	end
	return found, owner
end

-- The name of a start or end mark: the mark, and the title of the innermost frame around it.
local function mark(found, ch, r, c)
	local inner
	for _, f in ipairs(found) do
		if f.frame and f.r < r and r < f.r1 and f.c < c and c < f.c1 and (not inner or f.r > inner.r) then
			inner = f
		end
	end
	return ch .. (inner and inner.name or "")
end

-- Whether a cell holds text, as a label does: not a space, a line, an arrowhead, a corner or a
-- mark. "" is the second cell of a wide character.
local function texty(ch)
	return ch == ""
		or ch ~= nil and not (" ●◉╭╮╰╯╱╲"):find(ch, 1, true) and not ARMS[ch] and not HEADS[ch]
end

-- The edges that a drawing reads as, sorted: "a>b" for an arrowhead at b, "a-b" for none and
-- "a<>b" for two, with the two names in order, then the line style and the label. The style is ?
-- where no cell shows one: the line only bends, or has no cell at all. Nil and why for a drawing
-- that does not read as edges.
local function read(lines)
	local g = grid(lines)
	local found, owner = boxes(g)
	-- A node of a net is a line cell, an axis of a crossing, or an end: a port, a start mark or an
	-- arrowhead.
	local adj, ends, why = {}, {}, nil
	local function join(a, b, label, style)
		adj[a], adj[b] = adj[a] or {}, adj[b] or {}
		table.insert(adj[a], { b, label, style })
		table.insert(adj[b], { a, label, style })
	end
	local function stop(r, c, name, head)
		local n = key(r, c) * 4 + 2
		ends[n] = ends[n] or { name = name, head = head }
		return n
	end
	-- The end at an arrowhead, named after the box or the end mark it points at.
	local function head(r, c)
		local d = HEADS[g[r][c]]
		local r1, c1 = r + STEP[d][1], c + STEP[d][2]
		local target = owner[key(r1, c1)]
		local name = target and target.name or at(g, r1, c1) == "◉" and mark(found, "◉", r1, c1)
		why = why or not name and ("an arrowhead at %d,%d points at nothing"):format(r, c) or nil
		return stop(r, c, name or "?", true)
	end
	-- Follows a line that leaves (r, c) in direction d, from the node from. A label on the way is
	-- its text and the first of its cells.
	local function reach(from, r, c, d, label)
		local r1, c1 = r + STEP[d][1], c + STEP[d][2]
		local ch, box = at(g, r1, c1), owner[key(r1, c1)]
		if box and CROSS[ch] then
			return reach(from, r1, c1, d, label)
		elseif box and has(ARMS[ch], OPP[d]) then
			join(from, stop(r1, c1, box.name), label)
		elseif ch == "●" then
			join(from, stop(r1, c1, mark(found, ch, r1, c1)), label)
		elseif HEADS[ch] == d then
			join(from, head(r1, c1), label)
		elseif ARMS[ch] and not box and has(ARMS[ch], OPP[d]) then
			local axis = CROSS[ch] and d >= L and 1 or 0
			local heavy = HEAVY[ch] and has(HEAVY[ch], d)
			join(from, key(r1, c1) * 4 + axis, label, heavy and "thick" or STYLE[ch])
		elseif not label and (texty(ch) or ch == " " and (texty(at(g, r1 + STEP[d][1], c1 + STEP[d][2]))
			or d < L and (texty(g[r1][c1 - 1]) or texty(g[r1][c1 + 1])))) then
			-- A label: the line goes on past its text, at most a space away from it. Along a column,
			-- the line may pass the space between two words of a row.
			local text, r2, c2, first = {}, r1, c1, math.huge
			while at(g, r2, c2) and (texty(g[r2][c2]) or g[r2][c2] == " ") and not owner[key(r2, c2)] do
				first = math.min(first, key(r2, c2))
				if d == U or d == D then
					local row, a, b = g[r2], c2, c2
					while texty(row[a - 1]) or row[a - 1] == " " and texty(row[a - 2]) do
						a = a - 1
					end
					while texty(row[b + 1]) or row[b + 1] == " " and texty(row[b + 2]) do
						b = b + 1
					end
					local word = table.concat(row, "", a, b)
					text[#text + 1] = word:find("%S") and vim.trim(word) or " "
				else
					text[#text + 1] = g[r2][c2]
				end
				r2, c2 = r2 + STEP[d][1], c2 + STEP[d][2]
			end
			if d == U or d == L then
				text = vim.fn.reverse(text)
			end
			local s = table.concat(text, d < L and " " or "")
			if s:find("  ") or #text > 30 then
				why = why or ("a line stops at %d,%d"):format(r, c)
				return
			end
			return reach(from, r2 - STEP[d][1], c2 - STEP[d][2], d, { vim.trim(s), first })
		else
			why = why or ("a line stops at %d,%d"):format(r, c)
		end
	end
	for r, row in ipairs(g) do
		for c, ch in ipairs(row) do
			local box = owner[key(r, c)]
			if box then
				-- A port: a tee in a border, whose third arm leads out.
				local out = r == box.r and U or r == box.r1 and D or c == box.c and L or R
				if has(ARMS[ch], out) and not CROSS[ch] then
					reach(stop(r, c, box.name), r, c, out)
				end
			elseif ch == "●" then
				for _, d in ipairs({ U, D, L, R }) do
					local r1, c1 = r + STEP[d][1], c + STEP[d][2]
					local next = at(g, r1, c1)
					if not owner[key(r1, c1)] and (has(ARMS[next], OPP[d]) or HEADS[next] == d or texty(next)) then
						reach(stop(r, c, mark(found, ch, r, c)), r, c, d)
					end
				end
			elseif HEADS[ch] then
				reach(head(r, c), r, c, OPP[HEADS[ch]])
			elseif ARMS[ch] then
				for _, d in ipairs({ U, D, L, R }) do
					if has(ARMS[ch], d) then
						reach(key(r, c) * 4 + (CROSS[ch] and d >= L and 1 or 0), r, c, d)
					end
				end
			end
		end
	end
	if why then
		return nil, why
	end

	-- The labels and the line style on the way from the end a to the end b.
	local function way(a, b)
		local prev, queue, i = { [a] = a }, { a }, 1
		while queue[i] and not prev[b] do
			for _, nb in ipairs(adj[queue[i]]) do
				if not prev[nb[1]] then
					prev[nb[1]], queue[#queue + 1] = { queue[i], nb[2], nb[3] }, nb[1]
				end
			end
			i = i + 1
		end
		local labels, style, n = {}, nil, b
		while n ~= a do
			labels[#labels + 1] = prev[n][2]
			local st = prev[n][3]
			style = st and style and st ~= style and "mixed" or style or st
			n = prev[n][1]
		end
		return labels, style
	end

	local edges, seen, starts = {}, {}, vim.tbl_keys(ends)
	table.sort(starts)
	for _, start in ipairs(starts) do
		if not seen[start] then
			-- The ends of the net, in the order of their cells.
			local stack, net = { start }, {}
			seen[start] = true
			while stack[1] do
				local n = table.remove(stack)
				net[#net + 1] = ends[n] and n or nil
				for _, nb in ipairs(adj[n] or {}) do
					if not seen[nb[1]] then
						seen[nb[1]], stack[#stack + 1] = true, nb[1]
					end
				end
			end
			table.sort(net)
			local heads, tails = {}, {}
			for _, n in ipairs(net) do
				table.insert(ends[n].head and heads or tails, n)
			end
			local joins = {}
			if #net == 2 then
				joins[1] = { net[1], net[2], ({ "-", ">", "<>" })[#heads + 1] }
				if #heads == 1 then
					joins[1] = { tails[1], heads[1], ">" }
				end
			elseif #net > 2 and (#heads == 1 or #tails == 1) then
				for _, n in ipairs(#heads == 1 and tails or heads) do
					joins[#joins + 1] = #heads == 1 and { n, heads[1], ">" } or { tails[1], n, ">" }
				end
			else
				local names = {}
				for _, n in ipairs(net) do
					names[#names + 1] = (ends[n].head and "▶" or "") .. ends[n].name
				end
				return nil, "a line joins " .. table.concat(names, ", ")
			end
			local used = {}
			for _, j in ipairs(joins) do
				local labels, style = way(j[1], j[2])
				local texts = {}
				for _, l in ipairs(labels) do
					if used[l[2]] then
						return nil, "two edges share the label " .. l[1]
					end
					texts[#texts + 1] = l[1]
				end
				for _, l in ipairs(labels) do
					used[l[2]] = true
				end
				local a, b = ends[j[1]].name, ends[j[2]].name
				if j[3] ~= ">" and b < a then
					a, b = b, a
				end
				edges[#edges + 1] = ("%s%s%s %s %s"):format(a, j[3], b, style or "?", table.concat(texts, "+"))
			end
		end
	end
	table.sort(edges)
	return edges
end

local WORDS = { "alpha", "beta", "gamma", "load", "save", "check", "retry", "ok", "no", "yes", "error", "done" }
-- The links of a flowchart: the syntax, the arrowheads as read() names them, the line style.
local LINKS = {
	{ "-->", ">", "solid" },
	{ "-->", ">", "solid" },
	{ "---", "-", "solid" },
	{ "-.->", ">", "dotted" },
	{ "-.-", "-", "dotted" },
	{ "==>", ">", "thick" },
	{ "===", "-", "thick" },
	{ "<-->", "<>", "solid" },
	{ "<-.->", "<>", "dotted" },
}
local SHAPES = { { "[", "]" }, { "(", ")" }, { "{", "}" }, { "([", "])" }, { "[[", "]]" }, { "{{", "}}" } }

local function word()
	return WORDS[math.random(#WORDS)]
end

-- An edge as read() writes it.
local function edge(a, kind, b, style, label)
	if kind ~= ">" and b < a then
		a, b = b, a
	end
	return ("%s%s%s %s %s"):format(a, kind, b, style, label or "")
end

-- A random flowchart, and its edges. Nodes may sit in a subgraph, and that in another, and edges
-- may end at a subgraph.
local function flowchart()
	local n = math.random(3, 10)
	local src, names, want = { "flowchart " .. ({ "TD", "LR", "BT", "RL" })[math.random(4)] }, {}, {}
	for k = 1, n do
		local s, w = SHAPES[math.random(#SHAPES)], word()
		names[k] = w .. k
		src[#src + 1] = ("N%d%s%s %d%s"):format(k, s[1], w, k, s[2])
	end
	-- Each group holds the nodes from lo to hi, and Inner lies in Group.
	local groups = {}
	if math.random() < 0.35 then
		local lo = math.random(n - 1)
		groups[1] = { id = "G1", title = "Group", lo = lo, hi = math.min(n, lo + math.random(1, 3)) }
		if math.random() < 0.3 then
			groups[2] = { id = "G2", title = "Inner", lo = lo + 1, hi = groups[1].hi }
		end
	end
	for _ = 1, math.random(n - 1, n + 4) do
		local a, b = math.random(n), math.random(n)
		local to, id = names[b], "N" .. b
		local group = groups[math.random(#groups + 1)]
		if group and math.random() < 0.2 and not (group.lo <= a and a <= group.hi) then
			to, id = group.title, group.id
		end
		if a ~= b or id ~= "N" .. b or math.random() < 0.2 then
			local link = LINKS[math.random(#LINKS)]
			local label = math.random() < 0.3 and word() or nil
			src[#src + 1] = ("N%d %s%s %s"):format(a, link[1], label and "|" .. label .. "|" or "", id)
			want[#want + 1] = edge(names[a], link[2], to, link[3], label)
		end
	end
	if groups[1] then
		src[#src + 1] = "subgraph G1 [Group]"
		src[#src + 1] = "N" .. groups[1].lo
		if groups[2] then
			src[#src + 1] = "subgraph G2 [Inner]"
		end
		for k = groups[1].lo + 1, groups[1].hi do
			src[#src + 1] = "N" .. k
		end
		src[#src + 1] = "end"
		if groups[2] then
			src[#src + 1] = "end"
		end
	end
	table.sort(want)
	return src, want
end

-- A random state diagram, and its edges. A composite state C may hold states of its own, and
-- transitions may lead to C, out of C, and into it.
local function state()
	local src, want = { "stateDiagram-v2" }, {}
	if math.random() < 0.5 then
		src[2] = "direction LR"
	end
	local function scope(prefix, frame, count)
		for _ = 1, math.random(2) do
			local k = math.random(count)
			src[#src + 1] = ("[*] --> %s%d"):format(prefix, k)
			want[#want + 1] = edge("●" .. frame, ">", prefix .. k, "solid")
		end
		for _ = 1, count + 1 do
			local a, b = math.random(count), math.random(count)
			local label = math.random() < 0.3 and word() or nil
			src[#src + 1] = ("%s%d --> %s%d%s"):format(prefix, a, prefix, b, label and " : " .. label or "")
			want[#want + 1] = edge(prefix .. a, ">", prefix .. b, "solid", label)
		end
		local k = math.random(count)
		src[#src + 1] = ("%s%d --> [*]"):format(prefix, k)
		want[#want + 1] = edge(prefix .. k, ">", "◉" .. frame, "solid")
	end
	local n, inner = math.random(2, 6), math.random() < 0.5 and math.random(2, 4)
	if inner then
		src[#src + 1] = "state C {"
		scope("T", "C", inner)
		src[#src + 1] = "}"
		for _ = 1, math.random(2) do
			local s, t = "S" .. math.random(n), math.random() < 0.5 and "C" or "T" .. math.random(inner)
			if math.random() < 0.5 then
				s, t = t, s
			end
			src[#src + 1] = ("%s --> %s"):format(s, t)
			want[#want + 1] = edge(s, ">", t, "solid")
		end
	end
	scope("S", "", n)
	table.sort(want)
	return src, want
end

local seeds, graphs, first, limit = 4, 250, 1, nil
for i = 1, #arg, 2 do
	local value =
		assert(tonumber(arg[i + 1]), "usage: graphfuzz.lua [--seeds N] [--graphs N] [--first SEED] [--limit N]")
	if arg[i] == "--seeds" then
		seeds = value
	elseif arg[i] == "--graphs" then
		graphs = value
	elseif arg[i] == "--first" then
		first = value
	elseif arg[i] == "--limit" then
		limit = value
	end
end

-- Whether the edges read are the edges wanted. A line that shows no style reads as solid.
local function same(got, want)
	local function solid(edges)
		local out = {}
		for i, e in ipairs(edges) do
			out[i] = e:gsub(" %? ", " solid ", 1)
		end
		table.sort(out)
		return table.concat(out, "\n")
	end
	return solid(got) == solid(want)
end

-- The renderer of kind with nothing kept from the drawings before.
local function anew(kind)
	for _, m in ipairs({ "graph", "flowchart", "state" }) do
		package.loaded["markdown_style.mermaid." .. m] = nil
	end
	return require("markdown_style.mermaid." .. kind)
end

-- A pattern, its replacement, and what it edits. A node's label ends in its number.
local EDITS = {
	{ "(%a) 1([^%d])", "%1 0%2", "node label" },
	{ "|(%a)", function(a)
		return "|" .. (a == "z" and "y" or "z")
	end, "edge label" },
}

-- print writes to stderr under nvim -l.
local function say(line)
	io.stdout:write(line, "\n")
end

local drawn, read_right, failed = 0, 0, 0
for seed = first, first + seeds - 1 do
	math.randomseed(seed)
	for k = 1, graphs do
		local kind = k % 4 == 0 and "state" or "flowchart"
		local src, want = (kind == "state" and state or flowchart)()
		local renderer = require("markdown_style.mermaid." .. kind)
		local d = renderer.prepare(src)
		if d then
			renderer.render(d, limit == 6 and 24 or 6)
		end
		local lines = d and renderer.render(d, limit)
		local got, why = nil, nil
		if lines then
			drawn = drawn + 1
			got, why = read(lines)
		end
		if got and not same(got, want) then
			why = "reads as\n  " .. table.concat(got, "\n  ") .. "\nnot as\n  " .. table.concat(want, "\n  ")
		elseif got then
			read_right = read_right + 1
		end
		if lines and not why and not vim.deep_equal(lines, renderer.render(renderer.prepare(src), limit)) then
			why = "draws otherwise after a drawing at another limit"
		end
		-- A window as wide as the drawing fits it: place must not call the drawing wider.
		for _, l in ipairs(d and not why and { 6, limit, 24 } or {}) do
			local w = renderer.place(d, l)
			if renderer.place(d, l, w) ~= w then
				why = ("places the drawing at %d as wider than its %d cells"):format(l, w)
			end
		end
		-- The text of the first node's label, or of the first edge label, changed to text as wide.
		-- Drawn after the graph, it must draw as with nothing kept, and leave the graph's drawing be.
		for _, edit in ipairs(kind == "flowchart" and lines and not why and EDITS or {}) do
			local edited, kept = vim.list_slice(src), vim.deepcopy(lines)
			for i = 2, #edited do
				local line, n = edited[i]:gsub(edit[1], edit[2], 1)
				if n > 0 then
					edited[i] = line
					break
				end
			end
			local got = renderer.render(renderer.prepare(edited), limit)
			renderer = anew(kind)
			if not vim.deep_equal(got, renderer.render(renderer.prepare(edited), limit)) then
				why = "draws an edited " .. edit[3] .. " otherwise than with nothing kept"
			elseif not vim.deep_equal(lines, kept) then
				why = "changes its drawing when an edited " .. edit[3] .. " draws"
			end
		end
		if why then
			failed = failed + 1
			say(("== seed %d diagram %d: %s"):format(seed, k, why))
			say(table.concat(src, "\n"))
			for _, chunks in ipairs(lines) do
				local text = {}
				for _, c in ipairs(chunks) do
					text[#text + 1] = c[1]
				end
				say(table.concat(text))
			end
		end
	end
end
say(("%d diagrams, %d drawn, %d of them read right, %d failed"):format(seeds * graphs, drawn, read_right, failed))
if failed > 0 then
	os.exit(1)
end
