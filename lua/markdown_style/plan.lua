-- Places the pads of an enlarged heading (design.md 空きセルと予約行, 折り返し). Pure: no nvim state.
local M = {}

-- round(g × w) for g = percent / 100, rounding half up.
function M.scaled(percent, w)
	return math.floor((percent * w + 50) / 100)
end

---@class markdown_style.Rows The room a window gives a heading, in the columns nvim wraps in.
---@field first integer The columns the units have on the first row.
---@field next integer The columns of a continuation row.
---@field breaks boolean Whether the heading may break into segments.

---@class markdown_style.Plan
---@field percent integer
---@field pads integer[] The spaces after each unit, by unit index.
---@field rows integer The screen rows the line takes.
---@field segments integer[] The first unit of each segment.
---@field cols table<integer, integer[]> For each drawn unit but an unprintable one, by unit index:
---{row, col}, the screen row in the line and the cell from its run's first column.

-- The pads that put the k-th drawn unit of each run at round(g × W) cells from the run's first
-- column. A run is a segment, or the part of it between unprintable units: their cells stay at 1x,
-- with no pad. A segment breaks before a unit that does not fit: the pad of the unit before it
-- grows to fill the row and one whole continuation row, the next segment's reserved row. A heading
-- with an unprintable unit does not break: a tab's stops count the pads before it, so the plan
-- cannot know where nvim wraps. Returns nil when a unit does not fit an empty row, the heading
-- must break and may not, or the heading draws unprintable units and no other unit.
---@param units markdown_style.Unit[]
---@param rows markdown_style.Rows
---@return markdown_style.Plan?
function M.plan(units, percent, rows)
	local pads, cols, segments = {}, {}, {}
	local last_drawn, scales, unprintable = 0, false, false
	for i, u in ipairs(units) do
		if u.w > 0 then
			last_drawn = i
			scales = scales or not u.unprintable
		end
		unprintable = unprintable or u.unprintable
	end
	if unprintable and not scales then
		return nil
	end
	local breaks = rows.breaks and not unprintable
	local row, room, used, drawn = 0, rows.first, 0, 0
	for i, u in ipairs(units) do
		local scaled = u.w > 0 and not u.unprintable
		local pad = scaled and M.scaled(percent, drawn + u.w) - M.scaled(percent, drawn) - u.w or 0
		if u.v + pad > room then
			if i > last_drawn then
				-- Only hidden units are left. nvim wraps them onto rows that draw nothing, so they need
				-- no reserved row.
				if rows.next <= 0 then
					return nil
				end
				local rest = 0
				for j = i, #units do
					rest = rest + units[j].v
				end
				return {
					percent = percent,
					pads = pads,
					rows = row + 1 + math.ceil((rest - room) / rows.next),
					segments = segments,
					cols = cols,
				}
			end
			if not breaks or used == 0 then
				return nil
			end
			pads[i - 1] = pads[i - 1] + room + rows.next
			row, room, used, drawn = row + 2, rows.next, 0, 0
			pad = scaled and M.scaled(percent, u.w) - u.w or 0
			if u.v + pad > room then
				return nil
			end
		end
		if used == 0 then
			segments[#segments + 1] = i
		end
		if scaled then
			cols[i] = { row, M.scaled(percent, drawn) }
		end
		pads[i] = pad
		room, used, drawn = room - u.v - pad, used + u.v + pad, u.unprintable and 0 or drawn + u.w
	end
	return { percent = percent, pads = pads, rows = row + 1, segments = segments, cols = cols }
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
