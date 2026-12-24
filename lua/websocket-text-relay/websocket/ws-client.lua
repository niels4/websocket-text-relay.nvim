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

---@class WtrWsClient
---@field send_binary fun(payload: WsSendPayload): boolean, string?
---@field disconnect fun(code?: integer, reason?: string) Graceful Close frame (when open) + close; sets `suppress_data_callbacks = true`.
---@field close fun() Immediate local close in any state (including cancelling `close_timer` during `'closing'`); sets `aborted = true` and `suppress_data_callbacks = true`.
---@field is_open fun(): boolean
---@field get_state fun(): WtrWsClientState

local M = {}

M.MAX_HTTP_HEADER_BYTES = 8192
M.MAX_WRITE_QUEUE_BYTES = 8 * 1024 * 1024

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
---@param expected_accept string
---@return boolean ok
---@return string? err
M.validate_handshake_response = function(resp, expected_accept)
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
  if resp.headers['sec-websocket-accept'] ~= expected_accept then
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

---Start an asynchronous main-thread RFC 6455 WebSocket client connection.
---Wraps `tcp:connect` in `pcall`; on immediate connect error, cleans up `handshake_timer`,
---`tcp`, and `rx_buf`, sets `state = 'closed'`, schedules `on_error` and `on_close`, and
---returns the closed `WtrWsClient`.
---@param opts WtrWsClientOpts
---@return WtrWsClient
M.connect = function(opts)
  local connect_host = M.normalize_connect_host(opts.host)
  local handshake_timeout_ms = opts.handshake_timeout_ms or DEFAULT_HANDSHAKE_TIMEOUT_MS
  local close_timeout_ms = opts.close_timeout_ms or DEFAULT_CLOSE_TIMEOUT_MS

  ---@type WtrWsClientState
  local state = 'connecting'
  local suppress_data_callbacks = false
  local aborted = false
  local close_delivered = false
  local close_scheduled = false
  local rx_freed = false
  local waiting_for_close_echo = false
  ---@type integer?
  local pending_close_code = nil
  ---@type string?
  local pending_close_reason = nil
  ---@type string?
  local expected_accept = nil

  ---@type string[]
  local hs_chunks = {}
  local hs_total_bytes = 0
  local hs_prev_tail = ''

  local rx_buf = buffer.new(INITIAL_RX_BUF_BYTES)
  local assembler = ws_frame.new_message_assembler(ws_frame.MAX_FRAME_BYTES)

  ---@type uv.uv_tcp_t?
  local tcp = nil
  ---@type uv.uv_timer_t?
  local handshake_timer = nil
  ---@type uv.uv_timer_t?
  local close_timer = nil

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
    if rx_freed then
      return
    end
    rx_freed = true
    assembler.reset()
    rx_buf:free()
  end

  local function close_tcp()
    local handle = tcp
    if handle and not handle:is_closing() then
      handle:read_stop()
      handle:close()
    end
  end

  local function should_drop_data()
    return aborted or suppress_data_callbacks
  end

  local function is_aborted()
    return aborted
  end

  local function is_close_blocked()
    return aborted or close_delivered
  end

  local function schedule_open()
    local cb = opts.on_open
    if not cb or should_drop_data() then
      return
    end
    vim.schedule(function()
      if should_drop_data() then
        return
      end
      cb()
    end)
  end

  ---@param payload string
  local function schedule_message(payload)
    local cb = opts.on_message
    if not cb or should_drop_data() then
      return
    end
    vim.schedule(function()
      if should_drop_data() then
        return
      end
      cb(payload)
    end)
  end

  ---@param err_msg string
  local function schedule_error(err_msg)
    local cb = opts.on_error
    if not cb or is_aborted() then
      return
    end
    vim.schedule(function()
      if is_aborted() then
        return
      end
      cb(err_msg)
    end)
  end

  ---@param code? integer
  ---@param reason? string
  local function schedule_close(code, reason)
    local cb = opts.on_close
    if not cb or is_close_blocked() or close_scheduled then
      return
    end
    close_scheduled = true
    vim.schedule(function()
      if is_close_blocked() then
        return
      end
      close_delivered = true
      cb(code, reason)
    end)
  end

  ---@param code? integer
  ---@param reason? string
  local function finalize_closed(code, reason)
    if state == 'closed' then
      return
    end
    state = 'closed'
    waiting_for_close_echo = false
    clear_handshake_timer()
    clear_close_timer()
    close_tcp()
    free_rx_buf()
    schedule_close(code, reason)
  end

  ---@param err_msg string
  local function fail_before_open(err_msg)
    if state == 'closed' then
      return
    end
    schedule_error(err_msg)
    finalize_closed(nil, err_msg)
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

  ---@param code integer
  ---@param reason? string
  local function send_close_and_finalize(code, reason)
    if state == 'closed' then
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
      timer:start(close_timeout_ms, 0, function()
        finalize_closed(pending_close_code, pending_close_reason)
      end)
    end

    local wrote = write_masked_close_frame(code, reason, function()
      finalize_closed(pending_close_code, pending_close_reason)
    end)
    if not wrote then
      finalize_closed(code, reason)
    end
  end

  ---@param code integer
  ---@param err_msg string
  local function fail_protocol(code, err_msg)
    if state == 'closed' then
      return
    end
    schedule_error(err_msg)
    send_close_and_finalize(code, err_msg)
  end

  local function drain_frames()
    while state ~= 'closed' and not rx_freed do
      local frame, dec_err = ws_frame.decode_frame_buffer(rx_buf, false, true)
      if dec_err then
        fail_protocol(dec_err, ('WebSocket protocol error: %d'):format(dec_err))
        return
      end
      if not frame then
        break
      end

      if frame.opcode == OPCODE.TEXT and not assembler.in_progress() then
        fail_protocol(1003, 'Binary WebSocket interface only')
        return
      end

      local msg, msg_err = assembler.push(frame)
      if msg_err then
        fail_protocol(msg_err, ('WebSocket message error: %d'):format(msg_err))
        return
      end

      if msg then
        if msg.opcode == OPCODE.PING then
          local pong_ok, pong_err = write_masked_frame(OPCODE.PONG, msg.payload)
          if not pong_ok then
            schedule_error(pong_err or 'failed to write PONG')
            finalize_closed(1006, pong_err or 'failed to write PONG')
            return
          end
        elseif msg.opcode == OPCODE.PONG then
          -- No-op on unsolicited pong.
        elseif msg.opcode == OPCODE.BINARY then
          schedule_message(msg.payload)
        elseif msg.opcode == OPCODE.CLOSE then
          local parsed_code, close_parse_err = ws_frame.parse_close_payload(msg.payload)
          local close_code = close_parse_err or parsed_code or 1000
          if state == 'open' then
            send_close_and_finalize(close_code)
          else
            finalize_closed(close_code)
          end
          return
        else
          fail_protocol(1002, ('Unsupported WebSocket opcode: %d'):format(msg.opcode))
          return
        end
      end
    end

    if state ~= 'closed' and not rx_freed and #rx_buf == 0 then
      rx_buf:reset()
    end
  end

  ---@param read_err? string
  ---@param chunk? string
  local function on_read(read_err, chunk)
    if state == 'closed' then
      return
    end

    if read_err or not chunk then
      if state == 'handshaking' then
        fail_before_open(read_err and tostring(read_err) or 'Connection closed during handshake')
      elseif state == 'closing' then
        finalize_closed(pending_close_code, pending_close_reason)
      else
        finalize_closed(1006, read_err and tostring(read_err) or 'Connection closed abnormally')
      end
      return
    end

    if state == 'handshaking' then
      local search_str = hs_prev_tail .. chunk
      local found = search_str:find('\r\n\r\n', 1, true)
      local new_total = hs_total_bytes + #chunk

      if not found then
        if new_total > M.MAX_HTTP_HEADER_BYTES then
          fail_before_open('Handshake response headers exceed MAX_HTTP_HEADER_BYTES')
          return
        end
        hs_chunks[#hs_chunks + 1] = chunk
        hs_total_bytes = new_total
        hs_prev_tail = search_str:sub(-3)
        return
      end

      local head_end = (hs_total_bytes - #hs_prev_tail) + found
      if head_end - 1 > M.MAX_HTTP_HEADER_BYTES then
        fail_before_open('Handshake response headers exceed MAX_HTTP_HEADER_BYTES')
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
        fail_before_open('Malformed HTTP handshake response')
        return
      end

      local valid, val_err = M.validate_handshake_response(resp, expected_accept or '')
      if not valid then
        fail_before_open(val_err or 'Invalid WebSocket handshake response')
        return
      end

      clear_handshake_timer()
      state = 'open'
      schedule_open()

      if #leftover > 0 then
        rx_buf:put(leftover)
        drain_frames()
      end
      return
    end

    if state == 'closing' and not waiting_for_close_echo then
      return
    end

    rx_buf:put(chunk)
    drain_frames()
  end

  ---@type WtrWsClient
  local client = {
    send_binary = function(payload)
      if state ~= 'open' then
        return false, 'WebSocket is not open'
      end
      return write_masked_frame(OPCODE.BINARY, payload)
    end,
    disconnect = function(code, reason)
      suppress_data_callbacks = true
      if state == 'closed' or state == 'closing' then
        return
      end
      local close_code = code or 1000
      if state ~= 'open' then
        finalize_closed(close_code, reason)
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
        timer:start(close_timeout_ms, 0, function()
          finalize_closed(pending_close_code, pending_close_reason)
        end)
      end

      local wrote = write_masked_close_frame(close_code, reason)
      if not wrote then
        finalize_closed(close_code, reason)
      end
    end,
    close = function()
      aborted = true
      suppress_data_callbacks = true
      state = 'closed'
      waiting_for_close_echo = false
      clear_handshake_timer()
      clear_close_timer()
      close_tcp()
      free_rx_buf()
    end,
    is_open = function()
      return state == 'open'
    end,
    get_state = function()
      return state
    end,
  }

  local handle, tcp_err = vim.uv.new_tcp()
  if not handle then
    fail_before_open(tostring(tcp_err or 'failed to create tcp handle'))
    return client
  end
  tcp = handle

  local hs_timer = vim.uv.new_timer()
  if hs_timer then
    handshake_timer = hs_timer
    hs_timer:start(handshake_timeout_ms, 0, function()
      if state == 'connecting' or state == 'handshaking' then
        fail_before_open('WebSocket handshake timed out')
      end
    end)
  end

  local pcall_ok, conn_req, conn_req_err = pcall(function()
    return handle:connect(connect_host, opts.port, function(conn_err)
      if state ~= 'connecting' then
        return
      end
      if conn_err then
        fail_before_open(tostring(conn_err))
        return
      end

      state = 'handshaking'

      local key, key_err = ws_hashing.generate_websocket_key()
      if not key then
        fail_before_open('Failed to generate WebSocket key: ' .. tostring(key_err))
        return
      end
      expected_accept = ws_hashing.compute_accept_key(key)

      local read_ok, read_start_err = handle:read_start(on_read)
      if not read_ok then
        fail_before_open('Failed to start socket read: ' .. tostring(read_start_err))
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
        if cb_write_err and state == 'handshaking' then
          fail_before_open(tostring(cb_write_err))
        end
      end)
      if not write_req then
        fail_before_open('Failed to send handshake request: ' .. tostring(write_err))
      end
    end)
  end)

  if not pcall_ok or not conn_req then
    local err_msg = tostring(not pcall_ok and conn_req or conn_req_err or 'connect failed')
    fail_before_open(err_msg)
  end

  return client
end

return M
