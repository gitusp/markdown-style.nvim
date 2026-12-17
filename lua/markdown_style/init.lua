-- Markdown headings at GitHub's sizes, on GUIs that follow neovim-gui's scale contract.
-- docs/design.md is the specification.
local M = {}

local started = false

-- Whether an attached UI follows version 2 of the scale contract, which puts an enlarged run's
-- reserved row below it (design.md 約束を確かめる).
local function scale_contract()
	for _, ui in ipairs(vim.api.nvim_list_uis()) do
		local client = vim.api.nvim_get_chan_info(ui.chan).client
		if client and client.attributes and client.attributes.neovim_gui_scale == "2" then
			return true
		end
	end
	return false
end

---@class markdown_style.Opts
---@field keymaps boolean? false keeps nvim's own gj and gk in markdown buffers. Then gj stops on
---the last char of a line whose later rows hold no char, as a heading's reserved row, and goes no
---further (design.md 折り返し). Default true.

---@param opts markdown_style.Opts?
function M.setup(opts)
	vim.validate("opts", opts, "table", true)
	opts = opts or {}
	vim.validate("opts.keymaps", opts.keymaps, "boolean", true)
	if started then
		return
	end
	-- Each window lays out the buffer in namespaces scoped to it (design.md 折り返し).
	assert(vim.api.nvim__ns_set, "markdown_style needs nvim__ns_set, as in nvim 0.13")
	started = true
	require("markdown_style.rows").start({ scale = scale_contract(), keymaps = opts.keymaps ~= false })
end

-- Shows the image whose syntax holds the cursor in a float, at its natural size within the editor.
-- Returns whether the cursor is on an image that the plugin places: when the GUI does not have the
-- image, a message says why, and no float opens. The plugin maps no key to it (design.md
-- 画像を自然な大きさで見る).
---@return boolean
function M.show_image()
	return started and require("markdown_style.rows").show_image() or false
end

return M
