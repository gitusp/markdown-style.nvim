-- Tracks the markdown buffers and the windows that show them.
local api = vim.api

local M = {}

-- Whether headings change size: an attached UI follows the scale contract.
local scale = false
local attached = {}
local group = api.nvim_create_augroup("markdown_style", { clear = true })

local function setup_window(win)
	api.nvim_set_option_value("conceallevel", 2, { scope = "local", win = win })
end

local function attach(buf)
	if attached[buf] then
		return
	end
	attached[buf] = true
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		setup_window(win)
	end
	api.nvim_buf_attach(buf, false, {
		on_detach = function(_, b)
			attached[b] = nil
		end,
	})
end

---@param opts { scale: boolean }
function M.start(opts)
	scale = opts.scale
	api.nvim_create_autocmd("FileType", {
		group = group,
		pattern = "markdown",
		callback = function(args)
			attach(args.buf)
		end,
	})
	api.nvim_create_autocmd({ "WinNew", "BufWinEnter" }, {
		group = group,
		callback = function()
			local win = api.nvim_get_current_win()
			if attached[api.nvim_win_get_buf(win)] then
				setup_window(win)
			end
		end,
	})
	for _, buf in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "markdown" then
			attach(buf)
		end
	end
end

return M
