-- The heading levels and the highlight groups (design.md 見出しの大きさと飾り, ハイライトのグループ).
local api = vim.api

local M = {}

---@class markdown_style.Level
---@field percent integer The size in percent of the body text, after github-markdown-css.
---@field rule boolean? Whether a rule line goes under the heading.

---@type markdown_style.Level[]
M.levels = {
	{ percent = 200, rule = true },
	{ percent = 150, rule = true },
	{ percent = 125 },
	{ percent = 100 },
	{ percent = 88 },
	{ percent = 85 },
}

M.pad = "NeovimGuiScalePad"
M.rule = "MarkdownStyleRule"

-- The scale marker of a percent other than 100 (the GUI contract's 倍率の印).
function M.marker(percent)
	return ("NeovimGuiScale%03d"):format(percent)
end

function M.group(level)
	return "MarkdownStyleH" .. level
end

-- Defines every group. With scale false, the markers stay undefined: no UI reads them.
function M.define(scale)
	for level, l in ipairs(M.levels) do
		local attrs = { bold = true, default = true }
		if level == 6 then
			attrs.fg = api.nvim_get_hl(0, { name = "Comment", link = false }).fg
		end
		api.nvim_set_hl(0, M.group(level), attrs)
		if scale and l.percent ~= 100 then
			-- A marker needs an attribute of its own to reach the GUI, and must not be a link.
			api.nvim_set_hl(0, M.marker(l.percent), { bold = true })
		end
	end
	api.nvim_set_hl(0, M.rule, { link = "WinSeparator", default = true })
	if scale then
		api.nvim_set_hl(0, M.pad, { bold = true })
	end
end

return M
