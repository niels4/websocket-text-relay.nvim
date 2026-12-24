local bit = require('bit')
local buffer = require('string.buffer')
local ffi = require('ffi')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_api = require('websocket-text-relay.websocket.ws-api')

local INITIAL_RX_BUF_BYTES = 65536
local MAX_FRAME_BYTES = 16 * 1024 * 1024
local MAX_WRITE_QUEUE_BYTES = 8 * 1024 * 1024

local IS_LE = ffi.abi('le')
local UINTPTR_T = ffi.typeof('uintptr_t')
local U32_T = ffi.typeof('uint32_t')
local U32_PTR_T = ffi.typeof('uint32_t*')

local OPCODE_CONTINUATION = 0x0
local OPCODE_TEXT = 0x1
local OPCODE_BINARY = 0x2
local OPCODE_CLOSE = 0x8
local OPCODE_PING = 0x9
local OPCODE_PONG = 0xA

---@class WtrBytePtr: ffi.cdata*
---@field [integer] integer
---@operator add(integer): WtrBytePtr

---@class WtrU32Ptr: ffi.cdata*
---@field [integer] integer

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

---@type table<uv.uv_tcp_t, fun()>
local active_sessions = {}

---@param ptr WtrBytePtr
---@param len integer
---@param m1 integer
---@param m2 integer
---@param m3 integer
---@param m4 integer
local function unmask_inplace(ptr, len, m1, m2, m3, m4)
  if len <= 0 or (m1 == 0 and m2 == 0 and m3 == 0 and m4 == 0) then
    return
  end

  if len < 8 then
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
    return
  end

  local low32 = tonumber(ffi.cast(U32_T, ffi.cast(UINTPTR_T, ptr)))
  ---@cast low32 integer
  local mis = bit.band(low32, 3)
  local off = 0
  if mis ~= 0 then
    local peel = 4 - mis
    if peel == 1 then
      ptr[0] = bit.bxor(ptr[0], m1)
      m1, m2, m3, m4 = m2, m3, m4, m1
    elseif peel == 2 then
      ptr[0] = bit.bxor(ptr[0], m1)
      ptr[1] = bit.bxor(ptr[1], m2)
      m1, m2, m3, m4 = m3, m4, m1, m2
    else
      ptr[0] = bit.bxor(ptr[0], m1)
      ptr[1] = bit.bxor(ptr[1], m2)
      ptr[2] = bit.bxor(ptr[2], m3)
      m1, m2, m3, m4 = m4, m1, m2, m3
    end
    off = peel
  end

  local mask32
  if IS_LE then
    mask32 = bit.bor(m1, bit.lshift(m2, 8), bit.lshift(m3, 16), bit.lshift(m4, 24))
  else
    mask32 = bit.bor(bit.lshift(m1, 24), bit.lshift(m2, 16), bit.lshift(m3, 8), m4)
  end

  local p32 = ffi.cast(U32_PTR_T, ptr + off)
  ---@cast p32 WtrU32Ptr
  local words = bit.rshift(len - off, 2)
  local w = 0
  local w4 = words - 3
  while w < w4 do
    p32[w] = bit.bxor(p32[w], mask32)
    p32[w + 1] = bit.bxor(p32[w + 1], mask32)
    p32[w + 2] = bit.bxor(p32[w + 2], mask32)
    p32[w + 3] = bit.bxor(p32[w + 3], mask32)
    w = w + 4
  end
  while w < words do
    p32[w] = bit.bxor(p32[w], mask32)
    w = w + 1
  end

  local tail = off + bit.lshift(words, 2)
  if tail < len then
    ptr[tail] = bit.bxor(ptr[tail], m1)
    if tail + 1 < len then
      ptr[tail + 1] = bit.bxor(ptr[tail + 1], m2)
      if tail + 2 < len then
        ptr[tail + 2] = bit.bxor(ptr[tail + 2], m3)
      end
    end
  end
end

---Encode a FIN=1 unmasked server-to-client WebSocket frame header (2, 4, or 10 bytes).
---@param opcode integer
---@param len integer
---@return string
M.encode_frame_header = function(opcode, len)
  if len < 0 then
    error(('frame payload length must be non-negative, got %d'):format(len), 2)
  end
  local op = bit.band(opcode, 0x0f)
  if op >= 0x8 and len > 125 then
    error(('control frame payload exceeds 125 bytes: %d'):format(len), 2)
  end

  local b1 = bit.bor(0x80, op)
  if len < 126 then
    return string.char(b1, len)
  elseif len < 65536 then
    return string.char(b1, 126, bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff))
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
  )
end

---Encode an unmasked server-to-client WebSocket frame (FIN=1).
---@param opcode integer
---@param payload string
---@return string
M.encode_frame = function(opcode, payload)
  return M.encode_frame_header(opcode, #payload) .. payload
end

---Build scatter-gather chunks `{ frame_header, ...non_empty_payload_parts }` for `uv_stream_t:write`
---without concatenating payload slices.
---@param opcode integer
---@param payload string|string[]
---@return string[]
M.build_frame_chunks = function(opcode, payload)
  if type(payload) == 'string' then
    local header = M.encode_frame_header(opcode, #payload)
    if #payload > 0 then
      return { header, payload }
    end
    return { header }
  end

  local total_len = 0
  for _, part in ipairs(payload) do
    total_len = total_len + #part
  end

  ---@type string[]
  local chunks = { M.encode_frame_header(opcode, total_len) }
  for _, part in ipairs(payload) do
    if #part > 0 then
      chunks[#chunks + 1] = part
    end
  end
  return chunks
end

---Encode a WebSocket Close frame with a 2-byte big-endian status code and optional reason.
---@param code integer
---@param reason? string
---@return string
M.encode_close_frame = function(code, reason)
  local payload = string.char(bit.band(bit.rshift(code, 8), 0xff), bit.band(code, 0xff)) .. (reason or '')
  return M.encode_frame(OPCODE_CLOSE, payload)
end

---@param code integer
---@return boolean
local function is_valid_close_code(code)
  return (code >= 1000 and code <= 1003) or (code >= 1007 and code <= 1011) or (code >= 3000 and code <= 4999)
end

---Parse and validate a WebSocket Close frame payload (length and RFC 6455 status code).
---Returns `(code, nil)` when valid (an empty payload yields `1000`),
---or `(nil, 1002)` on invalid length or forbidden status code.
---Reason bytes are ignored since the connection is binary-only and already closing.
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

  -- Control frames (opcode >= 0x8) must not be fragmented and must have payload <= 125 bytes.
  if opcode >= 0x8 and (not fin or payload_len > 125) then
    return nil, 1002
  end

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
  local assembler = M.new_message_assembler(MAX_FRAME_BYTES)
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

      if frame.opcode == OPCODE_TEXT and not assembler.in_progress() then
        fail(1003, 'Binary WebSocket interface only')
        return
      end

      local msg, msg_err = assembler.push(frame)
      if msg_err then
        fail(msg_err)
        return
      end

      if msg then
        if msg.opcode == OPCODE_PING then
          if not write_frame(client, OPCODE_PONG, msg.payload) then
            fail()
            return
          end
        elseif msg.opcode == OPCODE_PONG then
          -- No-op on unsolicited pong.
        elseif msg.opcode == OPCODE_BINARY then
          ws_api.on_message(client, msg.payload)
        elseif msg.opcode == OPCODE_CLOSE then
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
    if not write_frame(client, OPCODE_BINARY, payload) then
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
M.start = function(opts)
  if http_server.is_running() then
    return http_server.get_port(), nil
  end

  local port, err = http_server.start({
    host = opts.host,
    port = opts.port,
    allow_network_access = opts.allow_network_access,
    allowed_hosts = opts.allowed_hosts,
    on_upgrade = handle_upgrade,
  })
  if not port then
    return nil, err
  end

  return port, nil
end

M.stop = function()
  for _, cleanup in pairs(active_sessions) do
    cleanup()
  end
  http_server.stop()
  ws_api.on_server_stop()
end

return M
