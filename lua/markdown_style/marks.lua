-- Extmarks shared by the windows of a document.
local api = vim.api
local style = require("markdown_style.style")
local heading = require("markdown_style.heading")
local M = {}
local ns = api.nvim_create_namespace("markdown_style")
local STYLE_PRIORITY = vim.hl.priorities.treesitter + 1

-- Puts a mark that nvim deletes with its row, and does not bring back on undo. Any other mark of a
-- deleted row moves to the next row, which is not laid out again, and nvim counts it there when it
-- places the cursor (design.md 配置し直す時機).
function M.put(buf, namespace, row, col, opts)
	opts.invalidate, opts.undo_restore = true, false
	api.nvim_buf_set_extmark(buf, namespace, row, col, opts)
end

-- Hides the < and > of the autolinks of a row (design.md リンク).
---@param links markdown_style.Link[]
local function hide_brackets(buf, row, links)
	for _, l in ipairs(links) do
		for _, col in ipairs(l.brackets or {}) do
			M.put(buf, ns, row, col, { end_col = col + 1, conceal = "" })
		end
	end
end

---@param found markdown_style.Found
function M.apply(doc, found)
	local buf, first, last = doc.buf, found.first, found.last
	api.nvim_buf_clear_namespace(buf, ns, first, last)
	for _, h in pairs(found.heads) do
		local line = api.nvim_buf_get_lines(buf, h.row, h.row + 1, false)[1]
		M.put(buf, ns, h.row, h.start, { end_col = #line, hl_group = style.group(h.level), priority = STYLE_PRIORITY })
		M.put(buf, ns, h.row, h.start, { end_col = h.content, conceal = "" })
		-- Only an autolink has brackets, and only a `<` starts one. A heading with none is not
		-- parsed: its other links draw only in the views that lay it out (design.md リンク).
		if line:find("<", h.content + 1, true) then
			hide_brackets(buf, h.row, heading.links(line, h))
		end
	end
	-- nvim draws a conceal char in the mark's hl_group, not in Conceal (design.md リストの記号,
	-- チェックボックス).
	for _, b in ipairs(found.bullets) do
		M.put(buf, ns, b.row, b.col, { end_col = b.col + 1, conceal = style.glyph(b.depth), hl_group = style.bullet })
	end
	for _, t in pairs(found.tasks) do
		local box = t.checked and style.checked or style.unchecked
		M.put(buf, ns, t.row, t.start, {
			end_col = t.stop,
			conceal = box.icon,
			hl_group = box.group,
			priority = STYLE_PRIORITY,
		})
	end
	local links = doc.links
	for row = first, last - 1 do
		hide_brackets(buf, row, links[row] or {})
	end
end

function M.clear(buf)
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
end

return M
