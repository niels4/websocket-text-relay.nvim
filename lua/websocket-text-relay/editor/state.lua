local client_codec = require('websocket-text-relay.websocket.client-codec')
local path_match = require('websocket-text-relay.websocket.path-match')
local util = require('websocket-text-relay.editor.util')
local ws_client = require('websocket-text-relay.editor.ws-client')

---@class WtrAttachedBuf
---@field active boolean
---@field attached boolean
---@field trigger? fun()
---@field close_throttle? fun()
---@field cancel_throttle? fun()

local M = {}

---@type boolean
M.running = false
---@type integer
M.throttle_ms = 33
---@type string[]
M.watched_suffixes = {}
---@type boolean
M.received_initial_watched_files = false
---@type table<integer, WtrAttachedBuf?>
M.attached_bufs = {}

---Serialize a loaded buffer matching Neovim's on-disk byte representation
---(0 bytes for empty non-binary buffers; `fileformat` line endings; trailing EOL when
---`eol or (not binary and fixeol)`).
---@param buf integer
---@return string
M.get_buffer_contents = function(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local bo = vim.bo[buf]
  if #lines == 0 or (#lines == 1 and lines[1] == '' and not bo.binary) then
    return ''
  end
  local ff = bo.fileformat
  local eol = (ff == 'dos' and '\r\n') or (ff == 'mac' and '\r') or '\n'
  local text = table.concat(lines, eol)
  if bo.eol or (not bo.binary and bo.fixeol) then
    return text .. eol
  end
  return text
end

---@return boolean
M.is_connected = function()
  return M.running and ws_client.is_open()
end

---@param buf integer
---@return string? raw_name
---@return string? norm_name
M.get_eligible_buffer_path = function(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return nil, nil
  end
  local bo = vim.bo[buf]
  if not bo.buflisted or bo.buftype ~= '' then
    return nil, nil
  end
  local raw_name = vim.api.nvim_buf_get_name(buf)
  if #raw_name == 0 then
    return nil, nil
  end
  local norm_name = path_match.normalize(raw_name)
  if not norm_name then
    return nil, nil
  end
  return raw_name, norm_name
end

---@param norm_name string
---@return boolean
M.matches_any_watched = function(norm_name)
  for i = 1, #M.watched_suffixes do
    local suffix = M.watched_suffixes[i]
    if suffix and path_match.matches_suffix(norm_name, suffix) then
      return true
    end
  end
  return false
end

---@param entry WtrAttachedBuf
local function close_entry_throttle(entry)
  local close_fn = entry.close_throttle
  entry.trigger = nil
  entry.close_throttle = nil
  entry.cancel_throttle = nil
  if close_fn then
    close_fn()
  end
end

---@param buf integer
M.cancel_buffer_throttle = function(buf)
  local entry = M.attached_bufs[buf]
  if entry and entry.cancel_throttle then
    entry.cancel_throttle()
  end
end

---@param buf integer
M.deactivate_buffer = function(buf)
  local entry = M.attached_bufs[buf]
  if not entry then
    return
  end
  entry.active = false
  close_entry_throttle(entry)
  if not entry.attached then
    M.attached_bufs[buf] = nil
  end
end

M.deactivate_all_buffers = function()
  for buf in pairs(M.attached_bufs) do
    M.deactivate_buffer(buf)
  end
end

---@param raw_name string
---@param contents string
M.send_relay_file = function(raw_name, contents)
  if not M.running or not ws_client.is_open() then
    return
  end
  local payload = client_codec.encode_relay_file(raw_name, contents)
  if not payload then
    return
  end
  ws_client.send_binary(payload)
end

---@param buf integer
---@param entry? WtrAttachedBuf
local function send_buffer(buf, entry)
  if not M.is_connected() then
    return
  end
  if entry ~= nil and (not entry.active or M.attached_bufs[buf] ~= entry) then
    return
  end
  local raw_name, norm_name = M.get_eligible_buffer_path(buf)
  if not raw_name or not norm_name or not M.matches_any_watched(norm_name) then
    M.deactivate_buffer(buf)
    return
  end
  M.send_relay_file(raw_name, M.get_buffer_contents(buf))
end

---@param buf integer
---@param entry WtrAttachedBuf
local function attach_throttle(buf, entry)
  local throttled, close_fn, cancel_fn = util.throttle(function()
    send_buffer(buf, entry)
  end, M.throttle_ms)
  entry.trigger = throttled
  entry.close_throttle = close_fn
  entry.cancel_throttle = cancel_fn
end

---@param buf integer
---@return boolean newly_activated
local function ensure_attached(buf)
  local existing = M.attached_bufs[buf]
  if existing and existing.attached then
    if existing.active then
      return false
    end
    attach_throttle(buf, existing)
    existing.active = true
    return true
  end

  ---@type WtrAttachedBuf
  local entry = {
    active = true,
    attached = true,
  }
  attach_throttle(buf, entry)
  M.attached_bufs[buf] = entry

  local ok = vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if not entry.active then
        entry.attached = false
        close_entry_throttle(entry)
        if M.attached_bufs[buf] == entry then
          M.attached_bufs[buf] = nil
        end
        return true
      end
      local trigger = entry.trigger
      if trigger then
        trigger()
      end
      return false
    end,
    on_reload = function()
      if not entry.active then
        return
      end
      local trigger = entry.trigger
      if trigger then
        trigger()
      end
    end,
    on_detach = function()
      entry.active = false
      entry.attached = false
      close_entry_throttle(entry)
      if M.attached_bufs[buf] == entry then
        M.attached_bufs[buf] = nil
      end
    end,
  })

  if not ok then
    entry.active = false
    entry.attached = false
    close_entry_throttle(entry)
    if M.attached_bufs[buf] == entry then
      M.attached_bufs[buf] = nil
    end
    return false
  end

  return true
end

---@param buf integer
---@return boolean matched
---@return boolean newly_activated
---@return string? raw_name
M.reconcile_buffer = function(buf)
  local raw_name, norm_name = M.get_eligible_buffer_path(buf)
  if not raw_name or not norm_name or not M.matches_any_watched(norm_name) then
    M.deactivate_buffer(buf)
    return false, false, nil
  end
  local newly_activated = ensure_attached(buf)
  return true, newly_activated, raw_name
end

M.reconcile_all_buffers = function()
  local bufs = vim.api.nvim_list_bufs()
  ---@type table<integer, boolean>
  local seen = {}
  for i = 1, #bufs do
    local buf = bufs[i]
    seen[buf] = true
    M.reconcile_buffer(buf)
  end
  for buf in pairs(M.attached_bufs) do
    if not seen[buf] then
      M.deactivate_buffer(buf)
    end
  end

  if not M.received_initial_watched_files then
    for i = 1, #bufs do
      local buf = bufs[i]
      local entry = M.attached_bufs[buf]
      if entry and entry.active then
        send_buffer(buf, entry)
      end
    end
    M.received_initial_watched_files = true
  end
end

M.clear = function()
  M.watched_suffixes = {}
  M.received_initial_watched_files = false
  M.deactivate_all_buffers()
end

return M
