local buffer = require('string.buffer')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')

local DEFAULT_HANDSHAKE_TIMEOUT_MS = 5000
local DEFAULT_CLOSE_TIMEOUT_MS = 1000
local INITIAL_RX_BUF_BYTES = 65536
local OPCODE = ws_frame.OPCODE

---@alias WtrWsClientState 'connecting'|'handshaking'|'open'|'closing'|'closed'

---@class WtrWsClientOpts
---@field host string
---@field port integer
---@field handshake_timeout_ms? integer Defaults to 5000.
---@field close_timeout_ms? integer Defaults to 1000.
---@field on_open? fun()
---@field on_message? fun(payload: string)
---@field on_close? fun(code?: integer, reason?: string)
---@field on_error? fun(err: string)

---@class WtrWsClientHandshakeResponse
---@field version string
---@field status_code integer
---@field headers table<string, string>

local M = {}

M.MAX_HTTP_HEADER_BYTES = 8192
M.MAX_WRITE_QUEUE_BYTES = 8 * 1024 * 1024

local session_id = 0
---@type WtrWsClientState
local state = 'closed'
local suppress_data_callbacks = false
local aborted = false
local close_delivered = false
local close_scheduled = false
local waiting_for_close_echo = false
---@type integer?
local pending_close_code = nil
---@type string?
local pending_close_reason = nil
---@type string?
local expected_accept = nil
---@type WtrWsClientOpts?
local active_opts = nil
local active_close_timeout_ms = DEFAULT_CLOSE_TIMEOUT_MS

---@type string[]
local hs_chunks = {}
local hs_total_bytes = 0
local hs_prev_tail = ''

---@type string.buffer?
local rx_buf = nil
---@type WtrWsMessageAssembler?
local assembler = nil

---@type uv.uv_tcp_t?
local tcp = nil
---@type uv.uv_timer_t?
local handshake_timer = nil
---@type uv.uv_timer_t?
local close_timer = nil

---Map bind host ('0.0.0.0', '::', '[::]', 'localhost', '[::1]') to TCP connect IP target.
---@param host string
---@return string
M.normalize_connect_host = function(host)
  local lower = host:lower()
  if lower == '0.0.0.0' or lower == 'localhost' then
    return '127.0.0.1'
  end
  if lower == '::' or lower == '[::]' then
    return '::1'
  end
  if host:sub(1, 1) == '[' and host:sub(-1) == ']' then
    return host:sub(2, -2)
  end
  return host
end

---Format HTTP `Host` header value (`[ipv6]:port` for IPv6, `host:port` for IPv4).
---@param connect_host string
---@param port integer
---@return string
M.format_host_header = function(connect_host, port)
  if connect_host:find(':', 1, true) and connect_host:sub(1, 1) ~= '[' then
    return '[' .. connect_host .. ']:' .. tostring(port)
  end
  return connect_host .. ':' .. tostring(port)
end

---Parse an HTTP/1.1 upgrade response head (up to `\r\n\r\n`).
---@param raw string
---@return WtrWsClientHandshakeResponse?
M.parse_handshake_response = function(raw)
  local head_end = raw:find('\r\n\r\n', 1, true)
  if not head_end then
    return nil
  end

  local head = raw:sub(1, head_end - 1)
  if head:find('\0', 1, true) then
    return nil
  end

  local first_crlf = head:find('\r\n', 1, true)
  local status_line = first_crlf and head:sub(1, first_crlf - 1) or head
  if status_line:find('[\r\n]') then
    return nil
  end

  local version, status_str = status_line:match('^(HTTP/%d+%.%d+) (%d%d%d) .*$')
  if not version or not status_str then
    version, status_str = status_line:match('^(HTTP/%d+%.%d+) (%d%d%d)$')
  end
  if not version or not status_str then
    return nil
  end

  local status_code = tonumber(status_str)
  if not status_code then
    return nil
  end

  ---@type table<string, string>
  local headers = {}
  if first_crlf then
    local pos = first_crlf + 2
    local head_len = #head
    while pos <= head_len do
      local next_crlf = head:find('\r\n', pos, true)
      local line = next_crlf and head:sub(pos, next_crlf - 1) or head:sub(pos)
      if #line == 0 or line:find('[\r\n]') then
        return nil
      end

      local colon = line:find(':', 1, true)
      if not colon or colon <= 1 then
        return nil
      end

      local raw_name = line:sub(1, colon - 1)
      if not raw_name:match("^[!#$%%&'*+%-%.^_`|~0-9A-Za-z]+$") then
        return nil
      end

      local raw_value = line:sub(colon + 1)
      local value = raw_value:match('^[ \t]*(.-)[ \t]*$')
      if not value or value:find('[%z\1-\8\10-\31\127]') then
        return nil
      end

      local key = raw_name:lower()
      ---@type string?
      local existing = headers[key]
      if existing then
        headers[key] = existing .. ', ' .. value
      else
        headers[key] = value
      end

      if not next_crlf then
        break
      end
      pos = next_crlf + 2
    end
  end

  return {
    version = version,
    status_code = math.floor(status_code),
    headers = headers,
  }
end

---Validate parsed HTTP/1.1 101 upgrade response against expected `Sec-WebSocket-Accept`.
---Enforces `HTTP/1.1`, `status_code == 101`, `Upgrade: websocket`, `Connection: Upgrade`,
---`Sec-WebSocket-Accept == expected_accept`, and rejects unsolicited `Sec-WebSocket-Extensions`
---or `Sec-WebSocket-Protocol` headers (RFC 6455 §4.1).
---@param resp WtrWsClientHandshakeResponse
---@param expected_accept_key string
---@return boolean ok
---@return string? err
M.validate_handshake_response = function(resp, expected_accept_key)
  if resp.version ~= 'HTTP/1.1' then
    return false, 'Expected HTTP/1.1 handshake response'
  end
  if resp.status_code ~= 101 then
    return false, ('Expected HTTP 101 Switching Protocols, got %d'):format(resp.status_code)
  end
  if not ws_hashing.has_header_token(resp.headers['upgrade'], 'websocket') then
    return false, 'Missing or invalid Upgrade header'
  end
  if not ws_hashing.has_header_token(resp.headers['connection'], 'upgrade') then
    return false, 'Missing or invalid Connection header'
  end
  if resp.headers['sec-websocket-accept'] ~= expected_accept_key then
    return false, 'Invalid Sec-WebSocket-Accept header'
  end
  if resp.headers['sec-websocket-extensions'] ~= nil then
    return false, 'Unsolicited Sec-WebSocket-Extensions header'
  end
  if resp.headers['sec-websocket-protocol'] ~= nil then
    return false, 'Unsolicited Sec-WebSocket-Protocol header'
  end
  return true, nil
end

---@param timer uv.uv_timer_t?
local function stop_and_close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function clear_handshake_timer()
  local timer = handshake_timer
  handshake_timer = nil
  stop_and_close_timer(timer)
end

local function clear_close_timer()
  local timer = close_timer
  close_timer = nil
  stop_and_close_timer(timer)
end

local function free_rx_buf()
  local buf = rx_buf
  rx_buf = nil
  local asm = assembler
  assembler = nil
  if asm then
    asm.reset()
  end
  if buf then
    buf:free()
  end
end

local function close_tcp()
  local handle = tcp
  tcp = nil
  if handle and not handle:is_closing() then
    handle:read_stop()
    handle:close()
  end
end

local function clear_transient_state()
  pending_close_code = nil
  pending_close_reason = nil
  expected_accept = nil
  hs_chunks = {}
  hs_total_bytes = 0
  hs_prev_tail = ''
end

---@param my_session integer
---@return boolean
local function should_drop_data(my_session)
  return session_id ~= my_session or aborted or suppress_data_callbacks
end

---@param my_session integer
---@return boolean
local function is_aborted(my_session)
  return session_id ~= my_session or aborted
end

---@param my_session integer
---@return boolean
local function is_close_blocked(my_session)
  return session_id ~= my_session or aborted or close_delivered
end

---@param my_session integer
local function schedule_open(my_session)
  local cb = active_opts and active_opts.on_open
  if not cb or should_drop_data(my_session) then
    return
  end
  vim.schedule(function()
    if should_drop_data(my_session) then
      return
    end
    cb()
  end)
end

---@param my_session integer
---@param payload string
local function schedule_message(my_session, payload)
  local cb = active_opts and active_opts.on_message
  if not cb or should_drop_data(my_session) then
    return
  end
  vim.schedule(function()
    if should_drop_data(my_session) then
      return
    end
    cb(payload)
  end)
end

---@param my_session integer
---@param err_msg string
local function schedule_error(my_session, err_msg)
  local cb = active_opts and active_opts.on_error
  if not cb or is_aborted(my_session) then
    return
  end
  vim.schedule(function()
    if is_aborted(my_session) then
      return
    end
    cb(err_msg)
  end)
end

---@param my_session integer
---@param code? integer
---@param reason? string
local function schedule_close(my_session, code, reason)
  local cb = active_opts and active_opts.on_close
  if not cb or is_close_blocked(my_session) or close_scheduled then
    return
  end
  close_scheduled = true
  vim.schedule(function()
    if is_close_blocked(my_session) then
      return
    end
    close_delivered = true
    cb(code, reason)
  end)
end

---@param my_session integer
---@param code? integer
---@param reason? string
local function finalize_closed(my_session, code, reason)
  if session_id ~= my_session or state == 'closed' then
    return
  end
  state = 'closed'
  waiting_for_close_echo = false
  clear_handshake_timer()
  clear_close_timer()
  close_tcp()
  free_rx_buf()
  clear_transient_state()
  schedule_close(my_session, code, reason)
  active_opts = nil
end

---@param my_session integer
---@param err_msg string
local function fail_before_open(my_session, err_msg)
  if session_id ~= my_session or state == 'closed' then
    return
  end
  schedule_error(my_session, err_msg)
  finalize_closed(my_session, nil, err_msg)
end

---@param opcode integer
---@param payload string|string[]
---@return boolean ok
---@return string? err
local function write_masked_frame(opcode, payload)
  local handle = tcp
  if not handle or handle:is_closing() then
    return false, 'socket is closing'
  end
  if handle:get_write_queue_size() > M.MAX_WRITE_QUEUE_BYTES then
    return false, 'write queue limit exceeded'
  end
  local frame, enc_err = ws_frame.encode_masked_frame(opcode, payload)
  if not frame then
    return false, enc_err or 'failed to encode frame'
  end
  local write_req, write_err = handle:write(frame)
  if not write_req then
    return false, write_err and tostring(write_err) or 'write failed'
  end
  return true, nil
end

---@param code integer
---@param reason? string
---@param on_done? fun()
---@return boolean ok
---@return string? err
local function write_masked_close_frame(code, reason, on_done)
  local handle = tcp
  if not handle or handle:is_closing() then
    return false, 'socket is closing'
  end
  if handle:get_write_queue_size() > M.MAX_WRITE_QUEUE_BYTES then
    return false, 'write queue limit exceeded'
  end
  local frame, enc_err = ws_frame.encode_masked_close_frame(code, reason)
  if not frame then
    return false, enc_err or 'failed to encode close frame'
  end
  local write_req, write_err = handle:write(frame, on_done)
  if not write_req then
    return false, write_err and tostring(write_err) or 'write failed'
  end
  return true, nil
end

---@param my_session integer
---@param code integer
---@param reason? string
local function send_close_and_finalize(my_session, code, reason)
  if session_id ~= my_session or state == 'closed' then
    return
  end
  if state == 'closing' and not waiting_for_close_echo then
    return
  end
  waiting_for_close_echo = false
  pending_close_code = code
  pending_close_reason = reason
  state = 'closing'
  clear_close_timer()

  local handle = tcp
  if handle and not handle:is_closing() then
    handle:read_stop()
  end

  local timer = vim.uv.new_timer()
  if timer then
    close_timer = timer
    timer:start(active_close_timeout_ms, 0, function()
      if session_id ~= my_session then
        return
      end
      finalize_closed(my_session, pending_close_code, pending_close_reason)
    end)
  end

  local wrote = write_masked_close_frame(code, reason, function()
    if session_id ~= my_session then
      return
    end
    finalize_closed(my_session, pending_close_code, pending_close_reason)
  end)
  if not wrote then
    finalize_closed(my_session, code, reason)
  end
end

---@param my_session integer
---@param code integer
---@param err_msg string
local function fail_protocol(my_session, code, err_msg)
  if session_id ~= my_session or state == 'closed' then
    return
  end
  schedule_error(my_session, err_msg)
  send_close_and_finalize(my_session, code, err_msg)
end

---@param my_session integer
local function drain_frames(my_session)
  local buf = rx_buf
  local asm = assembler
  if not buf or not asm then
    return
  end

  while session_id == my_session and state ~= 'closed' and rx_buf == buf do
    local frame, dec_err = ws_frame.decode_frame_buffer(buf, false, true)
    if dec_err then
      fail_protocol(my_session, dec_err, ('WebSocket protocol error: %d'):format(dec_err))
      return
    end
    if not frame then
      break
    end

    if frame.opcode == OPCODE.TEXT and not asm.in_progress() then
      fail_protocol(my_session, 1003, 'Binary WebSocket interface only')
      return
    end

    local msg, msg_err = asm.push(frame)
    if msg_err then
      fail_protocol(my_session, msg_err, ('WebSocket message error: %d'):format(msg_err))
      return
    end

    if msg then
      if msg.opcode == OPCODE.PING then
        local pong_ok, pong_err = write_masked_frame(OPCODE.PONG, msg.payload)
        if not pong_ok then
          schedule_error(my_session, pong_err or 'failed to write PONG')
          finalize_closed(my_session, 1006, pong_err or 'failed to write PONG')
          return
        end
      elseif msg.opcode == OPCODE.PONG then
        -- No-op on unsolicited pong.
      elseif msg.opcode == OPCODE.BINARY then
        schedule_message(my_session, msg.payload)
      elseif msg.opcode == OPCODE.CLOSE then
        local parsed_code, close_parse_err = ws_frame.parse_close_payload(msg.payload)
        local close_code = close_parse_err or parsed_code or 1000
        if state == 'open' then
          send_close_and_finalize(my_session, close_code)
        else
          finalize_closed(my_session, close_code)
        end
        return
      else
        fail_protocol(my_session, 1002, ('Unsupported WebSocket opcode: %d'):format(msg.opcode))
        return
      end
    end
  end

  if session_id == my_session and state ~= 'closed' and rx_buf == buf and #buf == 0 then
    buf:reset()
  end
end

---@param my_session integer
---@param read_err? string
---@param chunk? string
local function on_read(my_session, read_err, chunk)
  if session_id ~= my_session or state == 'closed' then
    return
  end

  if read_err or not chunk then
    if state == 'handshaking' then
      fail_before_open(my_session, read_err and tostring(read_err) or 'Connection closed during handshake')
    elseif state == 'closing' then
      finalize_closed(my_session, pending_close_code, pending_close_reason)
    else
      finalize_closed(my_session, 1006, read_err and tostring(read_err) or 'Connection closed abnormally')
    end
    return
  end

  if state == 'handshaking' then
    local search_str = hs_prev_tail .. chunk
    local found = search_str:find('\r\n\r\n', 1, true)
    local new_total = hs_total_bytes + #chunk

    if not found then
      if new_total > M.MAX_HTTP_HEADER_BYTES then
        fail_before_open(my_session, 'Handshake response headers exceed MAX_HTTP_HEADER_BYTES')
        return
      end
      hs_chunks[#hs_chunks + 1] = chunk
      hs_total_bytes = new_total
      hs_prev_tail = search_str:sub(-3)
      return
    end

    local head_end = (hs_total_bytes - #hs_prev_tail) + found
    if head_end - 1 > M.MAX_HTTP_HEADER_BYTES then
      fail_before_open(my_session, 'Handshake response headers exceed MAX_HTTP_HEADER_BYTES')
      return
    end

    hs_chunks[#hs_chunks + 1] = chunk
    local raw = table.concat(hs_chunks)
    hs_chunks = {}
    hs_total_bytes = 0
    hs_prev_tail = ''

    local head_raw = raw:sub(1, head_end + 3)
    local leftover = raw:sub(head_end + 4)

    local resp = M.parse_handshake_response(head_raw)
    if not resp then
      fail_before_open(my_session, 'Malformed HTTP handshake response')
      return
    end

    local valid, val_err = M.validate_handshake_response(resp, expected_accept or '')
    if not valid then
      fail_before_open(my_session, val_err or 'Invalid WebSocket handshake response')
      return
    end

    clear_handshake_timer()
    state = 'open'
    schedule_open(my_session)

    if #leftover > 0 then
      local buf = rx_buf
      local asm = assembler
      if buf and asm then
        buf:put(leftover)
        drain_frames(my_session)
      end
    end
    return
  end

  if state == 'closing' and not waiting_for_close_echo then
    return
  end

  local buf = rx_buf
  local asm = assembler
  if not buf or not asm then
    return
  end
  buf:put(chunk)
  drain_frames(my_session)
end

---@param my_session integer
local function on_handshake_timeout(my_session)
  if session_id ~= my_session then
    return
  end
  if state == 'connecting' or state == 'handshaking' then
    fail_before_open(my_session, 'WebSocket handshake timed out')
  end
end

---Immediate idempotent local abort in any state (including cancelling `close_timer` during `'closing'`).
---Increments `session_id` so stale callbacks from the aborted session are permanently ignored.
M.close = function()
  session_id = session_id + 1
  aborted = true
  suppress_data_callbacks = true
  state = 'closed'
  waiting_for_close_echo = false
  active_opts = nil
  clear_transient_state()
  clear_handshake_timer()
  clear_close_timer()
  close_tcp()
  free_rx_buf()
end

---Send a masked binary WebSocket frame over the active open connection.
---@param payload WsSendPayload
---@return boolean ok
---@return string? err
M.send_binary = function(payload)
  if state ~= 'open' then
    return false, 'WebSocket is not open'
  end
  return write_masked_frame(OPCODE.BINARY, payload)
end

---Gracefully send a Close frame when open and suppress queued data callbacks.
---@param code? integer
---@param reason? string
M.disconnect = function(code, reason)
  suppress_data_callbacks = true
  if state == 'closed' or state == 'closing' then
    return
  end
  local my_session = session_id
  local close_code = code or 1000
  if state ~= 'open' then
    finalize_closed(my_session, close_code, reason)
    return
  end
  waiting_for_close_echo = true
  pending_close_code = close_code
  pending_close_reason = reason
  state = 'closing'
  clear_close_timer()

  local timer = vim.uv.new_timer()
  if timer then
    close_timer = timer
    timer:start(active_close_timeout_ms, 0, function()
      if session_id ~= my_session then
        return
      end
      finalize_closed(my_session, pending_close_code, pending_close_reason)
    end)
  end

  local wrote = write_masked_close_frame(close_code, reason)
  if not wrote then
    finalize_closed(my_session, close_code, reason)
  end
end

---@return boolean
M.is_open = function()
  return state == 'open'
end

---@return WtrWsClientState
M.get_state = function()
  return state
end

---Start an asynchronous main-thread RFC 6455 WebSocket client connection.
---Calls `M.close()` first to abort any superseded session and bump `session_id`.
---Wraps `tcp:connect` in `pcall`; on immediate connect error, cleans up `handshake_timer`,
---`tcp`, and `rx_buf`, sets `state = 'closed'`, and schedules `on_error` then `on_close`.
---@param opts WtrWsClientOpts
M.connect = function(opts)
  M.close()

  local my_session = session_id
  local connect_host = M.normalize_connect_host(opts.host)
  local handshake_timeout_ms = opts.handshake_timeout_ms or DEFAULT_HANDSHAKE_TIMEOUT_MS

  state = 'connecting'
  suppress_data_callbacks = false
  aborted = false
  close_delivered = false
  close_scheduled = false
  waiting_for_close_echo = false
  active_opts = opts
  active_close_timeout_ms = opts.close_timeout_ms or DEFAULT_CLOSE_TIMEOUT_MS
  clear_transient_state()

  rx_buf = buffer.new(INITIAL_RX_BUF_BYTES)
  assembler = ws_frame.new_message_assembler(ws_frame.MAX_FRAME_BYTES)

  local handle, tcp_err = vim.uv.new_tcp()
  if not handle then
    fail_before_open(my_session, tostring(tcp_err or 'failed to create tcp handle'))
    return
  end
  tcp = handle

  local hs_timer = vim.uv.new_timer()
  if hs_timer then
    handshake_timer = hs_timer
    hs_timer:start(handshake_timeout_ms, 0, function()
      on_handshake_timeout(my_session)
    end)
  end

  local pcall_ok, conn_req, conn_req_err = pcall(function()
    return handle:connect(connect_host, opts.port, function(conn_err)
      if session_id ~= my_session or state ~= 'connecting' then
        return
      end
      if conn_err then
        fail_before_open(my_session, tostring(conn_err))
        return
      end

      state = 'handshaking'

      local key, key_err = ws_hashing.generate_websocket_key()
      if not key then
        fail_before_open(my_session, 'Failed to generate WebSocket key: ' .. tostring(key_err))
        return
      end
      expected_accept = ws_hashing.compute_accept_key(key)

      local read_ok, read_start_err = handle:read_start(function(read_err, chunk)
        on_read(my_session, read_err, chunk)
      end)
      if not read_ok then
        fail_before_open(my_session, 'Failed to start socket read: ' .. tostring(read_start_err))
        return
      end

      local upgrade_req = table.concat({
        'GET / HTTP/1.1',
        'Host: ' .. M.format_host_header(connect_host, opts.port),
        'Upgrade: websocket',
        'Connection: Upgrade',
        'Sec-WebSocket-Version: 13',
        'Sec-WebSocket-Key: ' .. key,
        '',
        '',
      }, '\r\n')

      local write_req, write_err = handle:write(upgrade_req, function(cb_write_err)
        if session_id ~= my_session then
          return
        end
        if cb_write_err and state == 'handshaking' then
          fail_before_open(my_session, tostring(cb_write_err))
        end
      end)
      if not write_req then
        fail_before_open(my_session, 'Failed to send handshake request: ' .. tostring(write_err))
      end
    end)
  end)

  if not pcall_ok or not conn_req then
    local err_msg = tostring(not pcall_ok and conn_req or conn_req_err or 'connect failed')
    fail_before_open(my_session, err_msg)
  end
end

return M
