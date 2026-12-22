local DEFAULT_UPDATES_PER_SECOND = 30
local DEFAULT_HOST = '127.0.0.1'
local DEFAULT_PORT = 38379

---@class WtrUserOptions
---@field enabled? boolean Enabled on startup?
---@field host? string Bind address for the WebSocket server (defaults to 127.0.0.1, or 0.0.0.0 when allow_network_access is true).
---@field port? integer TCP port for the WebSocket server (0 selects an ephemeral port).
---@field allow_network_access? boolean Allow other computers on local network to access websocket interface.
---@field allowed_hosts? string[] Similar to CORS. Choose which urls are allowed to connect to the websocket interface.
---@field updates_per_second? number How many times per second to sync text.

---@class WtrOptions
---@field host string
---@field port integer
---@field updates_per_second number
---@field allow_network_access boolean
---@field allowed_hosts string[]

local M = {}

---@param user_opts WtrUserOptions
---@return WtrOptions
local function resolve_opts(user_opts)
  local allow_network_access = user_opts.allow_network_access == true
  local default_host = allow_network_access and '0.0.0.0' or DEFAULT_HOST

  return {
    host = user_opts.host or default_host,
    port = user_opts.port or DEFAULT_PORT,
    updates_per_second = user_opts.updates_per_second or DEFAULT_UPDATES_PER_SECOND,
    allow_network_access = allow_network_access,
    allowed_hosts = user_opts.allowed_hosts and vim.deepcopy(user_opts.allowed_hosts) or {},
  }
end

---@type WtrOptions
M.opts = resolve_opts({})

---@type WtrUserOptions?
M.user_opts = nil

---@param user_opts? WtrUserOptions
M.set_opts = function(user_opts)
  user_opts = user_opts or {}
  M.user_opts = vim.deepcopy(user_opts)
  M.opts = resolve_opts(user_opts)
end

return M
