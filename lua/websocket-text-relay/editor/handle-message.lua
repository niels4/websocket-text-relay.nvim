local client_codec = require('websocket-text-relay.websocket.client-codec')
local path_match = require('websocket-text-relay.websocket.path-match')
local state = require('websocket-text-relay.editor.state')

local M = {}

---@param files string[]
local function handle_watched_files(files)
  ---@type string[]
  local normalized = {}
  for i = 1, #files do
    local norm_suffix = path_match.normalize(files[i])
    if norm_suffix then
      normalized[#normalized + 1] = norm_suffix
    end
  end
  state.watched_suffixes = normalized

  state.reconcile_all_buffers()
end

---@param ends_with string
local function handle_request_file(ends_with)
  if not state.is_connected() then
    return
  end
  local norm_suffix = path_match.normalize(ends_with)
  if not norm_suffix then
    return
  end
  local bufs = vim.api.nvim_list_bufs()
  for i = 1, #bufs do
    local buf = bufs[i]
    local raw_name, norm_name = state.get_eligible_buffer_path(buf)
    if raw_name and norm_name and path_match.matches_suffix(norm_name, norm_suffix) then
      state.cancel_buffer_throttle(buf)
      state.send_relay_file(raw_name, state.get_buffer_contents(buf))
    end
  end
end

---@param payload string
M.on_message = function(payload)
  local msg = client_codec.parse_server_message(payload)
  if not msg then
    return
  end
  if msg.api_code == client_codec.RESPONSE_API_CODES.WATCHED_FILES then
    ---@cast msg WsWatchedFilesServerMessage
    handle_watched_files(msg.files)
  elseif msg.api_code == client_codec.RESPONSE_API_CODES.REQUEST_FILE then
    ---@cast msg WsRequestFileServerMessage
    handle_request_file(msg.ends_with)
  end
end

return M
