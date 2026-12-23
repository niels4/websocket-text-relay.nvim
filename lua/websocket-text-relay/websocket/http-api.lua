local M = {}

---@alias HttpSendFn fun(data: table)
---@alias HttpSendErrorFn fun(code: integer, data: table)
---@alias HttpRouteHandler fun(send: HttpSendFn, send_error: HttpSendErrorFn)

---@param send HttpSendFn
local function status(send)
  send({ status = 'ok' })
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
