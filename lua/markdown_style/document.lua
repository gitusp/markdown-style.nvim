-- A buffer owns its syntax. A view keeps only the layout for its window.
local api = vim.api
local image = require("markdown_style.image")
local inline = require("markdown_style.inline")
local tree = require("markdown_style.tree")

---@class markdown_style.Document
---@field buf integer
---@field dirty integer[]? Rows [first, last) that still need parsing.
---@field heads table<integer, markdown_style.Heading>
---@field blocks table<integer, markdown_style.BlockSpan>
---@field links table<integer, markdown_style.Link[]>
---@field images markdown_style.Images?
---@field saved markdown_style.SavedOptions
local M = {}
M.__index = M

function M.new(buf)
	local doc = setmetatable({ buf = buf }, M)
	doc:reload()
	return doc
end

function M:reload()
	self.heads, self.blocks, self.links = {}, {}, {}
	if self.images then
		image.clear(self.images, 0, math.huge)
	end
	self.dirty = { 0, api.nvim_buf_line_count(self.buf) }
end

---@generic T
---@param rows table<integer, T>
---@return table<integer, T>
function M.shift(rows, first, last_old, delta)
	local moved = {}
	for row, x in pairs(rows) do
		if row < first then
			moved[row] = x
		elseif row >= last_old then
			moved[row + delta] = x
		end
	end
	return moved
end

-- on_lines may observe half a join. Move existing coordinates here, parse in read().
function M:change(first, last_old, last_new)
	local delta = last_new - last_old
	if delta ~= 0 then
		self.heads = M.shift(self.heads, first, last_old, delta)
		for row, h in pairs(self.heads) do
			h.row = row
		end
		for f, span in pairs(self.blocks) do
			if f < last_old and span.last >= first then
				self.blocks[f] = nil
			elseif f >= last_old then
				span.first, span.last = f + delta, span.last + delta
			end
		end
		self.blocks = M.shift(self.blocks, first, last_old, delta)
		self.links = M.shift(self.links, first, last_old, delta)
		if self.images then
			image.shift(self.images, first, last_old, delta)
		end
	end
	local dirty = self.dirty
	local lo, hi = first, last_new
	-- Removing rows can break an inline link or image without changing the
	-- block tree. Include both sides of the join, even for a blank replacement.
	if delta < 0 then
		lo, hi = math.max(first - 1, 0), last_new + 1
	end
	if dirty then
		lo = math.min(lo, dirty[1])
		if dirty[2] >= last_old then
			hi = math.max(hi, dirty[2] + delta)
		end
	end
	self.dirty = { lo, hi }
end

-- Once shown, a document keeps its images across :hide. Scratch buffers never
-- hold them. Release the old set only after the caller has removed its marks.
function M:sync_images()
	local old = self.images
	if vim.bo[self.buf].buftype ~= "" then
		if not old then
			return
		end
		self.images = nil
	else
		if not old and (not image.api() or #vim.fn.win_findbuf(self.buf) == 0) then
			return
		end
		local dir = image.directory(self.buf)
		if old and old.dir == dir then
			return
		end
		self.images = old or { rows = {}, sources = {} }
		self.images.dir = dir
	end
	self.dirty = { 0, api.nvim_buf_line_count(self.buf) }
	return old and not self.images and old or nil
end

-- The returned subset drives existing views. A new or resized view uses the full index.
function M:read()
	local buf, dirty = self.buf, self.dirty
	self.dirty = nil
	local first, last = dirty[1], dirty[2]
	local changed_first, changed_last, root = tree.take_changed(buf)
	if changed_first then
		first, last = math.min(first, changed_first), math.max(last, changed_last)
	end
	local found, lines = tree.scan(buf, first, last, root, self.images ~= nil)
	local links, images = inline.scan(buf, root, lines, found)
	first, last = found.first, found.last
	for row = first, last - 1 do
		self.links[row] = links[row]
		self.heads[row] = found.heads[row]
	end
	-- The row just above or below a block can carry its drawing.
	for f, span in pairs(self.blocks) do
		if f <= last and span.last >= first - 1 then
			self.blocks[f] = nil
		end
	end
	for f, span in pairs(found.blocks) do
		self.blocks[f] = span
	end
	if self.images then
		image.update(buf, self.images, found.image_first, found.image_last, images)
	end
	return found
end

return M
