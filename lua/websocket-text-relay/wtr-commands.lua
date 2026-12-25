local options = require('websocket-text-relay.options')
local relay_manager = require('websocket-text-relay.editor.relay-manager')
local M = {}

local TOGGLE_GUARD_MS = 1000

---@type integer?
local last_enabled_ms = nil

---@return boolean
M.is_enabled = function()
  return relay_manager.is_enabled()
end

---@return boolean
M.is_server = function()
  return relay_manager.is_server()
end

---@return WtrRelayRole
M.get_role = function()
  return relay_manager.get_role()
end

---@return integer?
M.get_port = function()
  return relay_manager.get_port()
end

---@return boolean, string?
M.enable = function()
  if relay_manager.is_enabled() then
    return true, nil
  end

  local ok, err = relay_manager.enable(options.opts)
  if not ok then
    return false, err
  end

  last_enabled_ms = vim.uv.now()
  vim.notify('WTR Enabled')
  return true, nil
end

M.disable = function()
  last_enabled_ms = nil
  if relay_manager.disable() then
    vim.notify('WTR disabled')
  end
end

M.toggle = function()
  if M.is_enabled() then
    -- Prevent toggle from disabling the relay immediately after starting up.
    if last_enabled_ms ~= nil and (vim.uv.now() - last_enabled_ms) <= TOGGLE_GUARD_MS then
      return
    end
    M.disable()
  else
    M.enable()
  end
end

return M
