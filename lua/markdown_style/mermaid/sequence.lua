-- Draws a mermaid sequenceDiagram with box-drawing lines, as pipe_table draws a table: a box per
-- participant at the top and at the bottom, a lifeline under each, and a band of rows per message,
-- in the order of the source.
local style = require("markdown_style.style")
local wrap = require("markdown_style.mermaid.wrap").wrap

local M = {}

---@class markdown_style.sequence.Char
---@field s string
---@field w integer The cells it takes.

---@alias markdown_style.sequence.Text string A label, its lines joined by "\n" at its `<br>`s.

---@alias markdown_style.sequence.Lines markdown_style.sequence.Char[][] A text's lines as drawn.

---@class markdown_style.sequence.Participant
---@field label markdown_style.sequence.Text
---@field actor boolean

---@alias markdown_style.sequence.Head "none"|"arrow"|"cross"|"open"

---@class markdown_style.sequence.Message
---@field kind "message"
---@field from integer The index of a participant.
---@field to integer
---@field dashed boolean
---@field head markdown_style.sequence.Head
---@field text markdown_style.sequence.Text

---@class markdown_style.sequence.Note
---@field kind "note"
---@field side "left"|"right"|"over"
---@field first integer
---@field last integer Past first only for `over A,B`.
---@field text markdown_style.sequence.Text

-- `+` and `-` on a message's arrow add one after it: `+` activates the receiver, `-` deactivates
-- the sender.
---@class markdown_style.sequence.Activation
---@field kind "activate"|"deactivate"
---@field who integer

---@class markdown_style.sequence.Section
---@field label markdown_style.sequence.Text `loop [x]` on a block's first section, `[x]` on the others.
---@field events markdown_style.sequence.Event[]

---@class markdown_style.sequence.Block
---@field kind "block"
---@field sections markdown_style.sequence.Section[]

---@alias markdown_style.sequence.Event
---| markdown_style.sequence.Message
---| markdown_style.sequence.Note
---| markdown_style.sequence.Activation
---| markdown_style.sequence.Block

---@class markdown_style.sequence.Diagram
---@field participants markdown_style.sequence.Participant[] In the order of their lifelines.
---@field events markdown_style.sequence.Event[]

---@class markdown_style.sequence.Span The lifelines that an event's rows reach: the leftmost and
---the rightmost, and the cells the rows take past each.
---@field lo integer
---@field hi integer
---@field left integer
---@field right integer

---@class markdown_style.sequence.Plan The columns, with the texts wrapped at one limit.
---@field fit fun(text: markdown_style.sequence.Text): markdown_style.sequence.Lines
---@field limit integer? The cells a line of a text wraps at. Nil keeps the lines of the source.
---@field widest integer The widest line of any text, as fit wraps it.
---@field x integer[] The column of each participant's lifeline.
---@field boxes {left: integer, right: integer}[] The cells of each participant's box on either side
---of its lifeline.
---@field frames table<markdown_style.sequence.Block, markdown_style.sequence.Span> Each block's
---frame, its left and right counted from the lifelines lo and hi to its borders.
---@field width integer

---@class markdown_style.sequence.Cell
---@field dirs integer The directions its lines leave it: the sum of UP, DOWN, LEFT and RIGHT.
---@field heavy boolean? On a lifeline while its participant is active.
---@field dashed boolean?
---@field round boolean?
---@field glyph string? An arrowhead, over the lines.
---@field text string? Over everything. "" in the second cell of a wide char.

local UP, DOWN, LEFT, RIGHT = 1, 2, 4, 8

-- Box-drawing glyphs by their cell's dirs.
local LIGHT = { "│", "│", "│", "─", "┘", "┐", "┤", "─", "└", "┌", "├", "─", "┴", "┬", "┼" }
local DASHED = { "┆", "┆", "┆", "┄", nil, nil, nil, "┄", nil, nil, nil, "┄" }
local ROUND = { [5] = "╯", [6] = "╮", [9] = "╰", [10] = "╭" }
local HEAVY = { "┃", "┃", "┃", nil, nil, nil, "┨", nil, nil, nil, "┠", nil, "┸", "┰", "╂" }
-- The heads by the way they point: right, then left.
local HEADS = { arrow = { "▶", "◀" }, cross = { "╳", "╳" }, open = { "▷", "◁" } }

local GLYPHS = {}
for _, set in ipairs({ LIGHT, DASHED, ROUND, HEAVY, HEADS.arrow, HEADS.cross, HEADS.open }) do
	for _, g in pairs(set) do
		GLYPHS[#GLYPHS + 1] = g
	end
end

-- The blocks, and the statements that start their other sections.
local BLOCKS = { loop = true, alt = true, opt = true, par = true, critical = true, ["break"] = true }
local SECTIONS = { ["else"] = "alt", ["and"] = "par", option = "critical" }

-- The cells between two participants' boxes.
local SPACE = 2

-- The arrows of messages. Of two that start alike, the longer comes first.
local ARROWS = {
	{ "-->>", true, "arrow" },
	{ "->>", false, "arrow" },
	{ "-->", true, "none" },
	{ "--x", true, "cross" },
	{ "--)", true, "open" },
	{ "->", false, "none" },
	{ "-x", false, "cross" },
	{ "-)", false, "open" },
}

-- The words that start a statement other than a message in mermaid's grammar, and the ones drawn.
local KEYWORDS = {
	participant = true,
	actor = true,
	create = false,
	destroy = false,
	box = false,
	loop = true,
	rect = true,
	opt = true,
	alt = true,
	["else"] = true,
	par = true,
	["and"] = true,
	critical = true,
	option = true,
	["break"] = true,
	["end"] = true,
	links = false,
	link = false,
	properties = false,
	details = false,
	note = true,
	activate = true,
	deactivate = true,
	title = false,
	acctitle = false,
	accdescr = false,
	autonumber = true,
	off = false,
	over = false,
	sequencediagram = false,
}

---@param line markdown_style.sequence.Char[]
local function length(line)
	local w = 0
	for _, ch in ipairs(line) do
		w = w + ch.w
	end
	return w
end

---@param lines markdown_style.sequence.Lines
local function measure(lines)
	local widest = 0
	for _, line in ipairs(lines) do
		widest = math.max(widest, length(line))
	end
	return widest
end

-- A label with each line trimmed, or nil when it holds markup other than `<br>`, or a char that
-- takes no cell.
---@return markdown_style.sequence.Text?
local function text(s)
	if s:find("%c") then
		return nil
	end
	s = s:gsub("<[bB][rR]%s*/?>", "\n")
	if s:find("</?%a") then
		return nil
	end
	local lines = vim.split(s, "\n", { plain = true })
	for i, line in ipairs(lines) do
		lines[i] = vim.trim(line)
		for _, ch in ipairs(vim.fn.split(lines[i], [[\zs]])) do
			if vim.api.nvim_strwidth(ch) == 0 then
				return nil
			end
		end
	end
	return table.concat(lines, "\n")
end

-- The lines of a text, each wrapped at cap cells, or as the source has them with no cap. An empty
-- text has no line.
---@param t markdown_style.sequence.Text
---@param cap integer?
---@return markdown_style.sequence.Lines
local function split(t, cap)
	local out = {}
	if t ~= "" then
		for i, line in ipairs(cap and wrap(t, cap) or vim.split(t, "\n", { plain = true })) do
			out[i] = {}
			for _, ch in ipairs(vim.fn.split(line, [[\zs]])) do
				out[i][#out[i] + 1] = { s = ch, w = vim.api.nvim_strwidth(ch) }
			end
		end
	end
	return out
end

-- A participant's name as mermaid reads one, or nil. It is the label of a participant with no `as`.
local function name(s)
	s = vim.trim(s)
	if s == "" or s:find('[<>=+:,;"@{}]') or s:find("^%-") or s:find("%-$") or s:find("%-[xX)]") then
		return nil
	end
	return text(s) and s
end

-- The sender, the arrow, and the receiver of a message's statement, before its `:`.
local function arrow(head)
	for p in head:gmatch("()%-") do
		for _, a in ipairs(ARROWS) do
			if head:sub(p, p + #a[1] - 1):lower() == a[1] then
				return head:sub(1, p - 1), a, head:sub(p + #a[1])
			end
		end
	end
end

-- Whether the block has rows for its frame to hold.
---@param block markdown_style.sequence.Block
local function drawn(block)
	for _, section in ipairs(block.sections) do
		for _, ev in ipairs(section.events) do
			if ev.kind ~= "activate" and ev.kind ~= "deactivate" then
				return true
			end
		end
	end
	return false
end

---@param src string[]
---@return markdown_style.sequence.Diagram?
local function parse(src)
	if src[1] ~= "sequenceDiagram" then
		return nil
	end
	---@type markdown_style.sequence.Diagram
	local d = { participants = {}, events = {} }
	local ids = {} ---@type table<string, integer>
	-- The blocks open at a statement, the innermost last, each with the events of its last section.
	-- A rect only colors its rows, so it opens no block and its events go to the block around it.
	local open = { { kind = "sequenceDiagram", events = d.events } }
	local function add(ev)
		local events = open[#open].events
		events[#events + 1] = ev
	end
	local active = {} ---@type table<integer, integer>
	-- The number of the next message, while autonumber is on.
	local number, step, messages = nil, 1, 0
	local function activation(kind, who)
		active[who] = (active[who] or 0) + (kind == "activate" and 1 or -1)
		add({ kind = kind, who = who })
		return active[who] >= 0
	end
	local function participant(id)
		if not ids[id] then
			-- Each id passed name(), which reads its text.
			local t = text(id)
			---@cast t -nil
			d.participants[#d.participants + 1] = { label = t, actor = false }
			ids[id] = #d.participants
		end
		return ids[id]
	end
	for k = 2, #src do
		local line = src[k]
		-- `;` ends a statement and `#` starts a comment or an entity: mermaid's, not drawn.
		if line:find("[#;]") then
			return nil
		end
		local kw, after = line:match("^(%a+)(.*)$")
		kw = kw and not after:find("^[%w_]") and kw:lower() or nil
		if kw and KEYWORDS[kw] == nil then
			kw = nil
		end
		if kw == "participant" or kw == "actor" then
			local id, shown = after:match("^%s*(.-)%s+[aA][sS]%s+(.*)$")
			id = name(id or after)
			if not id then
				return nil
			end
			if shown or not ids[id] then
				local t = text(shown or id)
				if not t then
					return nil
				end
				local i = ids[id] or #d.participants + 1
				ids[id] = i
				d.participants[i] = { label = t, actor = kw == "actor" }
			end
		elseif kw == "note" then
			local where, raw = after:match("^%s+([^:]*):(.*)$")
			local side, who
			for _, s in ipairs({ "left of", "right of", "over" }) do
				if where and where:lower():find("^" .. s .. "%s") then
					side, who = s:match("%a+"), where:sub(#s + 1)
				end
			end
			local first, last = (who or ""):match("^([^,]*),([^,]*)$")
			if side ~= "over" or not first then
				first, last = who, who
			end
			first, last = first and name(first), last and name(last)
			local t = first and last and not raw:lower():find("^n?o?wrap") and text(raw)
			if not t then
				return nil
			end
			first, last = participant(first), participant(last)
			add({
				kind = "note",
				side = side,
				first = math.min(first, last),
				last = math.max(first, last),
				text = t,
			})
		elseif BLOCKS[kw] or SECTIONS[kw] then
			local cond = vim.trim(after)
			local t = text((BLOCKS[kw] and kw or "") .. (cond ~= "" and " [" .. cond .. "]" or ""))
			if not t or SECTIONS[kw] and open[#open].kind ~= SECTIONS[kw] then
				return nil
			end
			local section = { label = t, events = {} }
			if BLOCKS[kw] then
				local block = { kind = "block", sections = { section } }
				add(block)
				open[#open + 1] = { kind = kw, block = block, events = section.events }
			else
				local top = open[#open]
				top.block.sections[#top.block.sections + 1] = section
				top.events = section.events
			end
		elseif kw == "activate" or kw == "deactivate" then
			local who = ids[name(after) or ""]
			if not who or not activation(kw, who) then
				return nil
			end
		elseif kw == "autonumber" then
			local first, by = after:match("^%s*(%d*)%s*(%d*)$")
			-- Whether mermaid counts the messages before a bare autonumber is not known: nil.
			if not first or first == "" and (by ~= "" or messages > 0) then
				return nil
			end
			number, step = tonumber(first) or number or 1, tonumber(by) or step
		elseif kw == "rect" then
			open[#open + 1] = { kind = kw, events = open[#open].events }
		elseif kw == "end" then
			local top = table.remove(open)
			if #open == 0 or vim.trim(after) ~= "" or top.block and not drawn(top.block) then
				return nil
			end
		elseif kw then
			return nil
		else
			local colon = line:find(":", 1, true)
			local raw = colon and line:sub(colon + 1) or ""
			local from, a, to = arrow(colon and line:sub(1, colon - 1) or "")
			local mark = to and to:match("^%s*([+-]?)")
			from, to = from and name(from), to and name((to:gsub("^%s*[+-]", "")))
			local wraps = raw:lower():find("^n?o?wrap")
			if number then
				raw, number = number .. ". " .. vim.trim(raw), number + step
			end
			messages = messages + 1
			local t = from and to and not wraps and text(raw)
			if not t then
				return nil
			end
			from, to = participant(from), participant(to)
			add({ kind = "message", from = from, to = to, dashed = a[2], head = a[3], text = t })
			local kind = mark == "+" and "activate" or mark == "-" and "deactivate"
			if kind and not activation(kind, kind == "activate" and to or from) then
				return nil
			end
		end
	end
	return #open == 1 and #d.participants > 0 and d or nil
end

---@param a markdown_style.sequence.Span?
---@param b markdown_style.sequence.Span?
---@return markdown_style.sequence.Span?
local function merge(a, b)
	if not a or not b then
		return a or b
	end
	local s = { lo = math.min(a.lo, b.lo), hi = math.max(a.hi, b.hi), left = 0, right = 0 }
	for _, t in ipairs({ a, b }) do
		s.left = t.lo == s.lo and math.max(s.left, t.left) or s.left
		s.right = t.hi == s.hi and math.max(s.right, t.right) or s.right
	end
	return s
end

-- The columns of the diagram with its texts wrapped at limit cells. Each lifeline stands as far
-- left as the boxes and the rows between it and the lifelines on its left allow.
---@param d markdown_style.sequence.Diagram
---@param limit integer?
---@return markdown_style.sequence.Plan
local function place(d, limit)
	local wrapped, widest = {}, 0
	local function fit(t)
		if not wrapped[t] then
			wrapped[t] = split(t, limit)
			widest = math.max(widest, measure(wrapped[t]))
		end
		return wrapped[t]
	end
	local n = #d.participants
	-- need[j] holds {i, c} with i < j: lifeline j stands at least c cells right of lifeline i.
	local need = {}
	for j = 1, n do
		need[j] = {}
	end
	local function apart(i, j, c)
		if i >= 1 and j <= n then
			need[j][#need[j] + 1] = { i, c }
		end
	end
	-- Rows that reach past a lifeline leave a blank cell before the next one.
	local function clear(s)
		apart(s.lo - 1, s.lo, s.left + 2)
		apart(s.hi, s.hi + 1, s.right + 2)
		return s
	end
	local boxes = {}
	for i, p in ipairs(d.participants) do
		local w = measure(fit(p.label)) + 4
		boxes[i] = { left = math.floor((w - 1) / 2), right = w - 1 - math.floor((w - 1) / 2) }
		apart(i - 1, i, (boxes[i - 1] and boxes[i - 1].right or 0) + SPACE + 1 + boxes[i].left)
	end
	local frames = {}
	---@param ev markdown_style.sequence.Event
	---@return markdown_style.sequence.Span?
	local function span(ev)
		if ev.kind == "activate" or ev.kind == "deactivate" then
			return nil
		elseif ev.kind == "block" then
			local s, w = nil, 0
			for _, section in ipairs(ev.sections) do
				for _, e in ipairs(section.events) do
					s = merge(s, span(e))
				end
				w = math.max(w, measure(fit(section.label)))
			end
			---@cast s -nil
			local f = { lo = s.lo, hi = s.hi, left = s.left + 2, right = s.right + 2 }
			-- The top border holds the label: ┌─ label ─┐.
			if f.lo == f.hi then
				f.right = math.max(f.right, w + 5 - f.left)
			else
				apart(f.lo, f.hi, w + 5 - f.left - f.right)
			end
			frames[ev] = f
			return clear(f)
		end
		local w = measure(fit(ev.text))
		if ev.kind == "note" then
			if ev.side == "left" then
				return clear({ lo = ev.first, hi = ev.first, left = w + 5, right = 0 })
			elseif ev.side == "right" then
				return clear({ lo = ev.first, hi = ev.first, left = 0, right = w + 5 })
			elseif ev.first == ev.last then
				local left = math.floor((w + 3) / 2)
				return clear({ lo = ev.first, hi = ev.first, left = left, right = w + 3 - left })
			end
			apart(ev.first, ev.last, w - 1)
			return clear({ lo = ev.first, hi = ev.last, left = 2, right = 2 })
		elseif ev.from == ev.to then
			return clear({ lo = ev.from, hi = ev.from, left = 0, right = w > 0 and w + 4 or 3 })
		end
		local lo, hi = math.min(ev.from, ev.to), math.max(ev.from, ev.to)
		apart(lo, hi, w + 3)
		return clear({ lo = lo, hi = hi, left = 0, right = 0 })
	end
	local all
	for _, ev in ipairs(d.events) do
		all = merge(all, span(ev))
	end
	local x = { math.max(boxes[1].left, all and all.lo == 1 and all.left or 0) }
	for j = 2, n do
		x[j] = 0
		for _, c in ipairs(need[j]) do
			x[j] = math.max(x[j], x[c[1]] + c[2])
		end
	end
	local right = math.max(boxes[n].right, all and all.hi == n and all.right or 0)
	return {
		fit = fit,
		limit = limit,
		widest = widest,
		x = x,
		boxes = boxes,
		frames = frames,
		width = x[n] + right + 1,
	}
end

---@param rows table<integer, table<integer, markdown_style.sequence.Cell>>
---@return markdown_style.sequence.Cell
local function cell(rows, r, c)
	rows[r] = rows[r] or {}
	rows[r][c] = rows[r][c] or { dirs = 0 }
	return rows[r][c]
end

local function join(x, dir)
	if math.floor(x.dirs / dir) % 2 == 0 then
		x.dirs = x.dirs + dir
	end
end

local function hline(rows, r, from, to, dashed)
	for c = from, to do
		local x = cell(rows, r, c)
		x.dashed = x.dashed or dashed
		if c > from then
			join(x, LEFT)
		end
		if c < to then
			join(x, RIGHT)
		end
	end
end

local function vline(rows, c, from, to, dashed)
	for r = from, to do
		local x = cell(rows, r, c)
		x.dashed = x.dashed or dashed
		if r > from then
			join(x, UP)
		end
		if r < to then
			join(x, DOWN)
		end
	end
end

local function rect(rows, top, left, bottom, right, round)
	hline(rows, top, left, right)
	hline(rows, bottom, left, right)
	vline(rows, left, top, bottom)
	vline(rows, right, top, bottom)
	for _, corner in ipairs({ { top, left }, { top, right }, { bottom, left }, { bottom, right } }) do
		cell(rows, corner[1], corner[2]).round = round
	end
end

---@param line markdown_style.sequence.Char[]
local function write(rows, r, c, line)
	for _, ch in ipairs(line) do
		cell(rows, r, c).text = ch.s
		if ch.w == 2 then
			cell(rows, r, c + 1).text = ""
		end
		c = c + ch.w
	end
end

-- Writes the line centered between the columns left and right, and blanks the cell on each side of
-- it, where a line it crosses stops.
---@param line markdown_style.sequence.Char[]
local function center(rows, r, left, right, line)
	local w = length(line)
	local c = left + 1 + math.floor((right - left - 1 - w) / 2)
	cell(rows, r, c - 1).text = " "
	cell(rows, r, c + w).text = " "
	write(rows, r, c, line)
end

---@param at markdown_style.sequence.Cell
local function glyph(at)
	local dirs = at.dirs
	return at.heavy and HEAVY[dirs] or at.round and ROUND[dirs] or at.dashed and DASHED[dirs] or LIGHT[dirs]
end

local function push(chunks, s, hl)
	local last = chunks[#chunks]
	if last and last[2] == hl then
		last[1] = last[1] .. s
	else
		chunks[#chunks + 1] = { s, hl }
	end
end

---@param d markdown_style.sequence.Diagram
---@param plan markdown_style.sequence.Plan
---@return markdown_style.VirtLines
local function render(d, plan)
	local rows = {}
	local x, fit, limit = plan.x, plan.fit, plan.limit
	-- A text whose room the columns fixed wraps to fill the room, where that is wider than the limit.
	local function refit(t, room)
		return limit and room > limit and split(t, room) or fit(t)
	end
	local tall = 1
	for _, p in ipairs(d.participants) do
		tall = math.max(tall, #fit(p.label))
	end
	local function boxes(top)
		for i, p in ipairs(d.participants) do
			local left, right = x[i] - plan.boxes[i].left, x[i] + plan.boxes[i].right
			rect(rows, top, left, top + tall + 1, right, p.actor)
			local lines = fit(p.label)
			local first = top + 1 + math.floor((tall - #lines) / 2)
			for k, line in ipairs(lines) do
				center(rows, first + k - 1, left, right, line)
			end
		end
	end
	boxes(0)
	local r = tall + 2
	-- The rows inside the boxes of notes over each lifeline, where it does not show.
	local covers = {}
	-- The rows of each lifeline's activations, and the count and first row of the open ones. An
	-- activation starts and ends at the last row of the event before it, as mermaid's box does.
	local heavy, active, since = {}, {}, {}
	for i = 1, #x do
		covers[i], heavy[i], active[i] = {}, {}, 0
	end
	local function draw(events)
		for _, ev in ipairs(events) do
			local a, b = x[ev.from], x[ev.to]
			local lines = ev.kind == "message" and a ~= b and refit(ev.text, math.abs(b - a) - 3)
				or ev.kind == "note" and ev.first < ev.last and refit(ev.text, x[ev.last] - x[ev.first] + 1)
				or ev.text and fit(ev.text)
			if ev.kind == "activate" then
				active[ev.who] = active[ev.who] + 1
				since[ev.who] = active[ev.who] == 1 and math.max(r - 1, tall + 2) or since[ev.who]
			elseif ev.kind == "deactivate" then
				active[ev.who] = active[ev.who] - 1
				if active[ev.who] == 0 then
					heavy[ev.who][#heavy[ev.who] + 1] = { since[ev.who], r - 1 }
				end
			elseif ev.kind == "block" then
				local f = plan.frames[ev]
				local left, right = x[f.lo] - f.left, x[f.hi] + f.right
				local top = r
				for k, section in ipairs(ev.sections) do
					hline(rows, r, left, right, k > 1)
					local label = refit(section.label, right - left - 5)
					for j, line in ipairs(label) do
						cell(rows, r + j - 1, left + 2).text = " "
						cell(rows, r + j - 1, left + 3 + length(line)).text = " "
						write(rows, r + j - 1, left + 3, line)
					end
					r = r + math.max(1, #label)
					draw(section.events)
				end
				hline(rows, r, left, right)
				vline(rows, left, top, r)
				vline(rows, right, top, r)
				r = r + 1
			elseif ev.kind == "note" then
				local w = measure(lines)
				local left = ev.side == "left" and x[ev.first] - w - 5
					or ev.side == "right" and x[ev.first] + 2
					or ev.first == ev.last and x[ev.first] - math.floor((w + 3) / 2)
					or x[ev.first] - 2
				local right = ev.side == "over" and ev.first < ev.last and x[ev.last] + 2 or left + w + 3
				local bottom = r + #lines + 1
				rect(rows, r, left, bottom, right)
				for k, line in ipairs(lines) do
					center(rows, r + k, left, right, line)
				end
				if ev.side == "over" then
					for i = ev.first, ev.last do
						covers[i][#covers[i] + 1] = { r + 1, bottom - 1 }
					end
				end
				r = bottom + 1
			elseif a == b then
				local h = math.max(2, #lines)
				hline(rows, r, a, a + 3, ev.dashed)
				vline(rows, a + 3, r, r + h - 1, ev.dashed)
				hline(rows, r + h - 1, a + 1, a + 3, ev.dashed)
				if ev.head ~= "none" then
					cell(rows, r + h - 1, a + 1).glyph = HEADS[ev.head][2]
				end
				for k, line in ipairs(lines) do
					write(rows, r + k - 1, a + 5, line)
				end
				r = r + h
			else
				for _, line in ipairs(lines) do
					center(rows, r, math.min(a, b), math.max(a, b), line)
					r = r + 1
				end
				local tip = a < b and b - 1 or b + 1
				hline(rows, r, math.min(a, tip), math.max(a, tip), ev.dashed)
				if ev.head ~= "none" then
					cell(rows, r, tip).glyph = HEADS[ev.head][a < b and 1 or 2]
				end
				r = r + 1
			end
		end
	end
	draw(d.events)
	boxes(r)
	for i = 1, #x do
		local from = tall + 1
		for _, c in ipairs(covers[i]) do
			vline(rows, x[i], from, c[1] - 1)
			from = c[2] + 1
		end
		vline(rows, x[i], from, r)
		if active[i] > 0 then
			heavy[i][#heavy[i] + 1] = { since[i], r - 1 }
		end
		for _, h in ipairs(heavy[i]) do
			for row = h[1], h[2] do
				cell(rows, row, x[i]).heavy = true
			end
		end
	end
	local out = {}
	for row = 0, r + tall + 1 do
		local chunks = {}
		for c = 0, plan.width - 1 do
			local s, hl = " ", nil
			local at = rows[row] and rows[row][c]
			if at and at.text then
				s = at.text
			elseif at and at.glyph then
				s, hl = at.glyph, style.mermaid_rule
			elseif at and at.dirs > 0 then
				s, hl = glyph(at), style.mermaid_rule
			end
			push(chunks, s, hl)
		end
		out[#out + 1] = chunks
	end
	return out
end

-- The diagram read to place, or nil when it must show as source.
---@param src string[] The statements, the header first: no front matter, blank or %% lines, trimmed.
---@return markdown_style.sequence.Diagram?
function M.prepare(src)
	for _, g in ipairs(GLYPHS) do
		if vim.api.nvim_strwidth(g) ~= 1 then
			return nil
		end
	end
	return parse(src)
end

-- The width of the drawing with its texts wrapped at limit cells, and the widest line of its texts.
---@param d markdown_style.sequence.Diagram
---@param limit integer? The cells a line of a text wraps at. Nil wraps a text only at its `<br>`s.
---@return integer
---@return integer
function M.place(d, limit)
	local plan = place(d, limit)
	return plan.width, plan.widest
end

-- The drawing with its texts wrapped at limit cells, as virt_lines.
---@param d markdown_style.sequence.Diagram
---@param limit integer?
---@return markdown_style.VirtLines
function M.render(d, limit)
	return render(d, place(d, limit))
end

return M
