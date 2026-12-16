-- Two generations of layout results. A promotion costs the same as a new entry in the current
-- generation. The limits apply on every write, even partway through reading a large document.
local M = {}

---@class markdown_style.Cache
---@field get fun(self: markdown_style.Cache, key: string): any
---@field put fun(self: markdown_style.Cache, key: string, value: any, bytes: integer)

---@param limit integer Entries per generation.
---@param budget integer Estimated bytes per generation, including keys.
---@return markdown_style.Cache
function M.new(limit, budget)
	local current, previous = {}, {}
	local count, size = 0, 0
	local cache = {}

	function cache:put(key, value, bytes)
		local old = current[key]
		if old then
			count, size = count - 1, size - old.bytes
			current[key] = nil
		end
		previous[key] = nil
		if #key + bytes > budget then
			return
		end
		if count == limit or size + #key + bytes > budget then
			previous, current, count, size = current, {}, 0, 0
		end
		current[key] = { value = value, bytes = #key + bytes }
		count, size = count + 1, size + #key + bytes
	end

	function cache:get(key)
		local entry = current[key]
		if entry then
			return entry.value
		end
		entry = previous[key]
		if entry then
			self:put(key, entry.value, entry.bytes - #key)
			return entry.value
		end
	end

	return cache
end

-- Charge each virtual row and chunk for its table and each chunk for its text.
---@param lines markdown_style.VirtLines
---@return integer
function M.drawing_size(lines)
	local size = 0
	for _, line in ipairs(lines) do
		size = size + 64 + #line * 96
		for _, chunk in ipairs(line) do
			size = size + #chunk[1]
		end
	end
	return size
end

return M
