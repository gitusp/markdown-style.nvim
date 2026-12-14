-- Lays out a flowchart or state diagram graph in layers and draws it with box-drawing lines.
-- Layers follow the direction, each edge keeps a lane of its own between two layers, and lines
-- share a cell only where one crosses another or where the edges of one port split or merge.
local bit = require("bit")
local style = require("markdown_style.style")
local characters = require("markdown_style.mermaid.wrap").characters
local wrap = require("markdown_style.mermaid.wrap").wrap

local M = {}

-- A diagram is drawn once and the caller keeps the drawing, so the first run is the one that
-- counts, and there the JIT compiler costs more than it saves: it more than doubled the first
-- draw of a 50-node graph.
jit.off(true, true)

local strwidth = vim.api.nvim_strwidth
local bor = bit.bor

---@class markdown_style.Graph
---@field direction "TB"|"BT"|"LR"|"RL" (TD is TB)
---@field nodes markdown_style.GraphNode[] In the order of first appearance.
---@field edges markdown_style.GraphEdge[] In source order.
---@field groups markdown_style.GraphGroup[] Subgraphs and composite states, a parent before
---its children.

---@class markdown_style.GraphNode
---@field id string
---@field label string[] Its text, one entry per line, after quotes and <br> are resolved.
---@field shape "rect"|"round"|"decision"|"start"|"end"
---@field group integer? The innermost group that holds it, an index into groups.

---@class markdown_style.GraphEdge
---@field from string The id of a node or of a group.
---@field to string
---@field label string? Its lines are joined by "\n".
---@field line "solid"|"dotted"|"thick"
---@field head boolean An arrowhead at `to`.
---@field tail boolean An arrowhead at `from`, as in <-->.
---@field length integer? The ranks it spans at least, 2 for `--->`. 1 when nil.

---@class markdown_style.GraphGroup
---@field id string Edges name a group by it.
---@field label string
---@field parent integer?
---@field direction ("TB"|"BT"|"LR"|"RL")? Its own direction. It holds only while no edge joins a
---node inside to one outside, as in mermaid.

local UP, DOWN, LEFT, RIGHT = 1, 2, 4, 8
local LIGHT = {
	[3] = "│", [12] = "─", [10] = "┌", [6] = "┐", [9] = "└", [5] = "┘",
	[11] = "├", [7] = "┤", [14] = "┬", [13] = "┴", [15] = "┼",
}
local HEAVY = {
	[3] = "┃", [12] = "━", [10] = "┏", [6] = "┓", [9] = "┗", [5] = "┛",
	[11] = "┣", [7] = "┫", [14] = "┳", [13] = "┻", [15] = "╋",
}
local STRAIGHT = { solid = { "─", "│" }, dotted = { "┄", "┆" }, thick = { "━", "┃" } }
local CORNERS = {
	rect = { "┌", "┐", "└", "┘" },
	round = { "╭", "╮", "╰", "╯" },
	decision = { "╱", "╲", "╲", "╱" },
}
local DOT = { start = "●", ["end"] = "◉" }
local HEADS = { [UP] = "▲", [DOWN] = "▼", [LEFT] = "◀", [RIGHT] = "▶" }
local GLYPHS = "│─┌┐└┘├┤┬┴┼┃━┏┓┗┛┣┫┳┻╋┄┆╭╮╰╯╱╲┿╂●◉▲▼◀▶"

-- The cells each character takes and the characters of each text, for one diagram: 'ambiwidth'
-- and setcellwidths() may change the cells between two diagrams.
---@type table<string, {[1]: string, [2]: integer}>, table<string, table>
local measured, split = {}, {}

---@param s string
---@return {[1]: string, [2]: integer}[] The characters of s, each with the cells it takes, and
---in w the cells of all.
local function chars(s)
	local out = split[s]
	if not out then
		out = { w = 0 }
		for _, ch in ipairs(characters(s)) do
			local c = measured[ch]
			if not c then
				c = { ch, strwidth(ch) }
				measured[ch] = c
			end
			out[#out + 1], out.w = c, out.w + c[2]
		end
		split[s] = out
	end
	return out
end

local function cells(s)
	return chars(s).w
end

-- The lines of each text wrapped at each limit, the widest of them, and the cells of each, by limit
-- and text. A key typed in a label leaves the other texts as they were, and the search sizes every
-- text at each limit it tries. Kept from one diagram to the next by 'ambiwidth', in two
-- generations, as mermaid.lua keeps its drawings.
---@type table<string, {[1]: string[], [2]: integer, [3]: integer[]}>
local wraps, wrapsold, wrapsfresh, wrapsambi, WRAPS = {}, {}, 0, nil, 2048

---@return string[]
---@return integer
---@return integer[]
local function wrapped(text, limit)
	local key = limit .. "\n" .. text
	local found = wraps[key] or wrapsold[key]
	if not found then
		local lines, widths, wide = wrap(text, limit), {}, 0
		for i, line in ipairs(lines) do
			widths[i] = cells(line)
			wide = math.max(wide, widths[i])
		end
		found = { lines, wide, widths }
		wrapsfresh = wrapsfresh + 1
	end
	wraps[key] = found
	return found[1], found[2], found[3]
end

---@class markdown_style.Cell One cell of the drawing: text, a fixed glyph, or the strokes of lines.
---@field ch string? Text. "" is the second cell of a wide character.
---@field g string? A corner, an arrowhead, a start or end mark.
---@field h integer? The LEFT and RIGHT strokes.
---@field v integer? The UP and DOWN strokes.
---@field hn any The line that owns the horizontal strokes.
---@field vn any
---@field hs string? The style of the horizontal strokes.
---@field vs string?
---@field slot markdown_style.Slot? The first cell inside a box, on a row that holds a line of its label.

---@class markdown_style.Slot Where a line of a node's label goes in a drawing whose boxes are blank.
---@field text integer The node's index, which is its label's in the texts of the diagram.
---@field line integer
---@field width integer The cells inside the box's borders.
---@field row integer The row of the drawing, from 1.
---@field chunk integer The chunk of the row that the cells inside the box make.

---@class markdown_style.Canvas
---@field w integer
---@field h integer
---@field rows table<integer, markdown_style.Cell>[] From row 0, by column from 0.
---@field bad boolean Two things claimed one cell. The drawing is then wrong and is dropped.

---@return markdown_style.Canvas
local function canvas(w, h)
	local rows = {}
	for row = 0, h - 1 do
		rows[row] = {}
	end
	return { w = w, h = h, rows = rows, bad = false }
end

---@param cv markdown_style.Canvas
---@param c markdown_style.Cell
local function put(cv, row, col, c)
	local r = cv.rows[row]
	if not r or col < 0 or col >= cv.w or r[col] then
		cv.bad = true
		return
	end
	r[col] = c
end

local function write(cv, row, col, s)
	for _, c in ipairs(chars(s)) do
		put(cv, row, col, { ch = c[1] })
		for k = 1, c[2] - 1 do
			put(cv, row, col + k, { ch = "" })
		end
		col = col + c[2]
	end
end

-- Adds strokes of the line `net` to a cell. Two lines may share a cell only as a crossing, which
-- glyph checks, so a second line on the same axis marks the canvas bad.
local function stroke(cv, row, col, bits, net, st)
	local r = cv.rows[row]
	if not r or col < 0 or col >= cv.w then
		cv.bad = true
		return
	end
	local c = r[col]
	if not c then
		c = {}
		r[col] = c
	elseif c.ch or c.g then
		cv.bad = true
		return
	end
	if bits >= LEFT then
		if c.hn and c.hn ~= net then
			cv.bad = true
		end
		c.hn, c.hs, c.h = net, st, bor(c.h or 0, bits)
	else
		if c.vn and c.vn ~= net then
			cv.bad = true
		end
		c.vn, c.vs, c.v = net, st, bor(c.v or 0, bits)
	end
end

---@param c markdown_style.Cell
---@return string? The glyph of a cell of strokes, or nil where two lines meet in a way that
---would read as one.
local function glyph(c)
	local h, v = c.h or 0, c.v or 0
	if v == 0 then
		return STRAIGHT[c.hs][1]
	elseif h == 0 then
		return STRAIGHT[c.vs][2]
	elseif c.hn ~= c.vn then
		if h ~= LEFT + RIGHT or v ~= UP + DOWN then
			return nil
		end
		local hh, vh = c.hs == "thick", c.vs == "thick"
		return hh and vh and "╋" or hh and "┿" or vh and "╂" or "┼"
	end
	return (c.hs == "thick" and c.vs == "thick" and HEAVY or LIGHT)[h + v]
end

---@param cv markdown_style.Canvas
---@return markdown_style.VirtLines?
---@return markdown_style.Slot[]?
local function render(cv)
	local lines, texts, slots = {}, {}, {}
	for row = 0, cv.h - 1 do
		-- A chunk is the cells from `from` on that share a highlight. An empty cell is a space of
		-- plain text.
		local chunks, r, from, group = {}, cv.rows[row], 1, nil
		for col = 0, cv.w - 1 do
			local c = r[col]
			local text, hl = c and c.ch or " ", nil
			if c and not c.ch then
				text, hl = c.g or glyph(c), style.mermaid_rule
				if not text then
					return nil
				end
			end
			if hl ~= group and col >= from then
				chunks[#chunks + 1] = { table.concat(texts, "", from, col), group }
				from = col + 1
				-- The border of a box is a line, so the cells inside start a chunk.
				if c and c.slot then
					c.slot.row, c.slot.chunk = row + 1, #chunks + 1
					slots[#slots + 1] = c.slot
				end
			end
			texts[col + 1], group = text, hl
		end
		chunks[#chunks + 1] = { table.concat(texts, "", from, cv.w), group }
		lines[row + 1] = chunks
	end
	return lines, slots
end

---@class markdown_style.Level The things laid out together: the whole graph, or the inside of a
---group.
---@field dir "TB"|"BT"|"LR"|"RL"
---@field own string? The direction the group asks for.
---@field title string? The title of the group's frame. Nil for the whole graph.
---@field parent markdown_style.Level?
---@field item markdown_style.Item? The group as an item of its parent.
---@field items markdown_style.Item[] Nodes, then groups.
---@field links markdown_style.Link[]
---@field ranks integer
---@field layers markdown_style.Item[][] Layer 1 and the last are the frame's borders, even layers
---hold the items of a rank, and the odd layers between hold the lanes and labels of the edges.

---@class markdown_style.Item A thing with a place in a layer: a node, a group, the turn of an
---edge from an item to itself, or one layer's part of an edge, its lane.
---@field node markdown_style.GraphNode?
---@field index integer? The node's index in the graph.
---@field level markdown_style.Level? The inside of a group.
---@field pass markdown_style.Link? The edge a lane belongs to.
---@field label string? The edge label a lane carries.
---@field conn markdown_style.Conn? Set on a lane that crosses the frame.
---@field home markdown_style.Level
---@field rank integer
---@field layer integer
---@field idx integer Its place in the layer.
---@field ups markdown_style.Piece[] The lines to the layer before.
---@field downs markdown_style.Piece[]
---@field up markdown_style.Side? The ports on the side that faces the layer before. Nil on a lane.
---@field down markdown_style.Side?
---@field len integer Its size across the direction.
---@field thick integer Its size along the direction.
---@field x integer Its place across the direction.
---@field r integer Its place along the direction, and r1 the place after it.
---@field off integer On a lane: where its line runs, from x.
---@field turn string? On the turn of an edge from an item to itself: the line style.
---@field lines string[]? The wrapped text of a node or of a label.

---@class markdown_style.Side
---@field list markdown_style.Port[]
---@field by table<any, markdown_style.Port>

---@class markdown_style.Port Where edges of one line style and one arrowhead leave a side. They
---share it, and split or merge in the gap to the next layer.
---@field arrow boolean An arrowhead points into the item here.
---@field conn markdown_style.Conn? The edge goes on inside the group, at conn.offset.
---@field pieces markdown_style.Piece[]
---@field off integer

---@class markdown_style.Conn Where an edge crosses a group's frame. The inside sets the offset,
---and the outside draws to it.
---@field offset integer?

---@class markdown_style.Link An edge between two items of a level, a the one in the earlier rank.
---A link with no a comes in through the frame, and one with no b leaves through it.
---@field a markdown_style.Item?
---@field b markdown_style.Item?
---@field aArrow boolean?
---@field bArrow boolean?
---@field aconn markdown_style.Conn?
---@field bconn markdown_style.Conn?
---@field border markdown_style.Conn? Of a link through the frame.
---@field style string
---@field len integer
---@field label string?
---@field labelAtB boolean? The label goes next to b: the edge runs from b to a.
---@field shares boolean? Which of its ends may share a port with other edges: the one with an
---arrowhead (true), the one with none (false), or neither (nil).
---@field passes markdown_style.Item[]

---@class markdown_style.Piece The line of an edge between two neighboring layers.
---@field u markdown_style.Item
---@field v markdown_style.Item
---@field up markdown_style.Port?
---@field vp markdown_style.Port?
---@field style string

local function side()
	return { list = {}, by = {} }
end

-- Marks the links that close a cycle, and ranks the items by the longest path to them.
---@param lv markdown_style.Level
local function rank(lv)
	local outs, state = {}, {}
	for _, it in ipairs(lv.items) do
		outs[it] = {}
	end
	local targets = {}
	for _, k in ipairs(lv.links) do
		table.insert(outs[k.x], k)
		targets[k.y] = true
	end
	local function visit(it)
		state[it] = 1
		for _, k in ipairs(outs[it]) do
			if state[k.y] == 1 then
				k.rev = true
			elseif not state[k.y] then
				visit(k.y)
			end
		end
		state[it] = 2
	end
	for _, it in ipairs(lv.items) do
		if not targets[it] and not state[it] then
			visit(it)
		end
	end
	for _, it in ipairs(lv.items) do
		if not state[it] then
			visit(it)
		end
	end

	local ins, down, left = {}, {}, {}
	for _, it in ipairs(lv.items) do
		ins[it], down[it], it.rank = 0, {}, 0
	end
	for _, k in ipairs(lv.links) do
		k.a, k.b = k.rev and k.y or k.x, k.rev and k.x or k.y
		ins[k.b] = ins[k.b] + 1
		table.insert(down[k.a], k)
	end
	local topo = {}
	for _, it in ipairs(lv.items) do
		left[it] = ins[it]
		if ins[it] == 0 then
			topo[#topo + 1] = it
		end
	end
	local i = 1
	while topo[i] do
		local it = topo[i]
		for _, k in ipairs(down[it]) do
			k.b.rank = math.max(k.b.rank, it.rank + k.len)
			left[k.b] = left[k.b] - 1
			if left[k.b] == 0 then
				topo[#topo + 1] = k.b
			end
		end
		i = i + 1
	end
	-- An item with more edges out than in moves next to the items it leads to: fewer long edges.
	lv.ranks = 1
	for j = #topo, 1, -1 do
		local it = topo[j]
		if #down[it] > ins[it] then
			local r = math.huge
			for _, k in ipairs(down[it]) do
				r = math.min(r, k.b.rank - k.len)
			end
			it.rank = r
		end
		lv.ranks = math.max(lv.ranks, it.rank + 1)
	end
end

-- Leads an edge that ends inside a group through each frame on its way, from `outer` inward.
---@param outer markdown_style.Item The group at the level of the edge.
---@param chain markdown_style.Item[] From the node the edge ends at, out to the child of `outer`.
---@param exit boolean The edge leaves through the frame's last layer.
---@return markdown_style.Conn
local function tunnel(outer, chain, exit, arrow, st, shares)
	local first = {}
	local conn = first
	for i = #chain, 1, -1 do
		local inner, nextconn = chain[i], i > 1 and {} or nil
		local link = { border = conn, style = st, len = 1, shares = shares }
		if exit then
			link.a, link.aconn, link.aArrow = inner, nextconn, i == 1 and arrow
		else
			link.b, link.bconn, link.bArrow = inner, nextconn, i == 1 and arrow
		end
		table.insert(outer.level.tunnels, link)
		outer, conn = inner, nextconn
	end
	return first
end

-- Gives every link a lane in each layer between its ends, and joins the lanes by pieces. Edges that
-- share a port share their lanes too, from the layer where two of them meet to the port: one lane
-- in place of several reads the same, a merge into the port or a split from it, and takes one
-- column. The lane next to an edge's other end stays its own, and so does the lane of a label.
---@param lv markdown_style.Level
local function build(lv)
	local n = 2 * lv.ranks + 1
	lv.layers = {}
	for l = 1, n do
		lv.layers[l] = {}
	end
	for _, it in ipairs(lv.items) do
		it.layer = 2 * it.rank + 2
	end
	local function port(it, sd, arrow, st, conn, shares)
		local key = conn or ((arrow or false) == shares and st)
		local p = key and it[sd].by[key]
		if not p then
			p = { arrow = arrow or false, conn = conn, pieces = {}, seq = #it[sd].list }
			if key then
				it[sd].by[key] = p
			end
			p.shared = key and not conn
			table.insert(it[sd].list, p)
		end
		return p
	end
	local pieces = {}
	local function piece(u, up, v, vp, st)
		pieces[u] = pieces[u] or {}
		if pieces[u][v] then
			return
		end
		local pc = { u = u, v = v, up = up, vp = vp, style = st }
		pieces[u][v] = pc
		table.insert(u.downs, pc)
		table.insert(v.ups, pc)
		if up then
			table.insert(up.pieces, pc)
		end
		if vp then
			table.insert(vp.pieces, pc)
		end
	end
	-- The shared port of a link, the layers where its lane may be shared, and whether the port is
	-- at b, where the shared lanes merge, or at a, where they split.
	local function bundle(k)
		local la, lb = k.a and k.a.layer or 0, k.b and k.b.layer or n + 1
		local near = k.label and k.labelAtB
		if k.bport and k.bport.shared and not near then
			return k.bport, la + 2, lb - 1, true
		elseif k.aport and k.aport.shared and (near or not k.label) then
			return k.aport, la + 1, lb - 2, false
		end
	end
	local count = {}
	for _, k in ipairs(lv.links) do
		k.aport = k.a and port(k.a, "down", k.aArrow, k.style, k.aconn, k.shares)
		k.bport = k.b and port(k.b, "up", k.bArrow, k.style, k.bconn, k.shares)
		local p, from, to = bundle(k)
		for l = from or 1, to or 0 do
			count[p] = count[p] or {}
			count[p][l] = (count[p][l] or 0) + 1
		end
	end
	local trunks = {}
	for _, k in ipairs(lv.links) do
		local la, lb = k.a and k.a.layer or 0, k.b and k.b.layer or n + 1
		local at = k.label and (k.labelAtB and lb - 1 or la + 1)
		local shared, from, to, merges = bundle(k)
		local prev, pport = k.a, k.aport
		k.passes = {}
		for l = la + 1, lb - 1 do
			local p, vp
			if shared and from <= l and l <= to and count[shared][l] > 1 then
				trunks[shared] = trunks[shared] or {}
				p = trunks[shared][l]
				if not p then
					p = { pass = k, layer = l, ups = {}, downs = {} }
					p[merges and "join" or "split"] = { arrow = false, pieces = {}, off = 0 }
					trunks[shared][l] = p
				end
				vp = p.join
			else
				p = { pass = k, layer = l, label = l == at and k.label or nil, ups = {}, downs = {} }
				if l == 1 or l == n then
					p.conn = k.border
				end
			end
			table.insert(k.passes, p)
			if prev then
				piece(prev, pport or prev.split, p, vp, k.style)
			end
			prev, pport = p, nil
		end
		if k.b then
			piece(prev, pport or prev.split, k.b, k.bport, k.style)
		end
	end
end

local function crossings(lv)
	local total = 0
	for l = 1, #lv.layers - 1 do
		local ps = {}
		for _, u in ipairs(lv.layers[l]) do
			for _, pc in ipairs(u.downs) do
				ps[#ps + 1] = pc
			end
		end
		for i = 1, #ps do
			local p = ps[i]
			for j = i + 1, #ps do
				if (p.u.idx - ps[j].u.idx) * (p.v.idx - ps[j].v.idx) < 0 then
					total = total + 1
				end
			end
		end
	end
	return total
end

-- Orders each layer: first as a depth-first walk meets the items, then by sweeps that move each
-- item to the mean place of its neighbors in the layer before. The order with the fewest
-- crossings stays.
---@param lv markdown_style.Level
local function order(lv)
	local layers, seen, outs = lv.layers, {}, {}
	for _, it in ipairs(lv.items) do
		outs[it] = {}
	end
	for _, k in ipairs(lv.links) do
		if k.a then
			table.insert(outs[k.a], k)
		end
	end
	local visit
	local function follow(k)
		for _, p in ipairs(k.passes) do
			if not seen[p] then
				seen[p] = true
				table.insert(layers[p.layer], p)
			end
		end
		if k.b then
			visit(k.b)
		end
	end
	function visit(it)
		if not seen[it] then
			seen[it] = true
			table.insert(layers[it.layer], it)
			for _, k in ipairs(outs[it]) do
				follow(k)
			end
		end
	end
	for _, k in ipairs(lv.links) do
		if not k.a then
			follow(k)
		end
	end
	for _, it in ipairs(lv.items) do
		visit(it)
	end
	local function index()
		for _, layer in ipairs(layers) do
			for i, it in ipairs(layer) do
				it.idx = i
			end
		end
	end
	index()

	local function copy()
		local kept = {}
		for l, layer in ipairs(layers) do
			kept[l] = { unpack(layer) }
		end
		return kept
	end
	local best, kept = crossings(lv), copy()
	for round = 1, 8 do
		if best == 0 then
			break
		end
		local downward = round % 2 == 1
		for l = downward and 2 or #layers - 1, downward and #layers or 1, downward and 1 or -1 do
			local layer, moving, slots = layers[l], {}, {}
			for i, it in ipairs(layer) do
				local near = downward and it.ups or it.downs
				if #near > 0 then
					local sum = 0
					for _, pc in ipairs(near) do
						sum = sum + (downward and pc.u or pc.v).idx
					end
					it.bary = sum / #near
					moving[#moving + 1], slots[#slots + 1] = it, i
				end
			end
			table.sort(moving, function(p, q)
				if p.bary ~= q.bary then
					return p.bary < q.bary
				end
				return p.idx < q.idx
			end)
			for j, it in ipairs(moving) do
				layer[slots[j]] = it
			end
			for i, it in ipairs(layer) do
				it.idx = i
			end
		end
		local count = crossings(lv)
		if count < best then
			best, kept = count, copy()
		end
	end
	lv.layers, layers = kept, kept
	index()
end

-- Splits the graph into levels, ranks each, and orders its layers. Nil and why for a graph that
-- cannot be drawn right at any limit.
---@param graph markdown_style.Graph
---@return markdown_style.Level?
---@return string?
local function prepare(graph)
	local function item(home, fields)
		fields.home, fields.up, fields.down, fields.ups, fields.downs = home, side(), side(), {}, {}
		return fields
	end
	local root = { dir = graph.direction, items = {}, links = {}, tunnels = {} }
	local levels, by, all = { [0] = root }, {}, { root }
	for gi, g in ipairs(graph.groups) do
		local parent = levels[g.parent or 0]
		if by[g.id] then
			return nil, "two groups share an id"
		end
		local lv = { title = g.label, own = g.direction, parent = parent, items = {}, links = {}, tunnels = {} }
		lv.item = item(parent, { level = lv })
		levels[gi], by[g.id], all[#all + 1] = lv, lv.item, lv
	end
	for i, node in ipairs(graph.nodes) do
		local home = levels[node.group or 0]
		by[node.id] = item(home, { node = node, index = i })
		table.insert(home.items, by[node.id])
	end
	for gi = 1, #graph.groups do
		table.insert(levels[gi].parent.items, levels[gi].item)
	end

	-- An edge belongs to the innermost level that holds both ends. There it joins the two items
	-- that hold its ends, which are groups when an end lies deeper.
	for _, e in ipairs(graph.edges) do
		local x, y = by[e.from], by[e.to]
		local holds, it = {}, x
		while it do
			holds[it.home], it = it, it.home.item
		end
		local yin = {}
		it = y
		while not holds[it.home] do
			yin[#yin + 1], it = it, it.home.item
		end
		local top, xin = holds[it.home], {}
		if x == y then
			-- An edge from an item to itself runs to a turn in the next rank and back: two links.
			local turn = item(x.home, { turn = e.line })
			table.insert(x.home.items, turn)
			for part = 1, 2 do
				table.insert(x.home.links, { x = x, y = turn, xin = xin, yin = yin, e = e, len = 1, part = part })
			end
		elseif top == it then
			return nil, "an edge joins a group and a node inside it"
		else
			while x ~= top do
				xin[#xin + 1], x = x, x.home.item
			end
			table.insert(it.home.links, { x = top, y = it, xin = xin, yin = yin, e = e, len = e.length or 1 })
		end
	end
	for _, lv in ipairs(all) do
		rank(lv)
	end
	for _, lv in ipairs(all) do
		for _, k in ipairs(lv.links) do
			local e = k.e
			-- Edges share a port only where they merge into their target, so a line never joins ends
			-- that no edge joins. A start mark has room for one port: its edges split from it, and
			-- end in ports of their own.
			local shares = not e.tail or nil
			if by[e.from].node and by[e.from].node.shape == "start" then
				shares = false
			end
			local xconn = #k.xin > 0 and tunnel(k.x, k.xin, not k.rev, e.tail, e.line, shares) or nil
			local yconn = #k.yin > 0 and tunnel(k.y, k.yin, k.rev or false, e.head, e.line, shares) or nil
			local xarrow, yarrow = not xconn and e.tail, not yconn and e.head
			k.style, k.label, k.labelAtB, k.shares = e.line, e.label, k.rev, shares
			if k.part == 1 then
				k.aArrow, k.bconn = e.tail, { offset = 0 }
			elseif k.part then
				k.aArrow, k.bconn, k.label = e.head, { offset = 2 }, nil
			elseif k.rev then
				k.aArrow, k.aconn, k.bArrow, k.bconn = yarrow, yconn, xarrow, xconn
			else
				k.aArrow, k.aconn, k.bArrow, k.bconn = xarrow, xconn, yarrow, yconn
			end
		end
	end
	for _, lv in ipairs(all) do
		if lv.parent then
			lv.dir = #lv.tunnels == 0 and lv.own or lv.parent.dir
		end
		lv.tb = lv.dir == "TB" or lv.dir == "BT"
		-- The first column that items take: a frame takes a cell, and one more next to a box.
		lv.pad = lv.title and (lv.tb and 2 or 1) or 0
		for _, t in ipairs(lv.tunnels) do
			table.insert(lv.links, t)
		end
		build(lv)
		order(lv)
		for _, it in ipairs(lv.items) do
			if it.node and DOT[it.node.shape] and math.max(#it.up.list, #it.down.list) > 1 then
				return nil, "edges of several kinds at one side of a start or end mark"
			end
		end
	end
	return root
end

-- The side of a level's rectangle that its first layer and its last layer lie on.
local SIDES = {
	TB = { up = "top", down = "bottom" },
	BT = { up = "bottom", down = "top" },
	LR = { up = "left", down = "right" },
	RL = { up = "right", down = "left" },
}

-- The cells between two neighbors of a layer.
local function gap(lv, p, q)
	if lv.tb then
		return (p.pass or q.pass) and ((p.label and q.label) and 2 or 1) or 2
	end
	-- A label of several lines keeps a row free, so that no line of it reads as its neighbor's.
	return ((p.label and p.len > 1) or (q.label and q.len > 1)) and 1 or 0
end

local function upoint(pc)
	return pc.u.x + (pc.up and pc.up.off or pc.u.off)
end

local function vpoint(pc)
	return pc.v.x + (pc.vp and pc.vp.off or pc.v.off)
end

-- Places the items of a layer, in order and apart by their gaps, as near to where each wants to
-- be as the squares of the distances allow: neighbors that would overlap move as one block.
local function settle(lv, layer)
	local blocks, base = {}, 0
	for i, it in ipairs(layer) do
		it.base = base
		local b = { wt = it.wt, sum = it.wt * (it.want - base), first = i, last = i }
		while blocks[1] and blocks[#blocks].sum / blocks[#blocks].wt > b.sum / b.wt do
			local p = table.remove(blocks)
			b.wt, b.sum, b.first = b.wt + p.wt, b.sum + p.sum, p.first
		end
		blocks[#blocks + 1] = b
		base = base + it.len + (layer[i + 1] and gap(lv, it, layer[i + 1]) or 0)
	end
	for _, b in ipairs(blocks) do
		local at = math.floor(b.sum / b.wt + 0.5)
		for i = b.first, b.last do
			layer[i].x = at + layer[i].base
		end
	end
end

local function median(values)
	table.sort(values)
	local n = #values
	return n % 2 == 1 and values[(n + 1) / 2] or (values[n / 2] + values[n / 2 + 1]) / 2
end

-- Moves single items, within the room their neighbors leave and the level's width, to where more
-- of their lines run straight than before: a bend takes a track of its own, and reads worse than a
-- straight line. A line between two lanes counts most, as it does in pull().
---@param lv markdown_style.Level
local function straighten(lv)
	local low, high = math.huge, -math.huge
	for _, layer in ipairs(lv.layers) do
		for _, it in ipairs(layer) do
			low, high = math.min(low, it.x), math.max(high, it.x + it.len)
		end
	end
	local function weight(a, b)
		return a.pass and b.pass and 8 or (a.pass or b.pass) and 2 or 1
	end
	-- The lines of it that would run straight with it at x, weighed.
	local function score(it, x)
		local s = 0
		for _, pc in ipairs(it.ups) do
			s = s + (x + (pc.vp and pc.vp.off or it.off) == upoint(pc) and weight(it, pc.u) or 0)
		end
		for _, pc in ipairs(it.downs) do
			s = s + (x + (pc.up and pc.up.off or it.off) == vpoint(pc) and weight(it, pc.v) or 0)
		end
		return s
	end
	for _ = 1, 4 do
		local moved = false
		for _, layer in ipairs(lv.layers) do
			for i, it in ipairs(layer) do
				local prev, next = layer[i - 1], layer[i + 1]
				local lo = prev and prev.x + prev.len + gap(lv, prev, it) or low
				local hi = (next and next.x - gap(lv, it, next) or high) - it.len
				local best, at = score(it, it.x), it.x
				local function try(x)
					if x >= lo and x <= hi and x ~= at then
						local s = score(it, x)
						if s > best or s == best and at ~= it.x and math.abs(x - it.x) < math.abs(at - it.x) then
							best, at = s, x
						end
					end
				end
				for _, pc in ipairs(it.ups) do
					try(upoint(pc) - (pc.vp and pc.vp.off or it.off))
				end
				for _, pc in ipairs(it.downs) do
					try(vpoint(pc) - (pc.up and pc.up.off or it.off))
				end
				moved = moved or at ~= it.x
				it.x = at
			end
		end
		if not moved then
			break
		end
	end
end

-- Sets x of every item: across the direction, each under the middle of what it joins.
---@param lv markdown_style.Level
local function spread(lv)
	local layers = lv.layers
	for _, layer in ipairs(layers) do
		local x = 0
		for i, it in ipairs(layer) do
			it.x = x
			x = x + it.len + (layer[i + 1] and gap(lv, it, layer[i + 1]) or 0)
		end
	end
	local function pull(l, downward)
		for _, it in ipairs(layers[l]) do
			local wants, lanes = {}, it.pass ~= nil
			for _, pc in ipairs(downward and it.ups or it.downs) do
				if downward then
					wants[#wants + 1] = upoint(pc) - (pc.vp and pc.vp.off or it.off)
					lanes = lanes and pc.u.pass ~= nil
				else
					wants[#wants + 1] = vpoint(pc) - (pc.up and pc.up.off or it.off)
					lanes = lanes and pc.v.pass ~= nil
				end
			end
			if wants[1] then
				-- A box goes under its neighbors, and the lane of a long edge gives way to it.
				it.want, it.wt = median(wants), lanes and 2 or it.pass and 1 or 8
			else
				it.want, it.wt = it.x, 0.001
			end
		end
		settle(lv, layers[l])
	end
	for _ = 1, 3 do
		for l = 2, #layers do
			pull(l, true)
		end
		for l = #layers - 1, 1, -1 do
			pull(l, false)
		end
	end
	for l = 2, #layers do
		pull(l, true)
	end
	-- A lane stands at its end that no other edge shares, so that only the shared end needs a
	-- bend: under a port that fans out, each lane goes over its own target.
	for l = 1, #layers, 2 do
		for _, p in ipairs(layers[l]) do
			local above, below = p.ups[1], p.downs[1]
			local fans = above and above.up and #above.up.pieces > 1
			local joins = below and below.vp and #below.vp.pieces > 1
			if above and (not below or joins or not fans) then
				p.want = upoint(above) - p.off
			else
				p.want = vpoint(below) - p.off
			end
			p.wt = 1
		end
		settle(lv, layers[l])
	end
	straighten(lv)
	local low = math.huge
	for _, layer in ipairs(layers) do
		for _, it in ipairs(layer) do
			low = math.min(low, it.x)
		end
	end
	for _, layer in ipairs(layers) do
		for _, it in ipairs(layer) do
			it.x = it.x - low + lv.pad
		end
	end
end

---@class markdown_style.Net The lines of one gap between layers that share cells: the edges of
---one port, or one edge alone.
---@field top boolean The root is in the layer before the gap.
---@field root markdown_style.Item
---@field port markdown_style.Port?
---@field style string
---@field rx integer Where the root's line runs.
---@field leaves markdown_style.End[]
---@field segs markdown_style.Seg[]
---@field jogs {x: integer, a: markdown_style.Seg, b: markdown_style.Seg}[] The lines along the
---direction that join two runs of the net.
---@field through markdown_style.End? The leaf straight ahead of the root, when leaves lie on both
---sides of it.

---@class markdown_style.End Where a line of a net leaves the gap, at x.
---@field x integer
---@field item markdown_style.Item? The leaf's item. Nil for the root.

---@class markdown_style.Seg A run across the direction, on a track of the gap.
---@field net markdown_style.Net
---@field tops markdown_style.End[] The lines that reach it from the layer before.
---@field bots markdown_style.End[] The lines that leave it for the layer after.
---@field joint integer? A place it reaches with no line to a layer: the root's line or a jog.
---@field jog markdown_style.Seg? The run it continues, which lies on an earlier track.
---@field lo integer
---@field hi integer
---@field after markdown_style.Seg[] The runs that must lie on an earlier track.
---@field track integer?
---@field r integer

-- Routes the lines between layer l and the next: each net runs from its root along the direction,
-- across on a track of its own, and on to its leaves. Returns the cells the gap takes along the
-- direction.
---@param lv markdown_style.Level
---@return integer
local function route(lv, l, r0)
	local nets, by = {}, {}
	for _, u in ipairs(lv.layers[l]) do
		for _, pc in ipairs(u.downs) do
			local key = pc.up or pc.vp or pc
			local net = by[key]
			if not net then
				local top = pc.vp == nil
				net = {
					top = top,
					port = pc.up or pc.vp,
					style = pc.style,
					root = top and u or pc.v,
					rx = top and upoint(pc) or vpoint(pc),
					leaves = {},
					segs = {},
					jogs = {},
				}
				by[key], nets[#nets + 1] = net, net
			end
			table.insert(net.leaves, { x = net.top and vpoint(pc) or upoint(pc), item = net.top and pc.v or u })
		end
	end

	-- A run holds the lines that reach it from the layer before, its tops, and the lines that
	-- leave it for the layer after, its bots. Where a top of one run and a bot of another stand
	-- in one column, the first run must lie on an earlier track, or the two lines would overlap.
	local segs, used = {}, {}
	local function seg(net, tops, bots, joint)
		local s = { net = net, tops = tops, bots = bots, joint = joint, seq = #segs }
		segs[#segs + 1] = s
		table.insert(net.segs, s)
		return s
	end
	for _, net in ipairs(nets) do
		local lo, hi, ahead = net.rx, net.rx, nil
		used[net.rx] = true
		for _, leaf in ipairs(net.leaves) do
			lo, hi, used[leaf.x] = math.min(lo, leaf.x), math.max(hi, leaf.x), true
			ahead = leaf.x == net.rx and leaf or ahead
		end
		if ahead and lo < net.rx and net.rx < hi then
			-- Four lines in one cell would read as a crossing, so each side joins on its own track.
			local left, right = {}, {}
			for _, leaf in ipairs(net.leaves) do
				if leaf.x ~= net.rx then
					table.insert(leaf.x < net.rx and left or right, leaf)
				end
			end
			net.through = ahead
			seg(net, net.top and {} or left, net.top and left or {}, net.rx)
			seg(net, net.top and {} or right, net.top and right or {}, net.rx)
		elseif lo < hi then
			local root = { { x = net.rx } }
			seg(net, net.top and root or net.leaves, net.top and net.leaves or root)
		end
	end

	-- Puts each run on the earliest track its order and its span allow. Returns the count of
	-- tracks, or a run of a ring of runs that each must lie before the next.
	local function assign()
		local before = {}
		for _, s in ipairs(segs) do
			s.lo, s.hi, s.track, s.after = s.joint or math.huge, s.joint or -math.huge, nil, { s.jog }
			for _, t in ipairs(s.tops) do
				before[t.x], s.lo, s.hi = s, math.min(s.lo, t.x), math.max(s.hi, t.x)
			end
		end
		for _, s in ipairs(segs) do
			for _, t in ipairs(s.bots) do
				s.lo, s.hi = math.min(s.lo, t.x), math.max(s.hi, t.x)
				if before[t.x] and before[t.x] ~= s then
					table.insert(s.after, before[t.x])
				end
			end
		end
		table.sort(segs, function(p, q)
			if p.lo ~= q.lo then
				return p.lo < q.lo
			elseif p.hi ~= q.hi then
				return p.hi < q.hi
			end
			return p.seq < q.seq
		end)
		local tracks, left = 0, #segs
		while left > 0 do
			tracks = tracks + 1
			local edge, placed = -math.huge, false
			for _, s in ipairs(segs) do
				local ready = not s.track and s.lo > edge
				for _, p in ipairs(s.after) do
					ready = ready and p.track ~= nil and p.track < tracks
				end
				if ready then
					s.track, edge, placed, left = tracks, s.hi, true, left - 1
				end
			end
			if not placed then
				local s, seen = nil, {}
				for _, waiting in ipairs(segs) do
					s = s or (not waiting.track and waiting or nil)
				end
				while not seen[s] do
					seen[s] = true
					for _, p in ipairs(s.after) do
						if not p.track then
							s = p
							break
						end
					end
				end
				return nil, s
			end
		end
		return tracks
	end

	-- A ring opens where one of its runs splits in two: one run for its tops and a later one for
	-- its bots, joined along the direction in a column that no other line of the gap uses.
	local tracks, ring = assign()
	while ring do
		local at
		-- The nearest free column inside the run, else the nearest outside it. One past the last
		-- item is always free, and the level grows to hold it.
		local d = 0
		while not at do
			for _, x in ipairs({ ring.lo + d, ring.hi - d, ring.hi + d, ring.lo - d }) do
				if not at and not used[x] and x >= lv.pad then
					at = x
				end
			end
			d = d + 1
		end
		used[at], lv.reach = true, math.max(lv.reach, at + 1)
		local rest = seg(ring.net, {}, ring.bots, at)
		rest.jog, ring.bots, ring.joint = ring, {}, at
		table.insert(ring.net.jogs, { x = at, a = ring, b = rest })
		tracks, ring = assign()
	end

	local arrow = false
	for _, net in ipairs(nets) do
		arrow = arrow or (net.port ~= nil and net.port.arrow)
	end
	local lead, tail = 0, arrow and 1 or 0
	if l % 2 == 0 then
		-- After a rank: the cell next to a box holds the arrowhead, or in LR and RL a first dash.
		lead, tail = lv.tb and tail or 1, 0
	elseif not lv.tb and lv.thick[l] > 0 then
		-- In LR and RL a label, like a frame, keeps a dash before the next bend or arrowhead.
		lead = 1
	elseif lv.thick[l] == 0 and tracks > 0 and lv.tracks[l - 1] > 0 then
		-- Edges split in the gap before their lanes and merge in this one. A lane that takes no
		-- cell would let a split touch a merge, and the two would read as one junction.
		lead = 1
	else
		-- Every edge keeps a cell of straight line, which shows its style: between two arrowheads,
		-- and where a dotted or thick line comes in from its lane, in TB and BT, or in LR and RL
		-- when an arrowhead took the first dash. A port's tee is a solid line, and so are bends.
		for _, p in ipairs(lv.layers[l]) do
			local up, down = p.ups[1] and p.ups[1].up, p.downs[1] and p.downs[1].vp
			local styled = p.pass and p.pass.style ~= "solid" and (lv.tb or up and up.arrow)
			if up and up.arrow and down and down.arrow or styled then
				lead = 1
			end
		end
	end
	for _, s in ipairs(segs) do
		s.r = r0 + lead + s.track - 1
	end
	lv.nets[l], lv.tracks[l] = nets, tracks
	return lead + tracks + tail
end

local place

-- Sizes the items of a level, with labels wrapped at limit cells, and the ports on their sides.
---@param lv markdown_style.Level
local function measure(lv, limit)
	local tb = lv.tb
	for _, it in ipairs(lv.items) do
		local w, h
		local ports = math.max(#it.up.list, #it.down.list)
		if it.level then
			place(it.level, limit)
			w, h = it.level.w, it.level.h
		elseif it.turn then
			w, h = tb and 3 or 1, tb and 1 or 3
		elseif DOT[it.node.shape] then
			w, h = 1, 1
		else
			local wide
			it.lines, wide = wrapped(table.concat(it.node.label, "\n"), limit)
			w, h = wide + 4, #it.lines + 2
			if tb then
				w = math.max(w, ports + 2)
			else
				h = math.max(h, ports + 2)
			end
		end
		it.len, it.thick = tb and w or h, tb and h or w

		for _, sd in ipairs({ "up", "down" }) do
			local list, open, free = it[sd].list, {}, {}
			for _, p in ipairs(list) do
				local sum = 0
				for _, pc in ipairs(p.pieces) do
					sum = sum + (sd == "up" and pc.u or pc.v).idx
				end
				p.mean = sum / #p.pieces
			end
			table.sort(list, function(p, q)
				if p.mean ~= q.mean then
					return p.mean < q.mean
				end
				return p.seq < q.seq
			end)
			local blocked = it.level and it.level.blocked[SIDES[lv.dir][sd]] or {}
			for o = it.len > 1 and 1 or 0, math.max(it.len - 2, 0) do
				if not blocked[o] then
					free[#free + 1] = o
				end
			end
			for _, p in ipairs(list) do
				if p.conn then
					p.off = p.conn.offset
				else
					open[#open + 1] = p
				end
			end
			-- Only a frame can lack room, where edges cross it. It grows by a cell for each port.
			while #open > #free do
				free[#free + 1], it.len = it.len - 1, it.len + 1
				it.level[tb and "w" or "h"] = it.len
			end
			for i, p in ipairs(open) do
				p.off = free[math.floor(((2 * i - 1) * #free - 1) / (2 * #open)) + 1]
			end
		end
	end
	for _, layer in ipairs(lv.layers) do
		for _, p in ipairs(layer) do
			if p.label then
				local wide
				p.lines, wide = wrapped(p.label, limit)
				local w = math.max(wide, 1)
				p.len, p.thick = tb and w or #p.lines, tb and #p.lines or w + 2
				p.off = math.floor((p.len - 1) / 2)
			elseif p.pass then
				p.len, p.thick, p.off = 1, 0, 0
			end
		end
	end
end

-- Lays out a level: sets the place of every item and the track of every line, and the size of the
-- whole.
---@param lv markdown_style.Level
function place(lv, limit)
	measure(lv, limit)
	spread(lv)
	local layers, tb = lv.layers, lv.tb
	local tw = lv.title and cells(lv.title)
	local r, since = 0, 0
	lv.nets, lv.thick, lv.tracks = {}, {}, {}
	lv.reach = 0
	for l, layer in ipairs(layers) do
		local border = l == 1 or l == #layers
		local thick = border and lv.title and 1 or 0
		for _, it in ipairs(layer) do
			thick = math.max(thick, it.thick)
		end
		if l == #layers and tw and not tb then
			r = math.max(r, tw + 3)
		end
		for _, it in ipairs(layer) do
			it.r, it.r1 = r, r + (it.pass and thick or it.thick)
		end
		lv.thick[l] = thick
		r = r + thick
		if l < #layers then
			local t = route(lv, l, r)
			-- Two ranks never touch.
			since = l % 2 == 0 and t or since + thick + t
			if l % 2 == 1 and l > 1 and since == 0 then
				t = 1
			end
			r = r + t
		end
	end
	lv.rtot = r

	local etot = math.max(lv.pad, lv.reach)
	for _, layer in ipairs(layers) do
		for _, it in ipairs(layer) do
			etot = math.max(etot, it.x + it.len)
		end
	end
	lv.blocked = { top = {}, bottom = {}, left = {}, right = {} }
	if tw then
		etot = etot + lv.pad
		for _, l in ipairs({ 1, #layers }) do
			for _, p in ipairs(layers[l]) do
				p.conn.offset = p.x
				lv.blocked[SIDES[lv.dir][l == 1 and "up" or "down"]][p.x] = true
			end
		end
		-- The title stands in the top border, clear of the edges that cross it.
		local top, at, clear = lv.blocked.top, 1, false
		while not clear do
			clear = true
			for o = at, at + tw + 1 do
				if top[o] then
					at, clear = o + 1, false
					break
				end
			end
		end
		if tb then
			etot = math.max(etot, at + tw + 3)
		end
		for o = at, at + tw + 1 do
			top[o] = true
		end
		lv.titleAt = at
	end
	lv.w, lv.h = tb and etot or r, tb and r or etot
end

---@param cv markdown_style.Canvas
---@param it markdown_style.Item
local function box(cv, row, col, w, h, it)
	local corners = CORNERS[it.node.shape]
	put(cv, row, col, { g = corners[1] })
	put(cv, row, col + w - 1, { g = corners[2] })
	put(cv, row + h - 1, col, { g = corners[3] })
	put(cv, row + h - 1, col + w - 1, { g = corners[4] })
	for c = col + 1, col + w - 2 do
		stroke(cv, row, c, LEFT + RIGHT, it, "solid")
		stroke(cv, row + h - 1, c, LEFT + RIGHT, it, "solid")
	end
	-- The label goes in when the drawing is used: a drawing with its boxes blank serves every graph
	-- of its shape and sizes.
	local first = row + 1 + math.floor((h - 2 - #it.lines) / 2)
	for r = row + 1, row + h - 2 do
		stroke(cv, r, col, UP + DOWN, it, "solid")
		stroke(cv, r, col + w - 1, UP + DOWN, it, "solid")
		local line = r - first + 1
		put(cv, r, col + 1, { ch = " ", slot = it.lines[line] and { text = it.index, line = line, width = w - 2 } })
		write(cv, r, col + 2, (" "):rep(w - 3))
	end
end

-- Draws a placed level with its top left cell at row0, col0.
---@param lv markdown_style.Level
---@param cv markdown_style.Canvas
local function draw(lv, cv, row0, col0)
	local tb, flip = lv.tb, lv.dir == "BT" or lv.dir == "RL"
	local back, fwd = tb and UP or LEFT, tb and DOWN or RIGHT
	if flip then
		back, fwd = fwd, back
	end
	local prev, nxt = tb and LEFT or UP, tb and RIGHT or DOWN
	local function pos(r, o)
		if flip then
			r = lv.rtot - 1 - r
		end
		if tb then
			return row0 + r, col0 + o
		end
		return row0 + o, col0 + r
	end
	-- A line along the direction. An end that is not capped joins a run across.
	local function along(o, r1, r2, net, st, cap1, cap2)
		for r = r1, r2 do
			local bits = back + fwd
			if r == r1 and not cap1 then
				bits = bits - back
			end
			if r == r2 and not cap2 then
				bits = bits - fwd
			end
			local row, col = pos(r, o)
			stroke(cv, row, col, bits, net, st)
		end
	end
	local function across(r, o1, o2, net, st)
		for o = o1, o2 do
			local row, col = pos(r, o)
			stroke(cv, row, col, (o > o1 and prev or 0) + (o < o2 and nxt or 0), net, st)
		end
	end

	if lv.title then
		local w, h, tw = lv.w, lv.h, cells(lv.title)
		put(cv, row0, col0, { g = "┌" })
		put(cv, row0, col0 + w - 1, { g = "┐" })
		put(cv, row0 + h - 1, col0, { g = "└" })
		put(cv, row0 + h - 1, col0 + w - 1, { g = "┘" })
		for c = 1, w - 2 do
			if c < lv.titleAt or c > lv.titleAt + tw + 1 then
				stroke(cv, row0, col0 + c, LEFT + RIGHT, lv, "solid")
			end
			stroke(cv, row0 + h - 1, col0 + c, LEFT + RIGHT, lv, "solid")
		end
		for r = 1, h - 2 do
			stroke(cv, row0 + r, col0, UP + DOWN, lv, "solid")
			stroke(cv, row0 + r, col0 + w - 1, UP + DOWN, lv, "solid")
		end
		write(cv, row0, col0 + lv.titleAt, " ")
		write(cv, row0, col0 + lv.titleAt + 1, lv.title)
		write(cv, row0, col0 + lv.titleAt + tw + 1, " ")
	end

	for _, it in ipairs(lv.items) do
		local row, col = pos(flip and it.r1 - 1 or it.r, it.x)
		if it.level then
			draw(it.level, cv, row, col)
		elseif it.turn then
			across(it.r, it.x, it.x + 2, it, it.turn)
			along(it.x, it.r, it.r, it, it.turn, true, false)
			along(it.x + 2, it.r, it.r, it, it.turn, true, false)
		elseif DOT[it.node.shape] then
			put(cv, row, col, { g = DOT[it.node.shape] })
		else
			box(cv, row, col, tb and it.len or it.thick, tb and it.thick or it.len, it)
		end
	end

	local function label(p, st)
		local row, col = pos(flip and p.r + p.thick - 1 or p.r, p.x)
		for i, line in ipairs(p.lines) do
			local w = tb and p.len or p.thick
			local space = w - cells(line)
			local before = math.floor(space / 2)
			if not tb and i - 1 == p.off then
				-- The edge runs into its label and out of it, a space away from the text.
				for c = 0, w - 1 do
					if c < before - 1 or c > w - (space - before) then
						stroke(cv, row + p.off, col + c, LEFT + RIGHT, p, st)
					end
				end
				write(cv, row + p.off, col + before - 1, " " .. line .. " ")
			else
				write(cv, row + i - 1, col, (" "):rep(before) .. line .. (" "):rep(space - before))
			end
		end
	end

	---@param net markdown_style.Net
	local function wire(net)
		local root, port, st, rx = net.root, net.port, net.style, net.rx
		local at = net.top and root.r1 or root.r - 1
		if port and port.arrow then
			local row, col = pos(at, rx)
			put(cv, row, col, { g = HEADS[net.top and back or fwd] })
			at = at + (net.top and 1 or -1)
		elseif port and not port.conn and not root.pass and not (root.node and DOT[root.node.shape]) then
			local row, col = pos(net.top and root.r1 - 1 or root.r, rx)
			stroke(cv, row, col, net.top and fwd or back, root.level or root, "solid")
		end
		-- A net with no run is one straight line. With leaves on both sides of the root, the leaf
		-- straight ahead keeps that line.
		local ahead = net.through or not net.segs[1] and net.leaves[1]
		if ahead and net.top then
			along(rx, at, ahead.item.r - 1, net, st, true, true)
		elseif ahead then
			along(rx, ahead.item.r1, at, net, st, true, true)
		end
		for _, s in ipairs(net.segs) do
			across(s.r, s.lo, s.hi, net, st)
			for _, t in ipairs(s.tops) do
				along(t.x, t.item and t.item.r1 or at, s.r, net, st, true, false)
			end
			for _, t in ipairs(s.bots) do
				along(t.x, s.r, t.item and t.item.r - 1 or at, net, st, false, true)
			end
		end
		for _, jog in ipairs(net.jogs) do
			along(jog.x, jog.a.r, jog.b.r, net, st, false, false)
		end
	end

	for l, layer in ipairs(lv.layers) do
		for _, p in ipairs(layer) do
			if p.pass then
				if p.label then
					label(p, p.pass.style)
				end
				along(p.x + p.off, p.r + p.thick, p.r1 - 1, p, p.pass.style, true, true)
			end
		end
		for _, net in ipairs(lv.nets[l] or {}) do
			wire(net)
		end
	end
end

---@class markdown_style.GraphDiagram A graph split into levels, ranked and ordered once, to place at
---each limit that the search tries.
---@field root markdown_style.Level
---@field shape string The graph with no text that wraps and no ids: what placing it reads but those
---texts.
---@field texts string[] The texts that wrap: the label of each node, then of each edge that has one.
---@field edges string The labels of the edges, which a drawing holds as they are.
---@field at integer? The limit that the levels are laid out at now.

---@class markdown_style.Placed What placing a graph of one shape and sizes came to.
---@field w integer The width of the drawing.
---@field edges string? The edge labels that lines holds. Nil before it is drawn.
---@field limit integer? The limit that lines was drawn at. Another limit with the same sizes wraps
---the same, but for a character wider than the limit (#104).
---@field lines markdown_style.VirtLines? The drawing with its boxes blank. Nil when lines would meet
---in one cell.
---@field slots markdown_style.Slot[]?

-- What placing a graph came to, by its shape and the sizes of its texts. Placing reads a text that
-- wraps only by the widest line and the count of lines it wraps to, and drawing writes the label of
-- a node only inside its box, so the width and the drawing are kept by the graph's shape and those
-- sizes. A key typed in a label changes them at a few limits only, and the search for that key lays
-- out only there. In two generations, as mermaid.lua keeps its drawings.
---@type table<string, markdown_style.Placed>
local placed, older, fresh, PLACED = {}, {}, 0, 128

---@param graph markdown_style.Graph
---@return string
local function shape(graph)
	local out = {}
	local function add(...)
		for i = 1, select("#", ...) do
			local v = tostring((select(i, ...)))
			out[#out + 1] = #v .. ":" .. v
		end
	end
	add(graph.direction, #graph.groups, #graph.nodes, #graph.edges)
	-- An edge's ends by place, as prepare finds them: a node before a group of the same id.
	local at = {}
	for gi, g in ipairs(graph.groups) do
		at[g.id] = "g" .. gi
		add(g.label, g.parent, g.direction)
	end
	for i, node in ipairs(graph.nodes) do
		at[node.id] = i
		add(node.shape, node.group)
	end
	for _, e in ipairs(graph.edges) do
		add(at[e.from], at[e.to], e.label ~= nil, e.line, e.head, e.tail, e.length)
	end
	return table.concat(out, " ")
end

-- The widest line and the count of lines of each text that wraps, wrapped at limit, and the
-- widest line of them all.
---@param d markdown_style.GraphDiagram
---@return string
---@return integer
local function sizes(d, limit)
	local out, widest = {}, 0
	for i, text in ipairs(d.texts) do
		local lines, wide = wrapped(text, limit)
		out[i], widest = wide .. "x" .. #lines, math.max(widest, wide)
	end
	return table.concat(out, " "), widest
end

-- The graph split into levels, ranked and ordered. Nil and why for a graph that shows as source:
-- the parser gave none, a line glyph is not 1 cell wide, as with 'ambiwidth' double, or prepare
-- cannot draw it right at any limit.
---@param graph markdown_style.Graph? Nil when the parser read no graph.
---@param why string? Why the parser read no graph.
---@return markdown_style.GraphDiagram?
---@return string?
function M.prepare(graph, why)
	if not graph then
		return nil, why
	elseif #graph.nodes == 0 then
		return nil, "no nodes"
	end
	measured, split = {}, {}
	if wrapsambi ~= vim.o.ambiwidth or wrapsfresh >= WRAPS then
		wraps, wrapsold, wrapsfresh = {}, wrapsambi == vim.o.ambiwidth and wraps or {}, 0
		wrapsambi = vim.o.ambiwidth
	end
	for _, c in ipairs(chars(GLYPHS)) do
		if c[2] ~= 1 then
			return nil, "a line glyph is not 1 cell wide"
		end
	end
	local root
	root, why = prepare(graph)
	if not root then
		return nil, why
	end
	local texts, edges = {}, {}
	for _, node in ipairs(graph.nodes) do
		texts[#texts + 1] = table.concat(node.label, "\n")
	end
	for _, e in ipairs(graph.edges) do
		if e.label then
			texts[#texts + 1] = e.label
			edges[#edges + 1] = #e.label .. ":" .. e.label
		end
	end
	return { root = root, shape = shape(graph), texts = texts, edges = table.concat(edges) }
end

-- Lays the levels out with the labels wrapped at limit cells. Laying out again at another limit sets
-- every place and size anew.
---@param d markdown_style.GraphDiagram
local function layout(d, limit)
	place(d.root, limit)
	d.at = limit
end

-- What placing the graph with its labels wrapped at limit cells came to, laid out only for a shape
-- and sizes not placed before, and the widest line of its labels.
---@param d markdown_style.GraphDiagram
---@return markdown_style.Placed
---@return integer
local function placing(d, limit)
	if fresh >= PLACED then
		placed, older, fresh = {}, placed, 0
	end
	local wrapping, widest = sizes(d, limit)
	local key = table.concat({ vim.o.ambiwidth, d.shape, wrapping }, "\n")
	local p = placed[key] or older[key]
	if not p then
		layout(d, limit)
		p, fresh = { w = d.root.w }, fresh + 1
	end
	placed[key] = p
	return p, widest
end

-- A width that no drawing of the level is narrower than, with the labels wrapped at limit cells:
-- the widest rank, its boxes and the gaps between its items. Lanes count 1 cell, and a level that
-- runs left to right 0. It reads only what prepare gave, so it costs no layout.
---@param lv markdown_style.Level
---@return integer
local function least(lv, limit)
	if not lv.tb then
		return 0
	end
	local most = 0
	for l = 2, #lv.layers, 2 do
		local layer, w = lv.layers[l], 0
		for i, it in ipairs(layer) do
			if i > 1 then
				w = w + gap(lv, layer[i - 1], it)
			end
			if it.level then
				w = w + least(it.level, limit)
			elseif it.node and not DOT[it.node.shape] then
				local _, wide = wrapped(table.concat(it.node.label, "\n"), limit)
				w = w + wide + 4
			else
				w = w + 1
			end
		end
		most = math.max(most, w)
	end
	return most + 2 * lv.pad
end

-- The width of the drawing with the labels wrapped at limit cells, and the widest line of its
-- labels. Only render tells a drawing whose lines would meet in one cell. Given the cells of the
-- window, a drawing that least shows is wider is not laid out, and its width is that bound.
---@param d markdown_style.GraphDiagram
---@param limit integer? The cells a line of a label wraps at. Mermaid wraps a label at about
---200 px, which is some 24 cells, the default.
---@param width integer?
---@return integer
---@return integer
function M.place(d, limit, width)
	limit = limit or 24
	local bound = width and least(d.root, limit)
	if bound and bound > width then
		local _, widest = sizes(d, limit)
		return bound, widest
	end
	local p, widest = placing(d, limit)
	return p.w, widest
end

-- The drawing with the labels wrapped at limit cells, as virt_lines. Nil and why when lines would
-- meet in one cell. A drawing of the same shape, sizes and edge labels is drawn once, and each
-- graph puts its node labels in a copy of the rows that hold them.
---@param d markdown_style.GraphDiagram
---@param limit integer?
---@return markdown_style.VirtLines?
---@return string?
function M.render(d, limit)
	limit = limit or 24
	local p = placing(d, limit)
	if p.edges ~= d.edges or p.limit ~= limit then
		if d.at ~= limit then
			layout(d, limit)
		end
		local cv = canvas(d.root.w, d.root.h)
		draw(d.root, cv, 0, 0)
		p.lines, p.slots, p.edges, p.limit = nil, nil, d.edges, limit
		if not cv.bad then
			p.lines, p.slots = render(cv)
		end
	end
	if not p.lines then
		return nil, "two lines meet in one cell"
	end
	local lines = vim.list_slice(p.lines)
	for _, s in ipairs(p.slots) do
		local texts, _, widths = wrapped(d.texts[s.text], limit)
		local line, space = texts[s.line], s.width - widths[s.line]
		local before = math.floor(space / 2)
		if lines[s.row] == p.lines[s.row] then
			lines[s.row] = vim.list_slice(lines[s.row])
		end
		lines[s.row][s.chunk] = { (" "):rep(before) .. line .. (" "):rep(space - before) }
	end
	return lines
end

return M
