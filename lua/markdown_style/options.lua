-- The options changed for a Markdown buffer and the windows showing it.
local api = vim.api
local geometry = require("markdown_style.geometry")

local M = {}

---@alias markdown_style.SavedValues table<string, any[]> The previous value and the plugin's.
---@class markdown_style.SavedOptions
---@field buffer markdown_style.SavedValues
---@field windows table<integer, markdown_style.SavedValues>
---@field source markdown_style.SavedValues? The window nvim copies local values from.

local function set(saved, name, value, scope)
	local now = api.nvim_get_option_value(name, scope)
	if now ~= value then
		saved[name] = { now, value }
		api.nvim_set_option_value(name, value, scope)
	end
end

local function restore(saved, scope)
	for name, pair in pairs(saved) do
		if api.nvim_get_option_value(name, scope) == pair[2] then
			api.nvim_set_option_value(name, pair[1], scope)
		end
	end
end

-- The > of a quote and the list markers after it (design.md 折り返した引用).
local QUOTE = [[^\s*>\%([ \t>]\|[-*+]\s\|\d\+\.\s\)*]]

---@param saved markdown_style.SavedOptions
function M.add_quote(buf, saved)
	local flp = geometry.formatlistpat(buf)
	local ok, quoted = pcall(vim.fn.matchend, "> x", flp)
	if ok and quoted <= 0 then
		set(saved.buffer, "formatlistpat", flp == "" and QUOTE or flp .. [[\|]] .. QUOTE, { buf = buf })
	end
end

local function configure(win, source)
	local saved, scope = {}, { scope = "local", win = win }
	-- A split inherits the source's options. Keep its originals only for values it still carries.
	for name, pair in pairs(source or {}) do
		if api.nvim_get_option_value(name, scope) == pair[2] then
			saved[name] = pair
		end
	end
	set(saved, "conceallevel", 2, scope)
	set(saved, "breakindent", true, scope)
	local briopt = api.nvim_get_option_value("breakindentopt", scope)
	if not ("," .. briopt):find(",list:", 1, true) then
		set(saved, "breakindentopt", briopt == "" and "list:-1" or briopt .. ",list:-1", scope)
	end
	return saved
end

---@return markdown_style.SavedOptions
function M.attach(buf, group)
	local saved = { buffer = {}, windows = {} }
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		saved.windows[win] = configure(win)
	end
	M.add_quote(buf, saved)
	api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
		group = group,
		buffer = buf,
		callback = function()
			saved.source = saved.windows[api.nvim_get_current_win()]
		end,
	})
	return saved
end

---@param saved markdown_style.SavedOptions
function M.setup(buf, saved, win)
	if not saved.windows[win] then
		saved.windows[win] = configure(win, saved.source)
	end
	M.add_quote(buf, saved)
end

---@param saved markdown_style.SavedOptions
function M.restore(buf, saved)
	restore(saved.buffer, { buf = buf })
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		if saved.windows[win] then
			restore(saved.windows[win], { scope = "local", win = win })
		end
	end
end

return M
