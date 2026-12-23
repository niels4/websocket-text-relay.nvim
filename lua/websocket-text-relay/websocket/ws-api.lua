local message_parser = require('websocket-text-relay.websocket.message-parser')

local REQUEST_API_CODES = message_parser.REQUEST_API_CODES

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

---@class WsApiClient
---@field send fun(payload: string)
---@field name string
---@field is_editor boolean

---@type table<uv.uv_tcp_t, WsApiClient>
local clients = {}

---@param apiClient WsApiClient
---@param level integer
---@param msg string
local function send_log(apiClient, level, msg)
  apiClient.send(string.char(RESPONSE_API_CODES.LOG, level) .. msg)
end

---@param client uv.uv_tcp_t
---@param msg WsInitMessage
local function init(client, msg)
  local apiClient = clients[client]
  apiClient.is_editor = msg.is_editor
  apiClient.name = msg.name
end

---@param client uv.uv_tcp_t
---@param msg WsEchoRequestMessage
local function echo_request(client, msg)
  clients[client].send(string.char(RESPONSE_API_CODES.ECHO_RESPONSE) .. msg.raw_message:sub(msg.data_offset))
end

---@param client uv.uv_tcp_t
---@param msg WsRequestMessage
local function not_implemented(client, msg)
  send_log(clients[client], LOG_LEVELS.ERROR, ('Unsupported api_code: 0x%02X'):format(msg.api_code))
end

---@param client uv.uv_tcp_t
---@param send fun(payload: string)
M.on_connect = function(client, send)
  clients[client] = {
    send = send,
    name = '',
    is_editor = false,
  }
end

---@param client uv.uv_tcp_t
M.on_disconnect = function(client)
  clients[client] = nil
end

---@param client uv.uv_tcp_t
---@param message string
M.on_message = function(client, message)
  local apiClient = clients[client]
  if not apiClient then
    return
  end

  local parsed, err = message_parser.parse(message)
  if not parsed then
    send_log(apiClient, LOG_LEVELS.ERROR, err or 'Malformed binary message')
    return
  end

  if parsed.api_code == REQUEST_API_CODES.INIT then
    ---@cast parsed WsInitMessage
    init(client, parsed)
  elseif parsed.api_code == REQUEST_API_CODES.WATCH_FILE then
    not_implemented(client, parsed)
  elseif parsed.api_code == REQUEST_API_CODES.UNWATCH_FILE then
    not_implemented(client, parsed)
  elseif parsed.api_code == REQUEST_API_CODES.RELAY_FILE then
    not_implemented(client, parsed)
  else -- REQUEST_API_CODES.ECHO_REQUEST
    ---@cast parsed WsEchoRequestMessage
    echo_request(client, parsed)
  end
end

M.on_server_stop = function()
  clients = {}
end

return M
