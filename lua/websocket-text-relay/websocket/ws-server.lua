local buffer = require('string.buffer')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_api = require('websocket-text-relay.websocket.api.ws-api')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')

local INITIAL_RX_BUF_BYTES = 65536
local MAX_WRITE_QUEUE_BYTES = 8 * 1024 * 1024
local OPCODE = ws_frame.OPCODE

local M = {}

---@type table<uv.uv_tcp_t, fun()>
local active_sessions = {}

M.encode_frame_header = ws_frame.encode_frame_header
M.encode_frame = ws_frame.encode_frame
M.build_frame_chunks = ws_frame.build_frame_chunks
M.encode_close_frame = ws_frame.encode_close_frame
M.parse_close_payload = ws_frame.parse_close_payload
M.decode_frame_buffer = ws_frame.decode_frame_buffer
M.new_message_assembler = ws_frame.new_message_assembler

---@param client uv.uv_tcp_t
---@param code integer
---@param reason? string
local function send_close_and_disconnect(client, code, reason)
  if client:is_closing() then
    http_server.close_client(client)
    return
  end
  local clamped_reason = reason and reason:sub(1, 123) or nil
  http_server.write_and_close(client, M.encode_close_frame(code, clamped_reason))
end

---@param client uv.uv_tcp_t
---@param opcode integer
---@param payload string|string[]
---@return boolean ok
local function write_frame(client, opcode, payload)
  if client:is_closing() or client:get_write_queue_size() > MAX_WRITE_QUEUE_BYTES then
    return false
  end
  local req = client:write(M.build_frame_chunks(opcode, payload))
  return req ~= nil
end

---@param client uv.uv_tcp_t
---@param _req WtrHttpRequest
---@param leftover string
local function handle_upgrade(client, _req, leftover)
  local rx_buf = buffer.new(INITIAL_RX_BUF_BYTES)
  local assembler = M.new_message_assembler(ws_frame.MAX_FRAME_BYTES)
  local closing = false

  local function cleanup_session()
    active_sessions[client] = nil
    if closing then
      return
    end
    closing = true
    assembler.reset()
    rx_buf:free()
  end

  ---@param code? integer
  ---@param reason? string
  local function fail(code, reason)
    if closing then
      return
    end
    cleanup_session()
    if code then
      send_close_and_disconnect(client, code, reason)
    else
      http_server.close_client(client)
    end
    ws_api.on_disconnect(client)
  end

  local function drain_frames()
    while not closing do
      local frame, err_code = M.decode_frame_buffer(rx_buf, true)
      if err_code then
        fail(err_code)
        return
      end
      if not frame then
        break
      end

      if frame.opcode == OPCODE.TEXT and not assembler.in_progress() then
        fail(1003, 'Binary WebSocket interface only')
        return
      end

      local msg, msg_err = assembler.push(frame)
      if msg_err then
        fail(msg_err)
        return
      end

      if msg then
        if msg.opcode == OPCODE.PING then
          if not write_frame(client, OPCODE.PONG, msg.payload) then
            fail()
            return
          end
        elseif msg.opcode == OPCODE.PONG then
          -- No-op on unsolicited pong.
        elseif msg.opcode == OPCODE.BINARY then
          ws_api.on_message(client, msg.payload)
        elseif msg.opcode == OPCODE.CLOSE then
          local close_code, close_err = M.parse_close_payload(msg.payload)
          fail(close_err or close_code or 1000)
          return
        else
          fail(1002)
          return
        end
      end
    end

    if not closing and #rx_buf == 0 then
      rx_buf:reset()
    end
  end

  local read_ok = client:read_start(function(read_err, chunk)
    if closing then
      return
    end
    if read_err or not chunk then
      fail()
      return
    end
    rx_buf:put(chunk)
    drain_frames()
  end)
  if not read_ok then
    fail()
    return
  end

  active_sessions[client] = cleanup_session
  ws_api.on_connect(client, function(payload)
    if not write_frame(client, OPCODE.BINARY, payload) then
      fail()
    end
  end)

  if #leftover > 0 then
    rx_buf:put(leftover)
    drain_frames()
  end
end

---@return integer?
M.get_port = function()
  return http_server.get_port()
end

---@return boolean
M.is_running = function()
  return http_server.is_running()
end

---@param opts WtrOptions
---@return integer? port
---@return string? err
---@return string? err_code
M.start = function(opts)
  if http_server.is_running() then
    return http_server.get_port(), nil, nil
  end

  local port, err, err_code = http_server.start({
    host = opts.host,
    port = opts.port,
    allow_network_access = opts.allow_network_access,
    allowed_hosts = opts.allowed_hosts,
    on_upgrade = handle_upgrade,
  })
  if not port then
    return nil, err, err_code
  end

  return port, nil, nil
end

M.stop = function()
  for _, cleanup in pairs(active_sessions) do
    cleanup()
  end
  http_server.stop()
  ws_api.on_server_stop()
end

return M
