-- Places the pads of an enlarged heading (design.md 空きセルと予約行). Pure: no nvim state.
local M = {}

-- round(g × w) for g = percent / 100, rounding half up.
function M.scaled(percent, w)
	return math.floor((percent * w + 50) / 100)
end

---@class markdown_style.Plan
---@field percent integer
---@field pads integer[] The spaces after each unit, by unit index.
---@field rows integer The screen rows the line takes.
---@field cols table<integer, integer[]> For each drawn unit, by unit index: {row, col}, the screen
---row in the line and the cell from its segment's first column.

-- The pads that put the k-th drawn unit at round(g × W) from the first column. room is the
-- columns the first row has for the units. Returns nil when they do not fit.
---@param units markdown_style.Unit[]
---@return markdown_style.Plan?
function M.plan(units, percent, room)
	local pads, cols = {}, {}
	local drawn = 0
	for i, u in ipairs(units) do
		local pad = u.w > 0 and M.scaled(percent, drawn + u.w) - M.scaled(percent, drawn) - u.w or 0
		if u.v + pad > room then
			return nil
		end
		if u.w > 0 then
			cols[i] = { 0, M.scaled(percent, drawn) }
		end
		pads[i] = pad
		room, drawn = room - u.v - pad, drawn + u.w
	end
	return { percent = percent, pads = pads, rows = 1, cols = cols }
end

return M
