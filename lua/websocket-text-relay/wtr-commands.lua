local options = require('websocket-text-relay.options')
local wss = require('websocket-text-relay.websocket.ws-server')
local M = {}

local TOGGLE_GUARD_MS = 1000

---@type integer?
local last_enabled_ms = nil

---@return boolean
M.is_enabled = function()
  return wss.is_running()
end

---@return boolean, string?
M.enable = function()
  if wss.is_running() then
    return true, nil
  end

  local port, err = wss.start(options.opts)
  if not port then
    return false, err
  end

  last_enabled_ms = vim.uv.now()
  vim.notify('WTR Enabled')
  return true, nil
end

M.disable = function()
  if not wss.is_running() then
    return
  end

  last_enabled_ms = nil
  wss.stop()
  vim.notify('WTR disabled')
end

M.toggle = function()
  if wss.is_running() then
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
