local message_encoder = require('websocket-text-relay.websocket.message-encoder')
local message_parser = require('websocket-text-relay.websocket.message-parser')
local path_match = require('websocket-text-relay.websocket.path-match')
local state = require('websocket-text-relay.websocket.state')

local REQUEST_API_CODES = message_parser.REQUEST_API_CODES
local LOG_LEVELS = message_encoder.LOG_LEVELS

local M = {}

---@class WsTargetClient
---@field client uv.uv_tcp_t
---@field api WsApiClient

---@class WsRelayMatch
---@field client uv.uv_tcp_t
---@field api WsApiClient
---@field raw_ends_with string

---@param apiClient WsApiClient
---@param level integer
---@param msg string
local function send_log(apiClient, level, msg)
  apiClient.send(message_encoder.encode_log(level, msg))
end

---@param exclude_client? uv.uv_tcp_t
---@return WsTargetClient[]
local function snapshot_editors(exclude_client)
  ---@type WsTargetClient[]
  local targets = {}
  for c, api in pairs(state.clients) do
    if c ~= exclude_client and api.is_editor then
      targets[#targets + 1] = { client = c, api = api }
    end
  end
  if #targets > 1 then
    table.sort(targets, function(a, b)
      return a.api.id < b.api.id
    end)
  end
  return targets
end

---@return integer
local function current_watched_version()
  return state.watched_version
end

local function broadcast_watched_files()
  local ver = current_watched_version()
  local payload = message_encoder.encode_watched_files(state.get_watched_files())
  if not payload then
    return
  end

  local targets = snapshot_editors(nil)
  for _, target in ipairs(targets) do
    if current_watched_version() ~= ver then
      break
    end
    if state.clients[target.client] == target.api and target.api.is_editor then
      target.api.send(payload)
    end
  end
end

---@param watcher_client uv.uv_tcp_t
---@param norm_suffix string
local function send_request_file(watcher_client, norm_suffix)
  local payload = message_encoder.encode_request_file(norm_suffix)
  local targets = snapshot_editors(watcher_client)
  for _, target in ipairs(targets) do
    if state.clients[target.client] == target.api and target.api.is_editor then
      target.api.send(payload)
    end
  end
end

---@param client uv.uv_tcp_t
---@param msg WsInitMessage
local function init(client, msg)
  local apiClient = state.clients[client]
  apiClient.is_editor = msg.is_editor
  apiClient.pid = msg.pid
  apiClient.name = msg.name

  if msg.is_editor then
    local payload = message_encoder.encode_watched_files(state.get_watched_files())
    if payload then
      apiClient.send(payload)
    end
  end
end

---@param client uv.uv_tcp_t
---@param msg WsWatchFileMessage
local function watch_file(client, msg)
  local apiClient = state.clients[client]
  local norm, err = path_match.normalize(msg.ends_with)
  if not norm then
    send_log(apiClient, LOG_LEVELS.ERROR, err or 'Invalid watch path')
    return
  end

  local added, global_changed = state.add_watch(apiClient, msg.ends_with, norm)
  if not added then
    return
  end

  if global_changed then
    broadcast_watched_files()
    if not state.clients[client] then
      return
    end
  end

  send_request_file(client, norm)
end

---@param client uv.uv_tcp_t
---@param msg WsUnwatchFileMessage
local function unwatch_file(client, msg)
  local apiClient = state.clients[client]
  local norm, err = path_match.normalize(msg.ends_with)
  if not norm then
    send_log(apiClient, LOG_LEVELS.ERROR, err or 'Invalid watch path')
    return
  end

  local removed, global_changed = state.remove_watch(apiClient, msg.ends_with)
  if removed and global_changed then
    broadcast_watched_files()
  end
end

---@param client uv.uv_tcp_t
---@param msg WsRelayFileMessage
local function relay_file(client, msg)
  local apiClient = state.clients[client]
  local norm_file, err = path_match.normalize(msg.file_name)
  if not norm_file then
    send_log(apiClient, LOG_LEVELS.ERROR, err or 'Invalid file path')
    return
  end

  ---@type WsRelayMatch[]
  local matches = {}
  for other, other_api in pairs(state.clients) do
    if other ~= client then
      for raw_ends_with, norm_suffix in pairs(other_api.watched_files) do
        if path_match.matches_suffix(norm_file, norm_suffix) then
          matches[#matches + 1] = {
            client = other,
            api = other_api,
            raw_ends_with = raw_ends_with,
          }
        end
      end
    end
  end

  if #matches == 0 then
    return
  end

  if #matches > 1 then
    table.sort(matches, function(a, b)
      if a.api.id ~= b.api.id then
        return a.api.id < b.api.id
      end
      return a.raw_ends_with < b.raw_ends_with
    end)
  end

  local contents = msg.contents_offset <= #msg.raw_message and msg.raw_message:sub(msg.contents_offset) or ''
  for _, m in ipairs(matches) do
    if state.clients[m.client] == m.api then
      local payload = message_encoder.encode_file_update(m.raw_ends_with, contents)
      if payload then
        m.api.send(payload)
      end
    end
  end
end

---@param client uv.uv_tcp_t
---@param msg WsEchoRequestMessage
local function echo_request(client, msg)
  state.clients[client].send(message_encoder.encode_echo_response(msg.raw_message, msg.data_offset))
end

---@param client uv.uv_tcp_t
---@param send WsSendFn
M.on_connect = function(client, send)
  state.clients[client] = {
    id = state.next_client_id(),
    send = send,
    name = '',
    is_editor = false,
    watched_files = {},
  }
end

---@param client uv.uv_tcp_t
M.on_disconnect = function(client)
  local removed, global_changed = state.remove_client(client)
  if removed and global_changed then
    broadcast_watched_files()
  end
end

---@param client uv.uv_tcp_t
---@param message string
M.on_message = function(client, message)
  local apiClient = state.clients[client]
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
    ---@cast parsed WsWatchFileMessage
    watch_file(client, parsed)
  elseif parsed.api_code == REQUEST_API_CODES.UNWATCH_FILE then
    ---@cast parsed WsUnwatchFileMessage
    unwatch_file(client, parsed)
  elseif parsed.api_code == REQUEST_API_CODES.RELAY_FILE then
    ---@cast parsed WsRelayFileMessage
    relay_file(client, parsed)
  else -- REQUEST_API_CODES.ECHO_REQUEST
    ---@cast parsed WsEchoRequestMessage
    echo_request(client, parsed)
  end
end

M.on_server_stop = function()
  state.clear()
end

return M
