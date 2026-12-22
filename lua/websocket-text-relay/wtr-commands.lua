local options = require('websocket-text-relay.options')
local wss = require('websocket-text-relay.websocket.ws-server')
local M = {}

local TOGGLE_GUARD_MS = 1000

---@type integer?
local last_enabled_ms = nil
local enabled = false

---@return boolean
M.is_enabled = function()
  return enabled
end

---@return boolean, string?
M.enable = function()
  if enabled then
    return true, nil
  end

  local port, err = wss.start(options.opts)
  if not port then
    return false, err
  end

  enabled = true
  last_enabled_ms = vim.uv.now()
  vim.notify('WTR Enabled')
  return true, nil
end

M.disable = function()
  if not enabled and not wss.is_running() then
    return
  end

  enabled = false
  last_enabled_ms = nil
  wss.stop()
  vim.notify('WTR disabled')
end

M.toggle = function()
  if enabled then
    -- Prevent toggle from disabling the server immediately after starting up.
    if last_enabled_ms ~= nil and (vim.uv.now() - last_enabled_ms) <= TOGGLE_GUARD_MS then
      return
    end
    M.disable()
  else
    M.enable()
  end
end

return M
