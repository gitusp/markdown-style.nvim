-- The heading levels, the bullets, the checkboxes, the link icons, and the highlight groups
-- (design.md 見出しの大きさと飾り, リストの記号, チェックボックス, リンク, ハイライトのグループ).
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
M.mermaid_rule = "MarkdownStyleMermaidRule"
M.bullet = "MarkdownStyleBullet"
-- The groups that treesitter colors a quote's first > with, so that a drawn > matches it (design.md
-- 折り返した引用, 区切り線).
M.quote_mark = { "@markup.quote.markdown", "@punctuation.special.markdown" }

-- The bullets by depth, after GitHub's ul: disc, circle, square (design.md D7).
local GLYPHS = { "•", "◦", "▪" }

---@param depth integer
function M.glyph(depth)
	return GLYPHS[math.min(depth, #GLYPHS)]
end

-- The Nerd Font icons that render-markdown.nvim draws by default.
M.unchecked = { icon = "\u{F0131}", group = "MarkdownStyleUnchecked" }
M.checked = { icon = "\u{F0C52}", group = "MarkdownStyleChecked" }
-- And those it draws before a link, each with its space, by kind (design.md リンク).
M.links = { email = "\u{F0013} ", web = "\u{F059F} ", link = "\u{F0339} " }
M.link = "MarkdownStyleLink"
-- The underline of a link's text, with no color: it combines with the text's (design.md D19).
M.link_text = "MarkdownStyleLinkText"

---@type table<integer, string>
local markers = {}

local function define_marker(name)
	-- A marker needs an attribute of its own to reach the GUI, and must not be a link.
	api.nvim_set_hl(0, name, { bold = true })
end

-- The scale marker of a percent other than 100 (the GUI contract's 倍率の印), defined on first use.
function M.marker(percent)
	if not markers[percent] then
		markers[percent] = ("NeovimGuiScale%03d"):format(percent)
		define_marker(markers[percent])
	end
	return markers[percent]
end

function M.group(level)
	return "MarkdownStyleH" .. level
end

-- Defines the decoration groups, and the markers in use. With scale false, no marker is in use.
function M.define(scale)
	for level = 1, #M.levels do
		local attrs = { bold = true, default = true }
		if level == 6 then
			attrs.fg = api.nvim_get_hl(0, { name = "Comment", link = false }).fg
		end
		api.nvim_set_hl(0, M.group(level), attrs)
	end
	api.nvim_set_hl(0, M.rule, { link = "WinSeparator", default = true })
	api.nvim_set_hl(0, M.mermaid_rule, { link = "Comment", default = true })
	api.nvim_set_hl(0, M.bullet, { link = "@markup.list", default = true })
	api.nvim_set_hl(0, M.unchecked.group, { link = "@markup.list.unchecked", default = true })
	api.nvim_set_hl(0, M.checked.group, { link = "@markup.list.checked", default = true })
	api.nvim_set_hl(0, M.link, { link = "@markup.link.label", default = true })
	api.nvim_set_hl(0, M.link_text, { underline = true, default = true })
	if scale then
		api.nvim_set_hl(0, M.pad, { bold = true })
	end
	for _, name in pairs(markers) do
		define_marker(name)
	end
end

return M
