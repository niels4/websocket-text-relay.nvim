local options = require('websocket-text-relay.options')
local wss = require('websocket-text-relay.websocket.ws-server')
local M = {}

local last_enabled = 0
local enabled = false

M.enable = function()
  enabled = true
  last_enabled = os.time()
  vim.notify('WTR Enabled')
  wss.start(options.opts)
end

M.disable = function()
  enabled = false
  vim.notify('WTR disabled')
  wss.stop()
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
