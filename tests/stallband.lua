-- The windows where <C-e> and <C-y> stall at an enlarged heading under 'smoothscroll': a known
-- limit, which the plugin does not work around. tests/scrollsweep.py and the headingsmooth scenario
-- read the band from here:
--
--   dofile(vim.env.MARKDOWN_STYLE_ROOT .. "/tests/stallband.lua")(win, lnum)
--
-- returns the names of the paths whose band holds the heading on line lnum of window win, or an
-- empty list. An enlarged heading's rows after its text hold no char, so nvim puts no cursor on
-- them. nvim 0.13.0 stalls there by two paths of src/nvim/move.c. W is the window's text rows, S
-- its 'scrolloff', R the heading's rows and C the rows of the line below it, as nvim counts them
-- (winheight, nvim_win_text_height).
--
-- scrolldown: R + C >= W + 2, or W + 1 when S >= R. <C-y> sets the skipcol to the heading's last
-- row (scrolldown). cursor_correct_sms finds no char on that row, so coladvance fails and the
-- cursor goes to the next line, and update_topline scrolls the view back. Traced on headingsmooth.
--
-- scrolloff: S > R and W - R < min(S, floor(W / 2)). At a skipcol inside the heading,
-- cursor_correct_sms moves the cursor to the next line. check_top_offset counts the whole heading
-- as the context above it, fewer rows than S, so the view goes back up, and the next <C-e> puts
-- the cursor back on the heading. Traced at 40 x 12 with 'scrolloff' 8.
--
-- Measured on nvim 0.13.0: scrolldown on windows of 40 and 20 rows at 80 columns and on
-- scrollsweep's 48 windows, scrolloff on those 48, after which it held for 8 windows off the grid.
return function(win, lnum)
  local function rows(l)
    return vim.api.nvim_win_text_height(win, { start_row = l - 1, end_row = l - 1 }).all
  end
  local W = vim.fn.winheight(win)
  local S = vim.api.nvim_get_option_value("scrolloff", { win = win })
  local R, C = rows(lnum), rows(lnum + 1)
  local paths = {}
  if R + C >= W + 2 - (S >= R and 1 or 0) then
    paths[#paths + 1] = "scrolldown"
  end
  if S > R and W - R < math.min(S, math.floor(W / 2)) then
    paths[#paths + 1] = "scrolloff"
  end
  return paths
end
