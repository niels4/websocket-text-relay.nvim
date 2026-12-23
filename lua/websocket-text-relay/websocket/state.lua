local M = {}

---@class WsApiClient
---@field id integer
---@field send fun(payload: string)
---@field name string
---@field is_editor boolean
---@field pid? integer

---@type table<uv.uv_tcp_t, WsApiClient>
M.clients = {}

local next_id = 0

---Allocate the next monotonically increasing client connection id (starting at 1).
---@return integer
M.next_client_id = function()
  next_id = next_id + 1
  return next_id
end

M.clear = function()
  for k in pairs(M.clients) do
    M.clients[k] = nil
  end
  next_id = 0
end

return M
