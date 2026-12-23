local M = {}

local RESPONSE_API_CODES = {
  FILE_UPDATE = 0x20,
  WATCHED_FILES = 0x21,
  LOG = 0x22,
  REQUEST_FILE = 0x23,
  ECHO_RESPONSE = 0xFD,
}

local LOG_LEVELS = {
  DEBUG = 0x00,
  INFO = 0x01,
  WARN = 0x02,
  ERROR = 0x03,
}

---@type table<uv.uv_tcp_t, fun(payload: string) | nil>
local clients = {}

---@param client uv.uv_tcp_t
---@param message string
local function echo_request(client, message)
  local send = clients[client]
  if not send then
    return
  end
  send(string.char(RESPONSE_API_CODES.ECHO_RESPONSE) .. message:sub(2))
end

---@param client uv.uv_tcp_t
---@param message string
local function not_implemented(client, message)
  local send = clients[client]
  if not send then
    return
  end

  local api_code = message:byte(1)
  local err_msg = api_code and ('Unsupported api_code: 0x%02X'):format(api_code) or 'Empty binary message'
  send(string.char(RESPONSE_API_CODES.LOG, LOG_LEVELS.ERROR) .. err_msg)
end

local api_handlers = {
  [0x01] = not_implemented,
  [0x02] = not_implemented,
  [0x03] = not_implemented,
  [0x04] = not_implemented,
  [0xFC] = echo_request,
}

---@param client uv.uv_tcp_t
---@param send fun(payload: string)
M.on_connect = function(client, send)
  clients[client] = send
end

---@param client uv.uv_tcp_t
M.on_disconnect = function(client)
  clients[client] = nil
end

---@param client uv.uv_tcp_t
---@param message string
M.on_message = function(client, message)
  local api_code = message:byte(1)
  local handler = api_handlers[api_code]
  if handler then
    handler(client, message)
  else
    not_implemented(client, message)
  end
end

M.on_server_stop = function()
  clients = {}
end

return M
