-- Markdown headings at GitHub's sizes, on GUIs that follow neovim-gui's scale contract.
-- docs/design.md is the specification.
local M = {}

local started = false

-- Whether an attached UI follows version 1 of the scale contract (design.md 約束を確かめる).
local function scale_contract()
	for _, ui in ipairs(vim.api.nvim_list_uis()) do
		local client = ui.chan and ui.chan > 0 and vim.api.nvim_get_chan_info(ui.chan).client
		if client and client.attributes and client.attributes.neovim_gui_scale == "1" then
			return true
		end
	end
	return false
end

---@param opts table? No options yet.
function M.setup(opts)
	vim.validate("opts", opts, "table", true)
	if started then
		return
	end
	started = true
	require("markdown_style.layout").start({ scale = scale_contract() })
end

return M
