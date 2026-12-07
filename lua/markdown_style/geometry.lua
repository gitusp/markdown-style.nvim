-- What the wrapping in a window depends on, read from the window and its options, and the indent
-- that nvim gives the continuation rows of a line (design.md 折り返し, 配置し直す時機).
local api = vim.api

local M = {}

---@class markdown_style.Geometry What a window's wrapping depends on.
---@field width integer The window's width.
---@field height integer The rows of the window's text, no winbar. Not in the key: only images
---depend on it (design.md 画像).
---@field text integer The columns of the first row of a line.
---@field span integer The columns of a continuation row, 'showbreak' and the indent included.
---@field showbreak integer The width of 'showbreak'.
---@field number integer The number column's width that 'cpoptions' n gives continuation rows.
---@field rule integer The width of a rule line: the text area, and the number column with 'cpo' n.
---@field wrap boolean
---@field conceallevel integer
---@field one_row boolean? Headings must fit one row: windows of different widths share the layout.
---@field breakindent { shift: integer, min: integer, sbr: boolean, column: integer, list: integer }?
---@field formatlistpat string The 'formatlistpat' that nvim matches 'breakindentopt' list with.
---@field key string

local function wopt(win, name)
	return api.nvim_get_option_value(name, { win = win })
end

-- The buffer's 'formatlistpat'. nvim falls back to the global value when the buffer's is empty
-- (get_flp_value).
function M.formatlistpat(buf)
	local flp = api.nvim_get_option_value("formatlistpat", { buf = buf })
	return flp ~= "" and flp or vim.go.formatlistpat
end

---@return markdown_style.Geometry
local function of_window(win)
	local info = vim.fn.getwininfo(win)[1]
	local buf = api.nvim_win_get_buf(win)
	local text = info.width - info.textoff
	local showbreak = wopt(win, "showbreak")
	showbreak = showbreak == "NONE" and "" or showbreak
	local number = 0
	local nu, rnu = wopt(win, "number"), wopt(win, "relativenumber")
	if vim.o.cpoptions:find("n", 1, true) and (nu or rnu) and wopt(win, "statuscolumn") == "" then
		local count = nu and api.nvim_buf_line_count(buf) or api.nvim_win_get_height(win)
		number = math.max(wopt(win, "numberwidth"), #tostring(count) + 1)
	end
	local briopt, cole, flp = wopt(win, "breakindentopt"), wopt(win, "conceallevel"), M.formatlistpat(buf)
	local breakindent
	if wopt(win, "breakindent") then
		breakindent = { shift = 0, min = 20, sbr = false, column = 0, list = 0 }
		for item in briopt:gmatch("[^,]+") do
			local name, value = item:match("^(%a+):?(-?%d*)$")
			if name == "shift" or name == "min" or name == "column" or name == "list" then
				breakindent[name] = tonumber(value) or breakindent[name]
			elseif name == "sbr" then
				breakindent.sbr = true
			end
		end
	end
	local geo = {
		width = info.width,
		height = info.height,
		text = text,
		span = text + number,
		showbreak = vim.fn.strdisplaywidth(showbreak),
		number = number,
		rule = text + number,
		wrap = wopt(win, "wrap"),
		conceallevel = cole,
		breakindent = breakindent,
		formatlistpat = flp,
	}
	geo.key = table.concat({
		geo.width,
		geo.text,
		geo.span,
		showbreak,
		tostring(geo.wrap),
		tostring(wopt(win, "linebreak")),
		vim.o.breakat,
		vim.o.ambiwidth,
		tostring(breakindent ~= nil),
		briopt,
		cole,
		wopt(win, "concealcursor"),
		flp,
		vim.bo[buf].tabstop,
		vim.bo[buf].vartabstop,
	}, "|")
	return geo
end

-- The options that change how a window wraps or hides a line: a geometry's key can change with
-- each of them (design.md 配置し直す時機).
M.OPTIONS = {
	"number",
	"relativenumber",
	"signcolumn",
	"foldcolumn",
	"showbreak",
	"breakindent",
	"breakindentopt",
	"linebreak",
	"wrap",
	"numberwidth",
	"breakat",
	"cpoptions",
	"statuscolumn",
	"conceallevel",
	"concealcursor",
	"formatlistpat",
	"tabstop",
	"vartabstop",
	"ambiwidth",
}

-- The geometry of the windows that show one layout: one window, or more. Windows of different
-- geometries get the narrowest window's width, and headings that fit one row.
---@param wins integer[]
---@return markdown_style.Geometry
function M.of(wins)
	local geo = of_window(wins[1])
	for i = 2, #wins do
		local other = of_window(wins[i])
		if other.key ~= geo.key then
			geo.one_row = true
			geo.text = math.min(geo.text, other.text)
			geo.width = math.max(geo.width, other.width)
			geo.height = math.min(geo.height, other.height)
			geo.rule = math.max(geo.rule, other.rule)
			geo.key = geo.key .. "/" .. other.key
		end
	end
	return geo
end

-- Each 'formatlistpat' compiled, or false when it does not compile: nvim then adds no list indent.
---@type table<string, vim.regex|false>
local list_patterns = {}

-- The bytes [start, stop) of the list marker that the pattern matches on line, if any.
---@return integer?, integer?
local function list_marker(pattern, line)
	local regex = list_patterns[pattern]
	if regex == nil then
		local ok, compiled = pcall(vim.regex, pattern)
		regex = ok and compiled
		list_patterns[pattern] = regex
	end
	if regex then
		return regex:match_str(line)
	end
end

-- The indent of the continuation rows of `line`: nvim 0.12.7's get_breakindent_win. It holds the
-- number column with 'cpoptions' n, and comes after 'showbreak' with sbr.
---@param geo markdown_style.Geometry
function M.indent(geo, line)
	if not geo.breakindent then
		return 0
	end
	local b = geo.breakindent
	local own = vim.fn.strdisplaywidth(line:match("^[ \t]*"))
	local start, stop
	if b.list ~= 0 and b.column <= 0 then
		start, stop = list_marker(geo.formatlistpat, line)
	end
	if start then
		-- A negative list puts the width of the match in place of the line's indent.
		own = b.list < 0 and vim.fn.strdisplaywidth(line:sub(start + 1, stop)) or own + b.list
	end
	local indent = (b.column > 0 and b.column or own + b.shift) + geo.number
	if b.sbr then
		indent = indent - geo.showbreak
	end
	return math.max(0, math.min(indent, math.max(0, geo.span - b.min)))
end

return M
