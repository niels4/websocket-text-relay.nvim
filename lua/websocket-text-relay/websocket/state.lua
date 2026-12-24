local M = {}

---@class WsApiClient
---@field id integer
---@field send WsSendFn
---@field name string
---@field is_editor boolean
---@field pid? integer
---@field watched_files table<string, string> Map of exact `raw_ends_with` -> normalized `norm_suffix`.

---@type table<uv.uv_tcp_t, WsApiClient>
M.clients = {}

---@type table<string, integer>
M.watched_refcounts = {}

---@type integer
M.watched_version = 0

local next_id = 0

---Allocate the next monotonically increasing client connection id (starting at 1).
---@return integer
M.next_client_id = function()
  next_id = next_id + 1
  return next_id
end

---Add a `(raw_ends_with -> norm_suffix)` watch to `api_client`.
---Returns `(false, false)` if `raw_ends_with` is already watched by `api_client`.
---Returns `(true, global_changed)` when newly added; `global_changed` is true iff `norm_suffix` transitioned 0 -> 1.
---Bumps `M.watched_version` when `global_changed` is true.
---@param api_client WsApiClient
---@param raw_ends_with string
---@param norm_suffix string
---@return boolean added
---@return boolean global_changed
M.add_watch = function(api_client, raw_ends_with, norm_suffix)
  if api_client.watched_files[raw_ends_with] ~= nil then
    return false, false
  end

  api_client.watched_files[raw_ends_with] = norm_suffix
  local prev = M.watched_refcounts[norm_suffix] or 0
  M.watched_refcounts[norm_suffix] = prev + 1
  local global_changed = prev == 0
  if global_changed then
    M.watched_version = M.watched_version + 1
  end
  return true, global_changed
end

---Remove an exact `raw_ends_with` watch from `api_client`.
---Returns `(false, false)` if not present.
---Returns `(true, global_changed)` when removed; `global_changed` is true iff `norm_suffix` transitioned 1 -> 0.
---Bumps `M.watched_version` when `global_changed` is true.
---@param api_client WsApiClient
---@param raw_ends_with string
---@return boolean removed
---@return boolean global_changed
M.remove_watch = function(api_client, raw_ends_with)
  local norm_suffix = api_client.watched_files[raw_ends_with]
  if norm_suffix == nil then
    return false, false
  end

  api_client.watched_files[raw_ends_with] = nil
  local next_count = (M.watched_refcounts[norm_suffix] or 0) - 1
  local global_changed = false
  if next_count <= 0 then
    M.watched_refcounts[norm_suffix] = nil
    global_changed = true
    M.watched_version = M.watched_version + 1
  else
    M.watched_refcounts[norm_suffix] = next_count
  end
  return true, global_changed
end

---Remove `client` from `M.clients` and decrement refcounts for all its watches.
---Bumps `M.watched_version` at most once if one or more global suffixes were removed.
---@param client uv.uv_tcp_t
---@return boolean removed
---@return boolean global_changed
M.remove_client = function(client)
  local api_client = M.clients[client]
  if not api_client then
    return false, false
  end

  M.clients[client] = nil
  local global_changed = false
  for raw_ends_with, norm_suffix in pairs(api_client.watched_files) do
    api_client.watched_files[raw_ends_with] = nil
    local next_count = (M.watched_refcounts[norm_suffix] or 0) - 1
    if next_count <= 0 then
      M.watched_refcounts[norm_suffix] = nil
      global_changed = true
    else
      M.watched_refcounts[norm_suffix] = next_count
    end
  end

  if global_changed then
    M.watched_version = M.watched_version + 1
  end
  return true, global_changed
end

---Return all globally watched normalized suffixes sorted ascending.
---@return string[]
M.get_watched_files = function()
  ---@type string[]
  local suffixes = {}
  for norm_suffix in pairs(M.watched_refcounts) do
    suffixes[#suffixes + 1] = norm_suffix
  end
  table.sort(suffixes)
  return suffixes
end

---Return all exact `raw_ends_with` keys watched by `api_client` sorted ascending.
---@param api_client WsApiClient
---@return string[]
M.get_client_watched_files = function(api_client)
  ---@type string[]
  local keys = {}
  for raw_ends_with in pairs(api_client.watched_files) do
    keys[#keys + 1] = raw_ends_with
  end
  table.sort(keys)
  return keys
end

---Clear all clients, refcounts, `next_id`, and `watched_version`.
M.clear = function()
  for k in pairs(M.clients) do
    M.clients[k] = nil
  end
  for k in pairs(M.watched_refcounts) do
    M.watched_refcounts[k] = nil
  end
  next_id = 0
  M.watched_version = 0
end

return M
