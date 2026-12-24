local client_codec = require('websocket-text-relay.websocket.client-codec')
local path_match = require('websocket-text-relay.websocket.path-match')
local util = require('websocket-text-relay.util')
local ws_client = require('websocket-text-relay.websocket.ws-client')

---@class WtrEditorRelayStartOpts
---@field host string
---@field port integer
---@field updates_per_second number
---@field on_open? fun()
---@field on_close? fun(code?: integer, reason?: string)

---@class WtrAttachedBuf
---@field active boolean
---@field attached boolean
---@field trigger? fun()
---@field close_throttle? fun()
---@field cancel_throttle? fun()

local M = {}

local AUGROUP_NAME = 'WebsocketTextRelayEditor'

local running = false
local session_id = 0
local throttle_ms = 33
---@type WtrWsClient?
local client = nil
---@type string[]
local watched_suffixes = {}
local received_initial_watched_files = false
---@type table<integer, WtrAttachedBuf?>
local attached_bufs = {}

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
M.is_running = function()
  return running
end

---@return boolean
M.is_connected = function()
  local active_client = client
  return running and active_client ~= nil and active_client.is_open()
end

---@param buf integer
---@return string? raw_name
---@return string? norm_name
local function get_eligible_buffer_path(buf)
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
local function matches_any_watched(norm_name)
  for i = 1, #watched_suffixes do
    local suffix = watched_suffixes[i]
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
local function deactivate_buffer(buf)
  local entry = attached_bufs[buf]
  if not entry then
    return
  end
  entry.active = false
  close_entry_throttle(entry)
  if not entry.attached then
    attached_bufs[buf] = nil
  end
end

local function deactivate_all_buffers()
  for buf in pairs(attached_bufs) do
    deactivate_buffer(buf)
  end
end

---@param raw_name string
---@param contents string
local function send_relay_file(raw_name, contents)
  local active_client = client
  if not running or not active_client or not active_client.is_open() then
    return
  end
  local payload = client_codec.encode_relay_file(raw_name, contents)
  if not payload then
    return
  end
  active_client.send_binary(payload)
end

---@param buf integer
---@param entry? WtrAttachedBuf
local function send_buffer(buf, entry)
  if not M.is_connected() then
    return
  end
  if entry ~= nil and (not entry.active or attached_bufs[buf] ~= entry) then
    return
  end
  local raw_name, norm_name = get_eligible_buffer_path(buf)
  if not raw_name or not norm_name or not matches_any_watched(norm_name) then
    deactivate_buffer(buf)
    return
  end
  send_relay_file(raw_name, M.get_buffer_contents(buf))
end

---@param buf integer
---@param entry WtrAttachedBuf
local function attach_throttle(buf, entry)
  local throttled, close_fn, cancel_fn = util.throttle(function()
    send_buffer(buf, entry)
  end, throttle_ms)
  entry.trigger = throttled
  entry.close_throttle = close_fn
  entry.cancel_throttle = cancel_fn
end

---@param buf integer
---@return boolean newly_activated
local function ensure_attached(buf)
  local existing = attached_bufs[buf]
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
  attached_bufs[buf] = entry

  local ok = vim.api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if not entry.active then
        entry.attached = false
        close_entry_throttle(entry)
        if attached_bufs[buf] == entry then
          attached_bufs[buf] = nil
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
      if attached_bufs[buf] == entry then
        attached_bufs[buf] = nil
      end
    end,
  })

  if not ok then
    entry.active = false
    entry.attached = false
    close_entry_throttle(entry)
    if attached_bufs[buf] == entry then
      attached_bufs[buf] = nil
    end
    return false
  end

  return true
end

---@param buf integer
---@return boolean matched
---@return boolean newly_activated
---@return string? raw_name
local function reconcile_buffer(buf)
  local raw_name, norm_name = get_eligible_buffer_path(buf)
  if not raw_name or not norm_name or not matches_any_watched(norm_name) then
    deactivate_buffer(buf)
    return false, false, nil
  end
  local newly_activated = ensure_attached(buf)
  return true, newly_activated, raw_name
end

local function reconcile_all_buffers()
  local bufs = vim.api.nvim_list_bufs()
  ---@type table<integer, boolean>
  local seen = {}
  for i = 1, #bufs do
    local buf = bufs[i]
    seen[buf] = true
    reconcile_buffer(buf)
  end
  for buf in pairs(attached_bufs) do
    if not seen[buf] then
      deactivate_buffer(buf)
    end
  end

  if not received_initial_watched_files then
    for i = 1, #bufs do
      local buf = bufs[i]
      local entry = attached_bufs[buf]
      if entry and entry.active then
        send_buffer(buf, entry)
      end
    end
    received_initial_watched_files = true
  end
end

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
  watched_suffixes = normalized

  reconcile_all_buffers()
end

---@param ends_with string
local function handle_request_file(ends_with)
  if not M.is_connected() then
    return
  end
  local norm_suffix = path_match.normalize(ends_with)
  if not norm_suffix then
    return
  end
  local bufs = vim.api.nvim_list_bufs()
  for i = 1, #bufs do
    local buf = bufs[i]
    local raw_name, norm_name = get_eligible_buffer_path(buf)
    if raw_name and norm_name and path_match.matches_suffix(norm_name, norm_suffix) then
      local entry = attached_bufs[buf]
      if entry and entry.cancel_throttle then
        entry.cancel_throttle()
      end
      send_relay_file(raw_name, M.get_buffer_contents(buf))
    end
  end
end

---@param payload string
local function handle_server_message(payload)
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

local function setup_autocmds()
  local group = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile' }, {
    group = group,
    callback = function(ev)
      if not running then
        return
      end
      local matched, newly_activated, raw_name = reconcile_buffer(ev.buf)
      if matched and newly_activated and raw_name then
        send_relay_file(raw_name, M.get_buffer_contents(ev.buf))
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufFilePost', {
    group = group,
    callback = function(ev)
      if not running then
        return
      end
      local matched, _, raw_name = reconcile_buffer(ev.buf)
      if matched and raw_name then
        local entry = attached_bufs[ev.buf]
        if entry and entry.cancel_throttle then
          entry.cancel_throttle()
        end
        send_relay_file(raw_name, M.get_buffer_contents(ev.buf))
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout', 'BufUnload' }, {
    group = group,
    callback = function(ev)
      deactivate_buffer(ev.buf)
    end,
  })
end

---Idempotent when already running (`if running then return end`).
---@param opts WtrEditorRelayStartOpts
M.start = function(opts)
  if running then
    return
  end

  running = true
  session_id = session_id + 1
  local my_session = session_id
  throttle_ms = math.max(1, math.floor(1000 / opts.updates_per_second))
  watched_suffixes = {}
  received_initial_watched_files = false

  setup_autocmds()

  client = ws_client.connect({
    host = opts.host,
    port = opts.port,

    on_open = function()
      if session_id ~= my_session or not running then
        return
      end
      received_initial_watched_files = false
      local active_client = client
      if not active_client then
        return
      end
      local init_payload = client_codec.encode_init(true, math.floor(vim.uv.os_getpid()), 'neovim')
      if init_payload then
        active_client.send_binary(init_payload)
      end
      if opts.on_open ~= nil then
        opts.on_open()
      end
    end,

    on_message = function(payload)
      if session_id ~= my_session or not running then
        return
      end
      handle_server_message(payload)
    end,

    on_close = function(code, reason)
      if session_id ~= my_session then
        return
      end
      running = false
      client = nil
      watched_suffixes = {}
      received_initial_watched_files = false
      vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })
      deactivate_all_buffers()
      if opts.on_close ~= nil then
        opts.on_close(code, reason)
      end
    end,
  })
end

M.stop = function()
  running = false
  session_id = session_id + 1
  vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })
  watched_suffixes = {}
  received_initial_watched_files = false
  deactivate_all_buffers()
  local active_client = client
  client = nil
  if active_client then
    active_client.close()
  end
end

return M
