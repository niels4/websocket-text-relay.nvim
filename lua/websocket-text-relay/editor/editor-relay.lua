local client_codec = require('websocket-text-relay.websocket.client-codec')
local handle_message = require('websocket-text-relay.editor.handle-message')
local setup_autocmds = require('websocket-text-relay.editor.setup-autocmds')
local state = require('websocket-text-relay.editor.state')
local ws_client = require('websocket-text-relay.editor.ws-client')

---@class WtrEditorRelayStartOpts
---@field host string
---@field port integer
---@field updates_per_second number
---@field on_open? fun()
---@field on_close? fun(code?: integer, reason?: string)

local M = {}

local session_id = 0

---@return boolean
M.is_running = function()
  return state.running
end

---@return boolean
M.is_connected = function()
  return state.is_connected()
end

---Idempotent when already running (`if state.running then return end`).
---@param opts WtrEditorRelayStartOpts
M.start = function(opts)
  if state.running then
    return
  end

  state.running = true
  session_id = session_id + 1
  local my_session = session_id
  state.throttle_ms = math.max(1, math.floor(1000 / opts.updates_per_second))
  state.watched_suffixes = {}
  state.received_initial_watched_files = false

  setup_autocmds.setup()

  ws_client.connect({
    host = opts.host,
    port = opts.port,

    on_open = function()
      if session_id ~= my_session or not state.running then
        return
      end
      state.received_initial_watched_files = false
      local init_payload = client_codec.encode_init(true, math.floor(vim.uv.os_getpid()), 'neovim')
      if init_payload then
        ws_client.send_binary(init_payload)
      end
      if opts.on_open ~= nil then
        opts.on_open()
      end
    end,

    on_message = function(payload)
      if session_id ~= my_session or not state.running then
        return
      end
      handle_message.on_message(payload)
    end,

    on_close = function(code, reason)
      if session_id ~= my_session then
        return
      end
      state.running = false
      setup_autocmds.clear()
      state.clear()
      if opts.on_close ~= nil then
        opts.on_close(code, reason)
      end
    end,
  })
end

M.stop = function()
  state.running = false
  session_id = session_id + 1
  setup_autocmds.clear()
  state.clear()
  ws_client.close()
end

return M
