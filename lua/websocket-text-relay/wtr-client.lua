local M = {}

local last_enabled = 0
local enabled = false

M.enable = function()
  enabled = true
  last_enabled = os.time()
  vim.notify('WTR V2 Enabled')
end

M.disable = function()
  enabled = false
  vim.notify('WTR V2 disabled')
end

M.toggle = function()
  -- prevent toggle from disabling the server immediately after starting up
  if os.time() - last_enabled <= 1 then
    return
  end

  if enabled then
    M.disable()
  else
    M.enable()
  end
end

return M
