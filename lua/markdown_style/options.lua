-- The window and buffer options that the plugin sets on markdown buffers, and puts back when a
-- buffer stops being markdown (design.md conceal と見せる行, 折り返したリスト, 折り返した引用).
local api = vim.api

local M = {}

---@class markdown_style.Saved The options the plugin changed, by name: the value before its first
---change, and the value the plugin set.
---@field buf table<string, any[]> The buffer's.
---@field wins table<integer, table<string, any[]>> By window: the local values of the windows that
---showed the buffer.
---@field first integer? The first window whose options the plugin set.

---@type table<integer, markdown_style.Saved>
local saved = {}

-- Sets the option to value where it holds another, and keeps in into what put_back puts back.
---@param opts vim.api.keyset.option The buffer, or a window's local value.
local function set(into, name, value, opts)
	local now = api.nvim_get_option_value(name, opts)
	if now ~= value then
		into[name] = into[name] or { now, value }
		api.nvim_set_option_value(name, value, opts)
	end
end

-- The buffer's 'formatlistpat'. nvim falls back to the global value when the buffer's is empty
-- (get_flp_value).
local function formatlistpat(buf)
	local flp = api.nvim_get_option_value("formatlistpat", { buf = buf })
	return flp ~= "" and flp or vim.go.formatlistpat
end

-- The > of a quote and the list markers after them, for 'formatlistpat' (design.md 折り返した引用).
local QUOTE = [[^\s*>\%([ \t>]\|[-*+]\s\|\d\+\.\s\)*]]

-- A wrapped quoted line continues under its text (design.md 折り返した引用). A pattern that already
-- matches a quoted line, or does not compile, stays. After the ftplugin's pattern, so that gq
-- formats its list items as before. The ftplugin sets the pattern again on each FileType.
function M.add_quote(buf)
	local s = saved[buf]
	if not s then
		return
	end
	local flp = formatlistpat(buf)
	local ok, quoted = pcall(vim.fn.matchend, "> x", flp)
	if ok and quoted <= 0 then
		set(s.buf, "formatlistpat", flp == "" and QUOTE or flp .. [[\|]] .. QUOTE, { buf = buf })
	end
end

-- Sets the options of a window that shows an attached buffer: 'conceallevel' 2, and a wrapped list
-- item continues under its text (design.md 折り返したリスト). The user's own list item stays. nvim
-- copies a window's options to its split, and can copy those of a window that showed the buffer to
-- the next window that shows it, the plugin's values too. A new window that holds them puts back
-- what the window it split from does, else what the first window does.
---@param from integer? The window that win split from.
function M.window(win, from)
	local buf = api.nvim_win_get_buf(win)
	local s = saved[buf]
	if not s then
		return
	end
	local scope = { scope = "local", win = win }
	if not s.wins[win] then
		s.wins[win] = {}
		for name, pair in pairs(s.wins[from] or s.wins[s.first] or {}) do
			if api.nvim_get_option_value(name, scope) == pair[2] then
				s.wins[win][name] = pair
			end
		end
		s.first = s.first or win
	end
	local into = s.wins[win]
	set(into, "conceallevel", 2, scope)
	set(into, "breakindent", true, scope)
	local briopt = api.nvim_get_option_value("breakindentopt", { win = win })
	if not ("," .. briopt):find(",list:", 1, true) then
		set(into, "breakindentopt", briopt == "" and "list:-1" or briopt .. ",list:-1", scope)
	end
	M.add_quote(buf)
end

-- Starts keeping the options of buf, and sets those of the windows that show it.
function M.attach(buf)
	saved[buf] = { buf = {}, wins = {} }
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		M.window(win)
	end
end

-- Puts back each option that still holds the value the plugin set: the buffer's 'formatlistpat',
-- and the window options of each window that shows the buffer. A value the user set stays.
function M.detach(buf)
	local s = saved[buf]
	saved[buf] = nil
	if not s then
		return
	end
	local function restore(into, opts)
		for name, pair in pairs(into) do
			if api.nvim_get_option_value(name, opts) == pair[2] then
				api.nvim_set_option_value(name, pair[1], opts)
			end
		end
	end
	restore(s.buf, { buf = buf })
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		restore(s.wins[win] or {}, { scope = "local", win = win })
	end
end

return M
