-- What a function made, by a key of all its inputs, in two generations: when `size` values came, the
-- new generation becomes the old one, and the old one is forgotten. A value asked for since then
-- moves to the new one, so what is in use stays, and the rest goes in time.
local M = {}
M.__index = M

---@class markdown_style.Cache
---@field size integer
---@field new table<string, any>
---@field old table<string, any>
---@field fresh integer The values that came to the new generation.

---@param size integer
---@return markdown_style.Cache
function M.new(size)
	return setmetatable({ size = size, new = {}, old = {}, fresh = 0 }, M)
end

-- The value of the key, which can be false, or nil when there is none.
function M:get(key)
	local found = self.new[key]
	if found == nil then
		found = self.old[key]
		self.new[key] = found
	end
	return found
end

-- Keeps the value, and returns it.
function M:put(key, value)
	self:turn(self.size)
	self.new[key], self.fresh = value, self.fresh + 1
	return value
end

-- Starts a new generation when `size` values came to this one.
function M:turn(size)
	if self.fresh >= size then
		self.new, self.old, self.fresh = {}, self.new, 0
	end
end

return M
