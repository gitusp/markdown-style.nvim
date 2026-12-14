-- Places the pads of an enlarged heading (design.md 空きセルと予約行, 折り返し). Pure: no nvim state.
local M = {}

-- round(g × w) for g = percent / 100, rounding half up.
function M.scaled(percent, w)
	return math.floor((percent * w + 50) / 100)
end

---@class markdown_style.Rows The room a window gives a heading, in the cells nvim draws.
---@field first integer The cells the units have on the first row.
---@field next integer The cells of a continuation row.
---@field breaks boolean Whether the heading may break into segments.

---@class markdown_style.Plan
---@field percent integer
---@field pads integer[] The spaces after each unit, by unit index.
---@field rows integer The screen rows the line takes.

-- The pads that put the k-th drawn unit of each run at round(g × W) cells from the run's first
-- column. nvim wraps a line in the cells it draws, so a hidden unit takes none. Plain units split a
-- segment into runs. A plain unit gets no pad: its cells stay at 1x. A segment
-- breaks before a unit that does not fit: the pad of the unit before it grows to fill the row and
-- one whole continuation row, the next segment's reserved row. With 'linebreak', it breaks after
-- the row's last unit that nvim may break after, if any: nvim fills the row after that unit, and
-- its pad is the reserved row. A heading with an unprintable unit does not break (design.md
-- 折り返し). Returns nil when a unit does not fit an empty row, the heading must break and may
-- not, or the heading draws unprintable units and no other unit.
---@param units markdown_style.Unit[]
---@param rows markdown_style.Rows
---@return markdown_style.Plan?
function M.plan(units, percent, rows)
	local scales, unprintable = false, false
	for _, u in ipairs(units) do
		scales = scales or u.w > 0 and not u.plain
		unprintable = unprintable or u.unprintable
	end
	if unprintable and not scales then
		return nil
	end
	local breaks = rows.breaks and not unprintable
	local pads = {}
	local row, room, used, drawn = 0, rows.first, 0, 0
	local last_break
	local i = 1
	while units[i] do
		local u = units[i]
		local scaled = u.w > 0 and not u.plain
		local pad = scaled and M.scaled(percent, drawn + u.w) - M.scaled(percent, drawn) - u.w or 0
		if u.w + pad > room then
			if not breaks or used == 0 then
				return nil
			end
			if last_break then
				-- nvim counts the pads in the word after last_break, so the reserved row in them pushes
				-- the word past the row's end.
				pads[last_break] = rows.next
				i = last_break + 1
			else
				pads[i - 1] = pads[i - 1] + room + rows.next
			end
			row, room, used, drawn, last_break = row + 2, rows.next, 0, 0, nil
		else
			pads[i] = pad
			room, used, drawn = room - u.w - pad, used + u.w + pad, u.plain and 0 or drawn + u.w
			if u.brk then
				last_break = i
			end
			i = i + 1
		end
	end
	return { percent = percent, pads = pads, rows = row + 1 }
end

-- The plan at the largest percent from `percent` down to 101 that keeps the heading on one row
-- (design.md 折り返し, 1 行に縮める).
---@param units markdown_style.Unit[]
---@param rows markdown_style.Rows
---@return markdown_style.Plan?
function M.shrink(units, percent, rows)
	local one = { first = rows.first, next = rows.next, breaks = false }
	for p = percent, 101, -1 do
		local fit = M.plan(units, p, one)
		if fit then
			return fit
		end
	end
end

return M
