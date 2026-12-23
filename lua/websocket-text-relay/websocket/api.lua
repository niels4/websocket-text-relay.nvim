local M = {}

---@type table<uv.uv_tcp_t, fun(opcode: integer, payload: string)>
local clients = {}

---@param client uv.uv_tcp_t
---@param send fun(opcode: integer, payload: string)
M.on_connect = function(client, send)
  clients[client] = send
end

---@param client uv.uv_tcp_t
M.on_disconnect = function(client)
  clients[client] = nil
end

---@param _client uv.uv_tcp_t
---@param _message string
M.on_message = function(_client, _message)
  -- we'll handle parsing the message and routing based on api_code later
end

M.on_server_stop = function()
  clients = {}
end

return M
