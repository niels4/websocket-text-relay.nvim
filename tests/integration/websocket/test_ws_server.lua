local bit = require('bit')
local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

local API_ECHO_REQUEST = string.char(0xFC)
local API_ECHO_RESPONSE = string.char(0xFD)
local API_LOG_ERROR = string.char(0x22, 0x03)

---@type integer
local port = 0

---Encode a masked client-to-server WebSocket frame (RFC 6455 requires clients to mask).
---@param opcode integer
---@param payload string
---@param fin? boolean Defaults to `true`.
---@return string
local function encode_client_frame(opcode, payload, fin)
  local m1, m2, m3, m4 = 0x37, 0xfa, 0x21, 0x3d
  local mask = { m1, m2, m3, m4 }
  local len = #payload
  local fin_bit = fin == false and 0x00 or 0x80
  local b1 = bit.bor(fin_bit, bit.band(opcode, 0x0f))

  local header
  if len < 126 then
    header = string.char(b1, bit.bor(0x80, len), m1, m2, m3, m4)
  elseif len < 65536 then
    header = string.char(b1, bit.bor(0x80, 126), bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff), m1, m2, m3, m4)
  else
    header = string.char(
      b1,
      bit.bor(0x80, 127),
      0,
      0,
      0,
      0,
      bit.band(bit.rshift(len, 24), 0xff),
      bit.band(bit.rshift(len, 16), 0xff),
      bit.band(bit.rshift(len, 8), 0xff),
      bit.band(len, 0xff),
      m1,
      m2,
      m3,
      m4
    )
  end

  ---@type string[]
  local masked = {}
  for i = 1, len do
    local b = payload:byte(i) or 0
    local m = mask[((i - 1) % 4) + 1] or 0
    masked[i] = string.char(bit.bxor(b, m))
  end

  return header .. table.concat(masked)
end

---Decode a single WebSocket frame from the start of a Lua string.
---Returns `(frame, next_index, nil)` on success, `(nil, nil, nil)` when more bytes are needed,
---or `(nil, nil, close_code)` on protocol error.
---@param buf string
---@return WtrWsFrame? frame
---@return integer? next_index
---@return integer? err_code
local function decode_frame(buf)
  local tmp = buffer.new(#buf)
  tmp:put(buf)
  local start_len = #tmp
  local frame, err_code = ws_server.decode_frame_buffer(tmp)
  if not frame then
    return nil, nil, err_code
  end
  local consumed = start_len - #tmp
  return frame, consumed + 1, nil
end

---@class TestWsClient
---@field send fun(opcode: integer, payload: string, fin?: boolean)
---@field send_raw fun(bytes: string)
---@field stop_reading fun()
---@field recv_frame fun(timeout_ms?: integer): WtrWsFrame?
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()
---@field handshake_response string

---Connect a test WebSocket client to `127.0.0.1:<port>` and complete the RFC 6455 HTTP Upgrade.
---@param pipelined_bytes? string Optional raw WebSocket frame bytes sent right after the HTTP upgrade headers.
---@return TestWsClient
local function connect_ws(pipelined_bytes)
  local tcp = assert(vim.uv.new_tcp(), 'failed to create client tcp handle')
  local raw_buf = ''
  local upgraded = false
  local closed = false
  local handshake_response = ''

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n') .. (pipelined_bytes or '')

  tcp:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect test ws client')
    tcp:read_start(function(read_err, chunk)
      if read_err or not chunk then
        closed = true
        if not tcp:is_closing() then
          tcp:close()
        end
        return
      end

      raw_buf = raw_buf .. chunk
      if not upgraded then
        local head_end = raw_buf:find('\r\n\r\n', 1, true)
        if head_end then
          handshake_response = raw_buf:sub(1, head_end + 3)
          raw_buf = raw_buf:sub(head_end + 4)
          upgraded = true
        end
      end
    end)
    tcp:write(req)
  end)

  local ok = vim.wait(2000, function()
    return upgraded or closed
  end, 10)
  assert(ok and upgraded, 'WebSocket upgrade did not complete')

  return {
    handshake_response = handshake_response,
    send = function(opcode, payload, fin)
      tcp:write(encode_client_frame(opcode, payload, fin))
    end,
    send_raw = function(bytes)
      tcp:write(bytes)
    end,
    stop_reading = function()
      if not tcp:is_closing() then
        tcp:read_stop()
      end
    end,
    recv_frame = function(timeout_ms)
      ---@type WtrWsFrame?
      local decoded = nil
      vim.wait(timeout_ms or 2000, function()
        local frame, next_idx = decode_frame(raw_buf)
        if frame and next_idx then
          raw_buf = raw_buf:sub(next_idx)
          decoded = frame
          return true
        end
        return closed
      end, 10)
      return decoded
    end,
    wait_closed = function(timeout_ms)
      return vim.wait(timeout_ms or 2000, function()
        return closed
      end, 10)
    end,
    close = function()
      closed = true
      if not tcp:is_closing() then
        tcp:read_stop()
        tcp:close()
      end
    end,
  }
end

---Query `GET /status` over TCP and return `#decoded.clients` (or `nil` on incomplete/invalid response).
---@return integer?
local function get_status_client_count()
  local raw_req = table.concat({
    'GET /status HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    '',
    '',
  }, '\r\n')

  local client = assert(vim.uv.new_tcp(), 'failed to create status tcp handle')
  local received = ''
  local done = false

  client:connect('127.0.0.1', port, function(connect_err)
    if connect_err then
      done = true
      if not client:is_closing() then
        client:close()
      end
      return
    end
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        done = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
        return
      end
      received = received .. chunk
    end)
    client:write(raw_req)
  end)

  vim.wait(2000, function()
    return done
  end, 10)
  if not client:is_closing() then
    client:read_stop()
    client:close()
  end

  if not done or not vim.startswith(received, 'HTTP/1.1 200 OK\r\n') then
    return nil
  end
  local sep = received:find('\r\n\r\n', 1, true)
  if not sep then
    return nil
  end
  local body = received:sub(sep + 4)
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= 'table' or type(decoded.clients) ~= 'table' then
    return nil
  end
  return #decoded.clients
end

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
      child.lua([[require('websocket-text-relay').setup({ port = 0 })]])
      child.lua([[
        local options = require('websocket-text-relay.options')
        local server_thread = require('websocket-text-relay.websocket.server-thread')
        local bound_port, err = server_thread.start(options.opts)
        if not bound_port then
          error(err or 'child ws-server failed to start')
        end
      ]])
      local bound = child.lua_get([[require('websocket-text-relay.websocket.server-thread').get_port()]])
      assert(type(bound) == 'number' and bound > 0, 'child ws-server failed to bind ephemeral port')
      port = math.floor(bound)
    end,
    post_once = function()
      child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
      child.stop()
    end,
  },
})

T['responds to WebSocket ping with matching pong payload'] = function()
  local ws = connect_ws()
  eq(vim.startswith(ws.handshake_response, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(ws.handshake_response:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n', 1, true) ~= nil, true)

  ws.send(0x9, 'ping-check')
  local pong = ws.recv_frame()
  ws.close()

  eq(pong ~= nil, true)
  ---@cast pong WtrWsFrame
  eq(pong.fin, true)
  eq(pong.opcode, 0xA)
  eq(pong.masked, false)
  eq(pong.payload, 'ping-check')
end

T['echoes small and extended-length binary frames'] = function()
  local ws = connect_ws()

  local small_data = 'hello\0\1\2websocket'
  ws.send(0x2, API_ECHO_REQUEST .. small_data)
  local echoed_small = ws.recv_frame()
  eq(echoed_small ~= nil, true)
  ---@cast echoed_small WtrWsFrame
  eq(echoed_small.opcode, 0x2)
  eq(echoed_small.masked, false)
  eq(echoed_small.payload, API_ECHO_RESPONSE .. small_data)

  local medium_data = string.rep('binary-echo-chunk-', 32)
  ws.send(0x2, API_ECHO_REQUEST .. medium_data)
  local echoed_medium = ws.recv_frame()
  ws.close()

  eq(echoed_medium ~= nil, true)
  ---@cast echoed_medium WtrWsFrame
  eq(echoed_medium.opcode, 0x2)
  eq(echoed_medium.masked, false)
  eq(echoed_medium.payload, API_ECHO_RESPONSE .. medium_data)
end

T['handles pipelined binary frame sent immediately after HTTP upgrade'] = function()
  local ws = connect_ws(encode_client_frame(0x2, API_ECHO_REQUEST .. 'pipelined-echo'))
  local echoed = ws.recv_frame()
  ws.close()

  eq(echoed ~= nil, true)
  ---@cast echoed WtrWsFrame
  eq(echoed.opcode, 0x2)
  eq(echoed.payload, API_ECHO_RESPONSE .. 'pipelined-echo')
end

T['rejects text frames with Close code 1003 and disconnects'] = function()
  local ws = connect_ws()
  ws.send(0x1, 'text frames are rejected')

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1003)
  eq(is_closed, true)
end

T['completes Close handshake and disconnects'] = function()
  local ws = connect_ws()
  ws.send(0x8, string.char(0x03, 0xe8)) -- 1000 Normal Closure

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1000)
  eq(is_closed, true)
end

T['rejects unmasked client frames with Close code 1002 and disconnects'] = function()
  local ws = connect_ws()
  ws.send_raw(ws_server.encode_frame(0x2, 'unmasked-client-payload'))

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['rejects non-minimal extended length frames with Close code 1002 and disconnects'] = function()
  local ws = connect_ws()
  -- Masked binary frame using 16-bit extended length (126) for a 2-byte payload
  local non_minimal = string.char(0x82, bit.bor(0x80, 126), 0x00, 0x02, 0x11, 0x22, 0x33, 0x44, 0x70, 0x4b)
  ws.send_raw(non_minimal)

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['reassembles fragmented binary messages with interleaved ping'] = function()
  local ws = connect_ws()

  ws.send(0x2, API_ECHO_REQUEST .. 'chunk-1:', false)
  ws.send(0x9, 'mid-ping', true)
  ws.send(0x0, 'chunk-2:', false)
  ws.send(0x0, 'chunk-3', true)

  local pong = ws.recv_frame()
  local echoed = ws.recv_frame()
  ws.close()

  eq(pong ~= nil, true)
  ---@cast pong WtrWsFrame
  eq(pong.opcode, 0xA)
  eq(pong.payload, 'mid-ping')

  eq(echoed ~= nil, true)
  ---@cast echoed WtrWsFrame
  eq(echoed.opcode, 0x2)
  eq(echoed.payload, API_ECHO_RESPONSE .. 'chunk-1:chunk-2:chunk-3')
end

T['rejects unexpected continuation frame with Close code 1002 and disconnects'] = function()
  local ws = connect_ws()
  ws.send(0x0, 'orphan-continuation', true)

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['rejects new data frame during incomplete fragmented message with Close code 1002'] = function()
  local ws = connect_ws()
  ws.send(0x2, 'start', false)
  ws.send(0x2, 'interleaved-data', true)

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['rejects 1-byte Close payload with Close code 1002 and disconnects'] = function()
  local ws = connect_ws()
  ws.send(0x8, 'x')

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['rejects forbidden Close status code 1005 with Close code 1002 and disconnects'] = function()
  local ws = connect_ws()
  ws.send(0x8, string.char(0x03, 0xed)) -- 1005 (forbidden on the wire)

  local close_frame = ws.recv_frame()
  local is_closed = ws.wait_closed()
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['handles 12 KiB pipelined binary frame sent immediately after HTTP upgrade'] = function()
  local size = 12 * 1024
  local data = string.rep('0123456789abcdef', size / 16):sub(1, size - 1)
  local ws = connect_ws(encode_client_frame(0x2, API_ECHO_REQUEST .. data))
  eq(vim.startswith(ws.handshake_response, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

  local echoed = ws.recv_frame(3000)
  ws.close()

  eq(echoed ~= nil, true)
  ---@cast echoed WtrWsFrame
  eq(echoed.opcode, 0x2)
  eq(echoed.masked, false)
  eq(#echoed.payload, size)
  eq(echoed.payload, API_ECHO_RESPONSE .. data)
end

T['rejects 2-byte extended-length control frame immediately with Close code 1002'] = function()
  local ws = connect_ws()
  -- Ping (0x89) with masked=1 and 16-bit extended length marker (126 = 0x7e -> 0xfe), no further bytes.
  ws.send_raw('\x89\xfe')

  local close_frame = ws.recv_frame(2000)
  local is_closed = ws.wait_closed(2000)
  ws.close()

  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  local hi = close_frame.payload:byte(1) or 0
  local lo = close_frame.payload:byte(2) or 0
  eq(bit.bor(bit.lshift(hi, 8), lo), 1002)
  eq(is_closed, true)
end

T['echoes >64 KiB non-multiple-of-4 masked binary frame byte-for-byte'] = function()
  local ws = connect_ws()
  local size = 65539
  local chunks = {}
  local chunk_unit = string.rep('\x00\x01\x02\x7f\x80\xfe\xffA', 128)
  local remaining = size - 1
  while remaining > 0 do
    if remaining >= #chunk_unit then
      chunks[#chunks + 1] = chunk_unit
      remaining = remaining - #chunk_unit
    else
      chunks[#chunks + 1] = chunk_unit:sub(1, remaining)
      remaining = 0
    end
  end
  local data = table.concat(chunks)
  local payload = API_ECHO_REQUEST .. data
  eq(#payload, size)

  ws.send(0x2, payload)
  local echoed = ws.recv_frame(4000)
  ws.close()

  eq(echoed ~= nil, true)
  ---@cast echoed WtrWsFrame
  eq(echoed.fin, true)
  eq(echoed.opcode, 0x2)
  eq(echoed.masked, false)
  eq(#echoed.payload, size)
  eq(echoed.payload, API_ECHO_RESPONSE .. data)
end

T['responds to unsupported or empty binary api_code with LOG(ERROR) without closing'] = function()
  local ws = connect_ws()

  ws.send(0x2, string.char(0x99) .. 'ignored')
  local unsupported = ws.recv_frame()
  eq(unsupported ~= nil, true)
  ---@cast unsupported WtrWsFrame
  eq(unsupported.opcode, 0x2)
  eq(unsupported.payload, API_LOG_ERROR .. 'Unsupported api_code: 0x99')

  ws.send(0x2, '')
  local empty_err = ws.recv_frame()
  eq(empty_err ~= nil, true)
  ---@cast empty_err WtrWsFrame
  eq(empty_err.opcode, 0x2)
  eq(empty_err.payload, API_LOG_ERROR .. 'Empty binary message')

  ws.send(0x2, API_ECHO_REQUEST .. 'still-open')
  local echoed = ws.recv_frame()
  ws.close()

  eq(echoed ~= nil, true)
  ---@cast echoed WtrWsFrame
  eq(echoed.opcode, 0x2)
  eq(echoed.payload, API_ECHO_RESPONSE .. 'still-open')
end

T['drops slow client when outbound write queue exceeds 8 MiB'] = function()
  local ws = connect_ws()
  local connected = vim.wait(2000, function()
    return get_status_client_count() == 1
  end, 20)
  eq(connected, true)

  ws.stop_reading()

  local one_mib = 1024 * 1024
  local m1, m2, m3, m4 = 0x37, 0xfa, 0x21, 0x3d
  local header = string.char(
    0x82,
    bit.bor(0x80, 127),
    0,
    0,
    0,
    0,
    bit.band(bit.rshift(one_mib, 24), 0xff),
    bit.band(bit.rshift(one_mib, 16), 0xff),
    bit.band(bit.rshift(one_mib, 8), 0xff),
    bit.band(one_mib, 0xff),
    m1,
    m2,
    m3,
    m4
  )
  local first_unit = string.char(bit.bxor(0xFC, m1), bit.bxor(0x42, m2), bit.bxor(0x43, m3), bit.bxor(0x44, m4))
  local masked_unit = string.char(bit.bxor(0x41, m1), bit.bxor(0x42, m2), bit.bxor(0x43, m3), bit.bxor(0x44, m4))
  local frame_1mib = header .. first_unit .. string.rep(masked_unit, (one_mib / 4) - 1)

  for _ = 1, 16 do
    ws.send_raw(frame_1mib)
  end

  local dropped = vim.wait(3000, function()
    return get_status_client_count() == 0
  end, 20)
  ws.close()

  eq(dropped, true)
end

return T
