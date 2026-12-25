local DEFAULT_UPDATES_PER_SECOND = 30
local DEFAULT_HOST = '127.0.0.1'
local DEFAULT_PORT = 38379
local INVALID_HOST_PATTERN = '[%s%z\1-\31\127]'
local INVALID_ALLOWED_HOST_PATTERN = '[%s,%z\1-\31\127]'

-- User facing options, defaults not applied
---@class WtrUserOptions
---@field enabled? boolean Enabled on startup?
---@field host? string Bind address for the WebSocket server (defaults to 127.0.0.1, or 0.0.0.0 when allow_network_access is true).
---@field port? integer TCP port for the WebSocket server (0 selects an ephemeral port).
---@field allow_network_access? boolean Allow other computers on local network to access websocket interface.
---@field allowed_hosts? string[] Similar to CORS. Choose which urls are allowed to connect to the websocket interface.
---@field updates_per_second? number How many times per second to sync text.

-- Resolved options with defaults applied to any missing user options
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
  if type(user_opts) ~= 'table' then
    error('options must be a table', 2)
  end

  local enabled = user_opts.enabled
  if enabled ~= nil and type(enabled) ~= 'boolean' then
    error('options.enabled must be a boolean', 2)
  end

  local allow_network_access = user_opts.allow_network_access
  if allow_network_access ~= nil and type(allow_network_access) ~= 'boolean' then
    error('options.allow_network_access must be a boolean', 2)
  end
  local resolved_allow_network = allow_network_access == true

  local host = user_opts.host
  if host == nil then
    host = resolved_allow_network and '0.0.0.0' or DEFAULT_HOST
  else
    if type(host) ~= 'string' or #host == 0 or host:find(INVALID_HOST_PATTERN) ~= nil then
      error('options.host must be a non-empty string without whitespace or control bytes', 2)
    end
    if host:lower() == 'localhost' then
      host = '127.0.0.1'
    end
  end

  local port = user_opts.port
  if port == nil then
    port = DEFAULT_PORT
  elseif type(port) ~= 'number' or port ~= port or port == math.huge or port == -math.huge or math.floor(port) ~= port or port < 0 or port > 65535 then
    error('options.port must be an integer between 0 and 65535', 2)
  end

  local updates_per_second = user_opts.updates_per_second
  if updates_per_second == nil then
    updates_per_second = DEFAULT_UPDATES_PER_SECOND
  elseif type(updates_per_second) ~= 'number' or updates_per_second ~= updates_per_second or updates_per_second == math.huge or updates_per_second <= 0 then
    error('options.updates_per_second must be a finite number greater than 0', 2)
  end

  local allowed_hosts = user_opts.allowed_hosts
  ---@type string[]
  local resolved_allowed_hosts = {}
  if allowed_hosts ~= nil then
    if type(allowed_hosts) ~= 'table' or not vim.islist(allowed_hosts) then
      error('options.allowed_hosts must be a list of non-empty strings', 2)
    end
    for i = 1, #allowed_hosts do
      local entry = allowed_hosts[i]
      if type(entry) ~= 'string' or #entry == 0 or entry:find(INVALID_ALLOWED_HOST_PATTERN) ~= nil then
        error('options.allowed_hosts entries must be non-empty strings without whitespace, commas, or control bytes', 2)
      end
    end
    resolved_allowed_hosts = vim.deepcopy(allowed_hosts)
  end

  return {
    host = host,
    port = port,
    updates_per_second = updates_per_second,
    allow_network_access = resolved_allow_network,
    allowed_hosts = resolved_allowed_hosts,
  }
end

---@type WtrOptions
M.opts = resolve_opts({})

---@type WtrUserOptions?
M.user_opts = nil

---@param user_opts? WtrUserOptions
M.set_opts = function(user_opts)
  ---@type WtrUserOptions
  local input = {}
  if user_opts ~= nil then
    input = user_opts
  end
  local resolved = resolve_opts(input)
  M.user_opts = vim.deepcopy(input)
  M.opts = resolved
end

return M
