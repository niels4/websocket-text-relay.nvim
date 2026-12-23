local M = {}

---@class WsApiClient
---@field send fun(payload: string)
---@field name string
---@field is_editor boolean

---@type table<uv.uv_tcp_t, WsApiClient>
M.clients = {}

M.clear = function()
  for k in pairs(M.clients) do
    M.clients[k] = nil
  end
end

return M
