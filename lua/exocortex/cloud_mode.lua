-- Runs inside the nvim that :cloud starts on the instance (vim.g.exocortex_cloud
-- holds its host). Draws the green box and provides the way back.
local M = {}

local wins = {}
local bufs = {}

-- The sides and bottom are see-through, so text under them stays readable.
local function strips()
  local w, h = vim.o.columns, vim.o.lines
  return {
    top = { row = 0, col = 0, width = w, height = 1, blend = 0 },
    left = { row = 1, col = 0, width = 1, height = h - 2, blend = 25 },
    right = { row = 1, col = w - 1, width = 1, height = h - 2, blend = 25 },
    bottom = { row = h - 1, col = 0, width = w, height = 1, blend = 25 },
  }
end

function M.draw()
  if vim.o.lines < 5 or vim.o.columns < 10 then
    return
  end
  local tab = vim.api.nvim_get_current_tabpage()
  wins[tab] = wins[tab] or {}
  for name, s in pairs(strips()) do
    if not (bufs[name] and vim.api.nvim_buf_is_valid(bufs[name])) then
      bufs[name] = vim.api.nvim_create_buf(false, true)
      if name == "top" then
        vim.api.nvim_buf_set_lines(bufs[name], 0, -1, false, { "  ☁  CLOUD  " .. vim.g.exocortex_cloud .. "   (:cl to leave)" })
      end
    end
    local config = {
      relative = "editor", row = s.row, col = s.col, width = s.width, height = s.height,
      focusable = false, mouse = false, zindex = 240, style = "minimal", border = "none",
    }
    local win = wins[tab][name]
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, config)
    else
      config.noautocmd = true
      win = vim.api.nvim_open_win(bufs[name], false, config)
      wins[tab][name] = win
      vim.wo[win].winhighlight = "Normal:CloudBox,NormalFloat:CloudBox,EndOfBuffer:CloudBox"
      vim.wo[win].winblend = s.blend
      vim.wo[win].wrap = false
    end
  end
end

local function highlight()
  vim.api.nvim_set_hl(0, "CloudBox", { fg = "#8fbf9f", bg = "#28543a" })
end

function M.leave()
  local back = vim.g.exocortex_cloud_local
  if not back or back == "" then
    vim.notify("Cloud: opened without :cloud, so there is nowhere to return to", vim.log.levels.WARN)
    return
  end
  vim.cmd("stopinsert")
  vim.cmd("connect " .. vim.fn.fnameescape(back))
end

function M.setup()
  highlight()
  local group = vim.api.nvim_create_augroup("exocortex_cloud_mode", { clear = true })
  local draw = vim.schedule_wrap(function()
    pcall(M.draw)
  end)
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = highlight })
  vim.api.nvim_create_autocmd({ "VimEnter", "UIEnter", "VimResized", "TabEnter", "WinClosed" }, { group = group, callback = draw })
  vim.api.nvim_create_user_command("CloudLeave", M.leave, {
    desc = "Return to nvim on this computer; the one on the instance keeps running",
  })
end

return M
