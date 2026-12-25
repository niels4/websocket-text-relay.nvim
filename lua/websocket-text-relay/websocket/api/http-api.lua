local state = require('websocket-text-relay.websocket.state')

local M = {}

---@alias HttpSendFn fun(data: table)
---@alias HttpSendErrorFn fun(code: integer, data: table)
---@alias HttpRouteHandler fun(send: HttpSendFn, send_error: HttpSendErrorFn)

---@class StatusServerInfo
---@field pid integer

---@class StatusClientInfo
---@field id integer
---@field name string
---@field isEditor boolean
---@field pid? integer
---@field watchedFiles string[]

---@class StatusResponse
---@field server StatusServerInfo
---@field watchedFiles string[]
---@field clients StatusClientInfo[]

---@param send HttpSendFn
local function status(send)
  ---@type StatusClientInfo[]
  local clients = {}
  for _, api_client in pairs(state.clients) do
    ---@type StatusClientInfo
    local entry = {
      id = api_client.id,
      name = api_client.name,
      isEditor = api_client.is_editor,
      watchedFiles = state.get_client_watched_files(api_client),
    }
    if api_client.pid ~= nil and api_client.pid > 0 then
      entry.pid = api_client.pid
    end
    table.insert(clients, entry)
  end
  table.sort(clients, function(a, b)
    return a.id < b.id
  end)

  ---@type StatusResponse
  local response = {
    server = {
      pid = math.floor(vim.uv.os_getpid()),
    },
    watchedFiles = state.get_watched_files(),
    clients = clients,
  }
  send(response)
end

---@type table<string, HttpRouteHandler?>
local routes = {
  ['/status'] = status,
}

---@param url string
---@param send HttpSendFn
---@param send_error HttpSendErrorFn
M.on_request = function(url, send, send_error)
  local handler = routes[url]
  if handler then
    handler(send, send_error)
  else
    send_error(404, { error = 'Not found' })
  end
end

return M
