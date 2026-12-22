local bit = require('bit')
local buffer = require('string.buffer')
local ffi = require('ffi')
local http_server = require('websocket-text-relay.websocket.http-server')

local INITIAL_RX_BUF_BYTES = 65536
local MAX_FRAME_BYTES = 16 * 1024 * 1024

local OPCODE_TEXT = 0x1
local OPCODE_BINARY = 0x2
local OPCODE_CLOSE = 0x8
local OPCODE_PING = 0x9
local OPCODE_PONG = 0xA

---@class WtrBytePtr: ffi.cdata*
---@field [integer] integer
---@operator add(integer): WtrBytePtr

---@class WtrWsFrame
---@field fin boolean
---@field opcode integer
---@field masked boolean
---@field payload string

local M = {}

---@type boolean
local running = false

---@param ptr WtrBytePtr
---@param len integer
---@param m1 integer
---@param m2 integer
---@param m3 integer
---@param m4 integer
local function unmask_inplace(ptr, len, m1, m2, m3, m4)
  local i = 0
  local n4 = len - 3
  while i < n4 do
    ptr[i] = bit.bxor(ptr[i], m1)
    ptr[i + 1] = bit.bxor(ptr[i + 1], m2)
    ptr[i + 2] = bit.bxor(ptr[i + 2], m3)
    ptr[i + 3] = bit.bxor(ptr[i + 3], m4)
    i = i + 4
  end
  if i < len then
    ptr[i] = bit.bxor(ptr[i], m1)
    if i + 1 < len then
      ptr[i + 1] = bit.bxor(ptr[i + 1], m2)
      if i + 2 < len then
        ptr[i + 2] = bit.bxor(ptr[i + 2], m3)
      end
    end
  end
end

---Encode an unmasked server-to-client WebSocket frame (FIN=1).
---@param opcode integer
---@param payload string
---@return string
M.encode_frame = function(opcode, payload)
  local len = #payload
  local b1 = bit.bor(0x80, bit.band(opcode, 0x0f))

  if len < 126 then
    return string.char(b1, len) .. payload
  elseif len < 65536 then
    return string.char(b1, 126, bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff)) .. payload
  end

  return string.char(
    b1,
    127,
    0,
    0,
    0,
    0,
    bit.band(bit.rshift(len, 24), 0xff),
    bit.band(bit.rshift(len, 16), 0xff),
    bit.band(bit.rshift(len, 8), 0xff),
    bit.band(len, 0xff)
  ) .. payload
end

---Encode a WebSocket Close frame with a 2-byte big-endian status code and optional reason.
---@param code integer
---@param reason? string
---@return string
M.encode_close_frame = function(code, reason)
  local payload = string.char(bit.band(bit.rshift(code, 8), 0xff), bit.band(code, 0xff)) .. (reason or '')
  return M.encode_frame(OPCODE_CLOSE, payload)
end

---Decode and consume a single WebSocket frame from a LuaJIT `string.buffer`.
---Unmasks payload bytes in-place inside the buffer and advances the read cursor with `rx_buf:skip()`.
---Returns `(frame, nil)` on success, `(nil, nil)` when more bytes are needed,
---or `(nil, close_code)` on protocol error.
---@param rx_buf string.buffer
---@return WtrWsFrame? frame
---@return integer? err_code
M.decode_frame_buffer = function(rx_buf)
  local ptr, buf_len = rx_buf:ref()
  if buf_len < 2 then
    return nil, nil
  end
  ---@cast ptr WtrBytePtr

  local b1 = ptr[0]
  local b2 = ptr[1]

  if bit.band(b1, 0x70) ~= 0 then
    return nil, 1002
  end

  local fin = bit.band(b1, 0x80) ~= 0
  local opcode = bit.band(b1, 0x0f)
  local masked = bit.band(b2, 0x80) ~= 0
  local payload_len = bit.band(b2, 0x7f)
  local pos = 2

  if payload_len == 126 then
    if buf_len < pos + 2 then
      return nil, nil
    end
    payload_len = bit.bor(bit.lshift(ptr[pos], 8), ptr[pos + 1])
    pos = pos + 2
  elseif payload_len == 127 then
    if buf_len < pos + 8 then
      return nil, nil
    end
    if ptr[pos] ~= 0 or ptr[pos + 1] ~= 0 or ptr[pos + 2] ~= 0 or ptr[pos + 3] ~= 0 then
      return nil, 1009
    end
    payload_len = ptr[pos + 4] * 0x1000000 + ptr[pos + 5] * 0x10000 + ptr[pos + 6] * 0x100 + ptr[pos + 7]
    pos = pos + 8
  end

  if payload_len > MAX_FRAME_BYTES then
    return nil, 1009
  end

  -- Control frames (opcode >= 0x8) must not be fragmented and must have payload <= 125 bytes.
  if opcode >= 0x8 and (not fin or payload_len > 125) then
    return nil, 1002
  end

  local m1, m2, m3, m4 = 0, 0, 0, 0
  if masked then
    if buf_len < pos + 4 then
      return nil, nil
    end
    m1 = ptr[pos]
    m2 = ptr[pos + 1]
    m3 = ptr[pos + 2]
    m4 = ptr[pos + 3]
    pos = pos + 4
  end

  local total_len = pos + payload_len
  if buf_len < total_len then
    return nil, nil
  end

  local payload = ''
  if payload_len > 0 then
    if masked then
      unmask_inplace(ptr + pos, payload_len, m1, m2, m3, m4)
    end
    payload = ffi.string(ptr + pos, payload_len)
  end

  rx_buf:skip(total_len)

  return {
    fin = fin,
    opcode = opcode,
    masked = masked,
    payload = payload,
  }, nil
end

---Decode a single WebSocket frame from the start of a Lua string.
---Returns `(frame, next_index, nil)` on success, `(nil, nil, nil)` when more bytes are needed,
---or `(nil, nil, close_code)` on protocol error.
---@param buf string
---@return WtrWsFrame? frame
---@return integer? next_index
---@return integer? err_code
M.decode_frame = function(buf)
  local tmp = buffer.new(#buf)
  tmp:put(buf)
  local start_len = #tmp
  local frame, err_code = M.decode_frame_buffer(tmp)
  if not frame then
    return nil, nil, err_code
  end
  local consumed = start_len - #tmp
  return frame, consumed + 1, nil
end

---@param client uv.uv_tcp_t
---@param code integer
---@param reason? string
local function send_close_and_disconnect(client, code, reason)
  if client:is_closing() then
    http_server.close_client(client)
    return
  end
  client:read_stop()
  client:write(M.encode_close_frame(code, reason), function()
    http_server.close_client(client)
  end)
end

---@param client uv.uv_tcp_t
---@param _req WtrHttpRequest
---@param leftover string
local function handle_upgrade(client, _req, leftover)
  local rx_buf = buffer.new(INITIAL_RX_BUF_BYTES)
  local closing = false

  local function drain_frames()
    while not closing do
      local frame, err_code = M.decode_frame_buffer(rx_buf)
      if err_code then
        closing = true
        rx_buf:free()
        send_close_and_disconnect(client, err_code)
        return
      end
      if not frame then
        break
      end

      if frame.opcode == OPCODE_PING then
        client:write(M.encode_frame(OPCODE_PONG, frame.payload))
      elseif frame.opcode == OPCODE_PONG then
        -- No-op on unsolicited pong.
      elseif frame.opcode == OPCODE_BINARY then
        client:write(M.encode_frame(OPCODE_BINARY, frame.payload))
      elseif frame.opcode == OPCODE_TEXT then
        closing = true
        rx_buf:free()
        send_close_and_disconnect(client, 1003, 'Binary WebSocket interface only')
        return
      elseif frame.opcode == OPCODE_CLOSE then
        closing = true
        rx_buf:free()
        local close_code = 1000
        if #frame.payload >= 2 then
          local hi = frame.payload:byte(1) or 0
          local lo = frame.payload:byte(2) or 0
          close_code = bit.bor(bit.lshift(hi, 8), lo)
        end
        send_close_and_disconnect(client, close_code)
        return
      else
        closing = true
        rx_buf:free()
        send_close_and_disconnect(client, 1002)
        return
      end
    end

    if #rx_buf == 0 then
      rx_buf:reset()
    end
  end

  client:read_start(function(read_err, chunk)
    if closing then
      return
    end
    if read_err or not chunk then
      closing = true
      rx_buf:free()
      http_server.close_client(client)
      return
    end
    rx_buf:put(chunk)
    drain_frames()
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

---@param opts WtrOptions
---@return integer? port
---@return string? err
M.start = function(opts)
  local port, err = http_server.start({
    host = opts.host,
    port = opts.port,
    on_upgrade = handle_upgrade,
  })
  if not port then
    return nil, err
  end

  running = true
  vim.notify(('WS Server listening on %s:%d'):format(opts.host, port))
  return port, nil
end

M.stop = function()
  http_server.stop()

  if running then
    running = false
    vim.notify('WS Server stopped')
  end
end

return M
