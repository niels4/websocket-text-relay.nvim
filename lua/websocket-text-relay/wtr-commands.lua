local editor_relay = require('websocket-text-relay.editor-relay')
local options = require('websocket-text-relay.options')
local server_thread = require('websocket-text-relay.websocket.server-thread')
local M = {}

local TOGGLE_GUARD_MS = 1000

---@type integer?
local last_enabled_ms = nil

---@return boolean
M.is_enabled = function()
  return server_thread.is_running()
end

---@return integer?
M.get_port = function()
  return server_thread.get_port()
end

---@return boolean, string?
M.enable = function()
  if server_thread.is_running() then
    return true, nil
  end

  local port, err = server_thread.start(options.opts)
  if not port then
    return false, err
  end

  editor_relay.start({
    host = options.opts.host,
    port = port,
    updates_per_second = options.opts.updates_per_second,
  })

  last_enabled_ms = vim.uv.now()
  vim.notify('WTR Enabled')
  return true, nil
end

M.disable = function()
  if not server_thread.is_running() and not editor_relay.is_running() then
    return
  end

  last_enabled_ms = nil
  editor_relay.stop()
  server_thread.stop()
  vim.notify('WTR disabled')
end

M.toggle = function()
  if server_thread.is_running() then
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
