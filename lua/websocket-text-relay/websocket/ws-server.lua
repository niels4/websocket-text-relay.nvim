local bit = require('bit')
local buffer = require('string.buffer')
local ffi = require('ffi')
local http_server = require('websocket-text-relay.websocket.http-server')

local INITIAL_RX_BUF_BYTES = 65536
local MAX_FRAME_BYTES = 16 * 1024 * 1024

local OPCODE_CONTINUATION = 0x0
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

---@class WtrWsMessage
---@field opcode integer
---@field payload string

---@class WtrWsMessageAssembler
---@field push fun(frame: WtrWsFrame): WtrWsMessage?, integer?
---@field in_progress fun(): boolean
---@field reset fun()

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

---Validate a strict RFC 3629 UTF-8 byte sequence starting at `start_pos`.
---@param s string
---@param start_pos? integer 1-based start index (defaults to 1).
---@return boolean
local function is_valid_utf8(s, start_pos)
  local len = #s
  local i = start_pos or 1
  while i <= len do
    local b1 = s:byte(i) or 0
    if b1 <= 0x7f then
      i = i + 1
    elseif b1 >= 0xc2 and b1 <= 0xdf then
      if i + 1 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      if b2 < 0x80 or b2 > 0xbf then
        return false
      end
      i = i + 2
    elseif b1 == 0xe0 then
      if i + 2 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      if b2 < 0xa0 or b2 > 0xbf or b3 < 0x80 or b3 > 0xbf then
        return false
      end
      i = i + 3
    elseif (b1 >= 0xe1 and b1 <= 0xec) or b1 == 0xee or b1 == 0xef then
      if i + 2 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      if b2 < 0x80 or b2 > 0xbf or b3 < 0x80 or b3 > 0xbf then
        return false
      end
      i = i + 3
    elseif b1 == 0xed then
      if i + 2 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      if b2 < 0x80 or b2 > 0x9f or b3 < 0x80 or b3 > 0xbf then
        return false
      end
      i = i + 3
    elseif b1 == 0xf0 then
      if i + 3 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      local b4 = s:byte(i + 3) or 0
      if b2 < 0x90 or b2 > 0xbf or b3 < 0x80 or b3 > 0xbf or b4 < 0x80 or b4 > 0xbf then
        return false
      end
      i = i + 4
    elseif b1 >= 0xf1 and b1 <= 0xf3 then
      if i + 3 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      local b4 = s:byte(i + 3) or 0
      if b2 < 0x80 or b2 > 0xbf or b3 < 0x80 or b3 > 0xbf or b4 < 0x80 or b4 > 0xbf then
        return false
      end
      i = i + 4
    elseif b1 == 0xf4 then
      if i + 3 > len then
        return false
      end
      local b2 = s:byte(i + 1) or 0
      local b3 = s:byte(i + 2) or 0
      local b4 = s:byte(i + 3) or 0
      if b2 < 0x80 or b2 > 0x8f or b3 < 0x80 or b3 > 0xbf or b4 < 0x80 or b4 > 0xbf then
        return false
      end
      i = i + 4
    else
      return false
    end
  end
  return true
end

---@param code integer
---@return boolean
local function is_valid_close_code(code)
  return (code >= 1000 and code <= 1003) or (code >= 1007 and code <= 1011) or (code >= 3000 and code <= 4999)
end

---Parse and validate a WebSocket Close frame payload (RFC 6455 Sections 5.5.1, 7.4.1, 7.4.2).
---Returns `(code, nil)` when valid (an empty payload yields `1000`),
---or `(nil, err_code)` on error (`1002` for invalid length or status code, `1007` for invalid UTF-8 reason).
---@param payload string
---@return integer? close_code
---@return integer? err_code
M.parse_close_payload = function(payload)
  local len = #payload
  if len == 0 then
    return 1000, nil
  end
  if len == 1 then
    return nil, 1002
  end

  local hi = payload:byte(1) or 0
  local lo = payload:byte(2) or 0
  local code = bit.bor(bit.lshift(hi, 8), lo)
  if not is_valid_close_code(code) then
    return nil, 1002
  end

  if len > 2 and not is_valid_utf8(payload, 3) then
    return nil, 1007
  end

  return code, nil
end

---Decode and consume a single WebSocket frame from a LuaJIT `string.buffer`.
---Unmasks payload bytes in-place inside the buffer and advances the read cursor with `rx_buf:skip()`.
---Returns `(frame, nil)` on success, `(nil, nil)` when more bytes are needed,
---or `(nil, close_code)` on protocol error.
---@param rx_buf string.buffer
---@param require_masked? boolean When true, rejects unmasked frames with close code 1002 (RFC 6455 Section 5.1).
---@return WtrWsFrame? frame
---@return integer? err_code
M.decode_frame_buffer = function(rx_buf, require_masked)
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
  if (opcode >= 0x3 and opcode <= 0x7) or opcode > 0xA then
    return nil, 1002
  end

  local masked = bit.band(b2, 0x80) ~= 0
  if require_masked and not masked then
    return nil, 1002
  end

  local payload_len = bit.band(b2, 0x7f)
  local pos = 2

  if payload_len == 126 then
    if buf_len < pos + 2 then
      return nil, nil
    end
    payload_len = bit.bor(bit.lshift(ptr[pos], 8), ptr[pos + 1])
    if payload_len < 126 then
      return nil, 1002
    end
    pos = pos + 2
  elseif payload_len == 127 then
    if buf_len < pos + 8 then
      return nil, nil
    end
    if ptr[pos] >= 0x80 then
      return nil, 1002
    end
    if ptr[pos] ~= 0 or ptr[pos + 1] ~= 0 or ptr[pos + 2] ~= 0 or ptr[pos + 3] ~= 0 then
      return nil, 1009
    end
    payload_len = ptr[pos + 4] * 0x1000000 + ptr[pos + 5] * 0x10000 + ptr[pos + 6] * 0x100 + ptr[pos + 7]
    if payload_len < 65536 then
      return nil, 1002
    end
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

---Create a per-connection RFC 6455 fragmented message assembler.
---Control frames (opcode >= 0x8) pass through immediately even while a fragmented data message
---is in progress. Returns `(message, nil)` when a complete message or control frame is ready,
---`(nil, nil)` while waiting for more continuation frames, or `(nil, close_code)` on protocol error.
---@param max_bytes? integer Maximum total bytes across a fragmented message (defaults to `MAX_FRAME_BYTES`).
---@return WtrWsMessageAssembler
M.new_message_assembler = function(max_bytes)
  local limit = max_bytes or MAX_FRAME_BYTES
  ---@type integer?
  local frag_opcode = nil
  ---@type string[]
  local frag_chunks = {}
  local frag_len = 0

  local function reset()
    frag_opcode = nil
    frag_chunks = {}
    frag_len = 0
  end

  return {
    in_progress = function()
      return frag_opcode ~= nil
    end,
    reset = reset,
    push = function(frame)
      local opcode = frame.opcode

      -- Control frames may be interleaved between fragments of a data message (RFC 6455 Section 5.4).
      if opcode >= 0x8 then
        if opcode > 0xA or not frame.fin or #frame.payload > 125 then
          return nil, 1002
        end
        return { opcode = opcode, payload = frame.payload }, nil
      end

      if opcode == OPCODE_CONTINUATION then
        if not frag_opcode then
          return nil, 1002
        end
        local next_len = frag_len + #frame.payload
        if next_len > limit then
          reset()
          return nil, 1009
        end
        if #frame.payload > 0 then
          frag_chunks[#frag_chunks + 1] = frame.payload
          frag_len = next_len
        end
        if not frame.fin then
          return nil, nil
        end
        local complete_opcode = frag_opcode
        local complete_payload = table.concat(frag_chunks)
        reset()
        return { opcode = complete_opcode, payload = complete_payload }, nil
      end

      if opcode ~= OPCODE_TEXT and opcode ~= OPCODE_BINARY then
        return nil, 1002
      end

      if frag_opcode ~= nil then
        reset()
        return nil, 1002
      end

      if #frame.payload > limit then
        return nil, 1009
      end

      if frame.fin then
        return { opcode = opcode, payload = frame.payload }, nil
      end

      frag_opcode = opcode
      frag_chunks = {}
      frag_len = #frame.payload
      if frag_len > 0 then
        frag_chunks[1] = frame.payload
      end
      return nil, nil
    end,
  }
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
  local assembler = M.new_message_assembler(MAX_FRAME_BYTES)
  local closing = false

  local function drain_frames()
    while not closing do
      local frame, err_code = M.decode_frame_buffer(rx_buf, true)
      if err_code then
        closing = true
        assembler.reset()
        rx_buf:free()
        send_close_and_disconnect(client, err_code)
        return
      end
      if not frame then
        break
      end

      if frame.opcode == OPCODE_TEXT and not assembler.in_progress() then
        closing = true
        assembler.reset()
        rx_buf:free()
        send_close_and_disconnect(client, 1003, 'Binary WebSocket interface only')
        return
      end

      local msg, msg_err = assembler.push(frame)
      if msg_err then
        closing = true
        assembler.reset()
        rx_buf:free()
        send_close_and_disconnect(client, msg_err)
        return
      end

      if msg then
        if msg.opcode == OPCODE_PING then
          client:write(M.encode_frame(OPCODE_PONG, msg.payload))
        elseif msg.opcode == OPCODE_PONG then
          -- No-op on unsolicited pong.
        elseif msg.opcode == OPCODE_BINARY then
          client:write(M.encode_frame(OPCODE_BINARY, msg.payload))
        elseif msg.opcode == OPCODE_TEXT then
          closing = true
          assembler.reset()
          rx_buf:free()
          send_close_and_disconnect(client, 1003, 'Binary WebSocket interface only')
          return
        elseif msg.opcode == OPCODE_CLOSE then
          closing = true
          assembler.reset()
          rx_buf:free()
          local close_code, close_err = M.parse_close_payload(msg.payload)
          send_close_and_disconnect(client, close_err or close_code or 1000)
          return
        else
          closing = true
          assembler.reset()
          rx_buf:free()
          send_close_and_disconnect(client, 1002)
          return
        end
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
      assembler.reset()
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
