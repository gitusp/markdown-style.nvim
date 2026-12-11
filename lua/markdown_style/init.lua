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
	-- The plan wraps as nvim 0.13 does (design.md D17).
	assert(vim.fn.has("nvim-0.13") == 1, "markdown_style needs nvim 0.13")
	-- Each window lays out the buffer in namespaces scoped to it (design.md 折り返し).
	assert(vim.api.nvim__ns_set, "markdown_style needs nvim__ns_set, as in nvim 0.13")
	started = true
	require("markdown_style.layout").start({ scale = scale_contract() })
end

-- Shows the image whose syntax holds the cursor in a float, at its natural size within the editor.
-- Returns whether the cursor is on an image that the plugin places: when the GUI does not have the
-- image, a message says why, and no float opens. The plugin maps no key to it (design.md
-- 画像を自然な大きさで見る).
---@return boolean
function M.show_image()
	return started and require("markdown_style.layout").show_image() or false
end

return M
