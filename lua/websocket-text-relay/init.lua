local options = require('websocket-text-relay.options')
local wtr = require('websocket-text-relay.wtr-commands')

local M = {}

---@param user_opts? WtrUserOptions
M.setup = function(user_opts)
  user_opts = user_opts or {}
  options.set_opts(user_opts)

  if user_opts.enabled then
    wtr.enable()
  end
end

return M
