local bit = require('bit')
local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set()

T['compute_accept_key matches RFC 6455 test vector'] = function()
  eq(http_server.compute_accept_key('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=')
end

T['parse_http_request parses request line and lowercased headers'] = function()
  local raw = table.concat({
    'GET /ws HTTP/1.1',
    'Host: 127.0.0.1:38379',
    'Upgrade: WebSocket',
    'Connection: keep-alive, Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  local req = http_server.parse_http_request(raw)
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  eq(req.method, 'GET')
  eq(req.target, '/ws')
  eq(req.version, 'HTTP/1.1')
  eq(req.headers['host'], '127.0.0.1:38379')
  eq(req.headers['upgrade'], 'WebSocket')
  eq(req.headers['connection'], 'keep-alive, Upgrade')
  eq(req.headers['sec-websocket-version'], '13')
  eq(req.headers['sec-websocket-key'], 'dGhlIHNhbXBsZSBub25jZQ==')
  eq(http_server.is_upgrade_request(req), true)
end

T['is_upgrade_request rejects non-upgrade HTTP requests'] = function()
  local raw = 'GET / HTTP/1.1\r\nHost: 127.0.0.1:38379\r\n\r\n'
  local req = http_server.parse_http_request(raw)
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  eq(http_server.is_upgrade_request(req), false)
end

T['validate_upgrade_request rejects missing or duplicate Host header with 400'] = function()
  local missing_host = table.concat({
    'GET / HTTP/1.1',
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')
  local req1 = http_server.parse_http_request(missing_host)
  eq(req1 ~= nil, true)
  ---@cast req1 WtrHttpRequest
  local rej1 = http_server.validate_upgrade_request(req1)
  eq(rej1 ~= nil, true)
  ---@cast rej1 WtrHttpRejection
  eq(rej1.status, '400 Bad Request')

  local dup_host = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:38379',
    'Host: localhost:38379',
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')
  local req2 = http_server.parse_http_request(dup_host)
  eq(req2 ~= nil, true)
  ---@cast req2 WtrHttpRequest
  local rej2 = http_server.validate_upgrade_request(req2)
  eq(rej2 ~= nil, true)
  ---@cast rej2 WtrHttpRejection
  eq(rej2.status, '400 Bad Request')
end

T['validate_upgrade_request accepts comma-separated Upgrade and duplicate Connection headers'] = function()
  local raw = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:38379',
    'Upgrade: h2c, WebSocket',
    'Connection: Upgrade',
    'Connection: keep-alive',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')
  local req = http_server.parse_http_request(raw)
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  eq(req.headers['connection'], 'Upgrade, keep-alive')
  eq(http_server.validate_upgrade_request(req), nil)
end

T['validate_upgrade_request rejects Sec-WebSocket-Key with non-zero base64 padding bits'] = function()
  -- 22nd character 'B' (000001) has non-zero low padding bits for a 16-byte base64 value
  local raw = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:38379',
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZB==',
    '',
    '',
  }, '\r\n')
  local req = http_server.parse_http_request(raw)
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  local rej = http_server.validate_upgrade_request(req)
  eq(rej ~= nil, true)
  ---@cast rej WtrHttpRejection
  eq(rej.status, '400 Bad Request')
end

T['decode_frame_buffer decodes split and back-to-back frames from string.buffer'] = function()
  local rx = buffer.new(64)
  local f1 = ws_server.encode_frame(0x2, 'first')
  local f2 = ws_server.encode_frame(0x2, 'second')

  -- Partial first frame returns nil without consuming bytes
  rx:put(f1:sub(1, 3))
  local partial, err = ws_server.decode_frame_buffer(rx)
  eq(partial, nil)
  eq(err, nil)
  eq(#rx, 3)

  -- Completing first frame + adding second frame drains both cleanly
  rx:put(f1:sub(4) .. f2)
  local decoded1, err1 = ws_server.decode_frame_buffer(rx)
  eq(err1, nil)
  eq(decoded1 ~= nil, true)
  ---@cast decoded1 WtrWsFrame
  eq(decoded1.payload, 'first')
  eq(#rx, #f2)

  local decoded2, err2 = ws_server.decode_frame_buffer(rx)
  eq(err2, nil)
  eq(decoded2 ~= nil, true)
  ---@cast decoded2 WtrWsFrame
  eq(decoded2.payload, 'second')
  eq(#rx, 0)
end

---Build a masked WebSocket frame for unit tests (payload < 126 bytes).
---@param fin boolean
---@param opcode integer
---@param payload string
---@return string
local function build_masked_frame(fin, opcode, payload)
  local m1, m2, m3, m4 = 0x12, 0x34, 0x56, 0x78
  local mask = { m1, m2, m3, m4 }
  local b1 = bit.bor(fin and 0x80 or 0x00, bit.band(opcode, 0x0f))
  local b2 = bit.bor(0x80, #payload)
  ---@type string[]
  local masked = {}
  for i = 1, #payload do
    local b = payload:byte(i) or 0
    local m = mask[((i - 1) % 4) + 1] or 0
    masked[i] = string.char(bit.bxor(b, m))
  end
  return string.char(b1, b2, m1, m2, m3, m4) .. table.concat(masked)
end

T['decode_frame_buffer enforces masking when require_masked is true'] = function()
  local unmasked = ws_server.encode_frame(0x2, 'hello')

  local rx_strict = buffer.new(32)
  rx_strict:put(unmasked)
  local frame, err = ws_server.decode_frame_buffer(rx_strict, true)
  eq(frame, nil)
  eq(err, 1002)

  local rx_masked = buffer.new(32)
  rx_masked:put(build_masked_frame(true, 0x2, 'hello'))
  local ok_frame, ok_err = ws_server.decode_frame_buffer(rx_masked, true)
  eq(ok_err, nil)
  eq(ok_frame ~= nil, true)
  ---@cast ok_frame WtrWsFrame
  eq(ok_frame.masked, true)
  eq(ok_frame.payload, 'hello')
end

T['decode_frame_buffer rejects non-minimal length encodings and MSB-set 64-bit length'] = function()
  -- 16-bit extended length used for 125 bytes (should be inline)
  local rx_126 = buffer.new(32)
  rx_126:put(string.char(0x82, 126, 0x00, 125))
  local f1, e1 = ws_server.decode_frame_buffer(rx_126)
  eq(f1, nil)
  eq(e1, 1002)

  -- 64-bit extended length used for 65535 bytes (should use 126)
  local rx_127 = buffer.new(32)
  rx_127:put(string.char(0x82, 127, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xff))
  local f2, e2 = ws_server.decode_frame_buffer(rx_127)
  eq(f2, nil)
  eq(e2, 1002)

  -- 64-bit extended length with MSB set (invalid per RFC 6455 Section 5.2)
  local rx_msb = buffer.new(32)
  rx_msb:put(string.char(0x82, 127, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00))
  local f3, e3 = ws_server.decode_frame_buffer(rx_msb)
  eq(f3, nil)
  eq(e3, 1002)

  -- 64-bit extended length >= 4 GiB with MSB clear -> 1009 Message Too Big
  local rx_huge = buffer.new(32)
  rx_huge:put(string.char(0x82, 127, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00))
  local f4, e4 = ws_server.decode_frame_buffer(rx_huge)
  eq(f4, nil)
  eq(e4, 1009)
end

T['decode_frame_buffer rejects reserved opcodes with 1002'] = function()
  local rx_data = buffer.new(16)
  rx_data:put(string.char(0x83, 0x00))
  local f1, e1 = ws_server.decode_frame_buffer(rx_data)
  eq(f1, nil)
  eq(e1, 1002)

  local rx_ctrl = buffer.new(16)
  rx_ctrl:put(string.char(0x8B, 0x00))
  local f2, e2 = ws_server.decode_frame_buffer(rx_ctrl)
  eq(f2, nil)
  eq(e2, 1002)
end

T['new_message_assembler reassembles fragmented messages with empty fragments and interleaved control frames'] = function()
  local assembler = ws_server.new_message_assembler()

  local m1, e1 = assembler.push({ fin = false, opcode = 0x2, masked = true, payload = 'hel' })
  eq(m1, nil)
  eq(e1, nil)
  eq(assembler.in_progress(), true)

  -- Interleaved Ping passes through without disturbing the in-progress message
  local ping, ping_err = assembler.push({ fin = true, opcode = 0x9, masked = true, payload = 'hb' })
  eq(ping_err, nil)
  eq(ping, { opcode = 0x9, payload = 'hb' })
  eq(assembler.in_progress(), true)

  -- Empty continuation fragment is allowed
  local m2, e2 = assembler.push({ fin = false, opcode = 0x0, masked = true, payload = '' })
  eq(m2, nil)
  eq(e2, nil)

  local m3, e3 = assembler.push({ fin = false, opcode = 0x0, masked = true, payload = 'lo ' })
  eq(m3, nil)
  eq(e3, nil)

  -- Interleaved Pong also passes through
  local pong, pong_err = assembler.push({ fin = true, opcode = 0xA, masked = true, payload = '' })
  eq(pong_err, nil)
  eq(pong, { opcode = 0xA, payload = '' })
  eq(assembler.in_progress(), true)

  -- Final continuation frame completes the message and resets state
  local done, done_err = assembler.push({ fin = true, opcode = 0x0, masked = true, payload = 'world' })
  eq(done_err, nil)
  eq(done, { opcode = 0x2, payload = 'hello world' })
  eq(assembler.in_progress(), false)

  -- Subsequent unfragmented message works cleanly
  local next_msg, next_err = assembler.push({ fin = true, opcode = 0x2, masked = true, payload = 'after' })
  eq(next_err, nil)
  eq(next_msg, { opcode = 0x2, payload = 'after' })
end

T['new_message_assembler handles all-empty fragmented messages'] = function()
  local assembler = ws_server.new_message_assembler()

  local m1, e1 = assembler.push({ fin = false, opcode = 0x2, masked = true, payload = '' })
  eq(m1, nil)
  eq(e1, nil)

  local m2, e2 = assembler.push({ fin = true, opcode = 0x0, masked = true, payload = '' })
  eq(e2, nil)
  eq(m2, { opcode = 0x2, payload = '' })
  eq(assembler.in_progress(), false)
end

T['new_message_assembler rejects unexpected continuation frame with 1002'] = function()
  local assembler = ws_server.new_message_assembler()

  local msg, err = assembler.push({ fin = true, opcode = 0x0, masked = true, payload = 'orphan' })
  eq(msg, nil)
  eq(err, 1002)
end

T['new_message_assembler rejects new data frame during incomplete fragmented message with 1002'] = function()
  local assembler = ws_server.new_message_assembler()

  local m1, e1 = assembler.push({ fin = false, opcode = 0x2, masked = true, payload = 'part1' })
  eq(m1, nil)
  eq(e1, nil)

  local m2, e2 = assembler.push({ fin = true, opcode = 0x2, masked = true, payload = 'interrupt' })
  eq(m2, nil)
  eq(e2, 1002)
  eq(assembler.in_progress(), false)

  -- Interleaving a text data frame during a binary fragment is also 1002
  assembler.push({ fin = false, opcode = 0x2, masked = true, payload = 'part1' })
  local m3, e3 = assembler.push({ fin = true, opcode = 0x1, masked = true, payload = 'text' })
  eq(m3, nil)
  eq(e3, 1002)
  eq(assembler.in_progress(), false)
end

T['new_message_assembler rejects fragmented message exceeding max_bytes with 1009'] = function()
  local assembler = ws_server.new_message_assembler(10)

  local m1, e1 = assembler.push({ fin = false, opcode = 0x2, masked = true, payload = '123456' })
  eq(m1, nil)
  eq(e1, nil)

  local m2, e2 = assembler.push({ fin = true, opcode = 0x0, masked = true, payload = '78901' })
  eq(m2, nil)
  eq(e2, 1009)
  eq(assembler.in_progress(), false)
end

---@param code integer
---@param reason? string
---@return string
local function close_payload(code, reason)
  return string.char(bit.band(bit.rshift(code, 8), 0xff), bit.band(code, 0xff)) .. (reason or '')
end

T['parse_close_payload accepts empty payload and valid RFC 6455 close codes'] = function()
  local c0, e0 = ws_server.parse_close_payload('')
  eq(c0, 1000)
  eq(e0, nil)

  local valid_codes = { 1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 3000, 4000, 4999 }
  for _, code in ipairs(valid_codes) do
    local c, e = ws_server.parse_close_payload(close_payload(code, 'bye'))
    eq(c, code)
    eq(e, nil)
  end
end

T['parse_close_payload rejects 1-byte payload and forbidden status codes with 1002'] = function()
  local c1, e1 = ws_server.parse_close_payload('x')
  eq(c1, nil)
  eq(e1, 1002)

  local invalid_codes = { 0, 999, 1004, 1005, 1006, 1012, 1015, 1016, 2999, 5000, 65535 }
  for _, code in ipairs(invalid_codes) do
    local c, e = ws_server.parse_close_payload(close_payload(code))
    eq(c, nil)
    eq(e, 1002)
  end
end

---Build an HTTP/1.1 WebSocket upgrade request with optional Host override and extra headers.
---@param override_host? string
---@param extra_headers? string[]
---@return WtrHttpRequest
local function make_upgrade_req(override_host, extra_headers)
  local lines = {
    'GET / HTTP/1.1',
    'Host: ' .. (override_host or '127.0.0.1:38379'),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  }
  if extra_headers then
    for _, h in ipairs(extra_headers) do
      table.insert(lines, h)
    end
  end
  table.insert(lines, '')
  table.insert(lines, '')
  local req = http_server.parse_http_request(table.concat(lines, '\r\n'))
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  return req
end

---@param req WtrHttpRequest
---@param policy WtrHttpValidationPolicy
---@param expected_status? string
local function expect_upgrade_status(req, policy, expected_status)
  local rej = http_server.validate_upgrade_request(req, policy)
  if expected_status == nil then
    eq(rej, nil)
    return
  end
  eq(rej ~= nil, true)
  ---@cast rej WtrHttpRejection
  eq(rej.status, expected_status)
end

---Build a masked WebSocket frame for any payload length and 4-byte mask.
---@param fin boolean
---@param opcode integer
---@param payload string
---@param mask integer[]
---@return string
local function build_masked_frame_any(fin, opcode, payload, mask)
  local len = #payload
  local b1 = bit.bor(fin and 0x80 or 0x00, bit.band(opcode, 0x0f))
  local hdr
  if len < 126 then
    hdr = string.char(b1, bit.bor(0x80, len))
  elseif len < 65536 then
    hdr = string.char(b1, bit.bor(0x80, 126), bit.band(bit.rshift(len, 8), 0xff), bit.band(len, 0xff))
  else
    hdr = string.char(
      b1,
      bit.bor(0x80, 127),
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
  local m1 = mask[1] or 0
  local m2 = mask[2] or 0
  local m3 = mask[3] or 0
  local m4 = mask[4] or 0
  ---@type string[]
  local masked = {}
  for i = 1, len do
    local b = payload:byte(i) or 0
    local m = mask[((i - 1) % 4) + 1] or 0
    masked[i] = string.char(bit.bxor(b, m))
  end
  return hdr .. string.char(m1, m2, m3, m4) .. table.concat(masked)
end

T['S-01 validate_upgrade_request enforces Host policy and loopback aliases'] = function()
  local policy = { host = '127.0.0.1', port = 38379 }

  expect_upgrade_status(make_upgrade_req('evil.com:38379'), policy, '403 Forbidden')
  expect_upgrade_status(make_upgrade_req('127.0.0.1:9999'), policy, '403 Forbidden')
  expect_upgrade_status(make_upgrade_req('[deadbeef]'), policy, '400 Bad Request')

  expect_upgrade_status(make_upgrade_req('localhost:38379'), policy, nil)
  expect_upgrade_status(make_upgrade_req('localhost'), policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379'), policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1'), policy, nil)
  expect_upgrade_status(make_upgrade_req('[::1]:38379'), policy, nil)
  expect_upgrade_status(make_upgrade_req('[::1]'), policy, nil)

  local lan_policy = { host = '0.0.0.0', port = 38379, allow_network_access = true }
  expect_upgrade_status(make_upgrade_req('192.168.1.10:38379'), lan_policy, nil)
  expect_upgrade_status(make_upgrade_req('my-lan-box.local:38379'), lan_policy, nil)
  expect_upgrade_status(make_upgrade_req('192.168.1.10:9999'), lan_policy, '403 Forbidden')
end

T['S-01 validate_upgrade_request enforces decoupled Origin allowlist'] = function()
  local default_policy = { host = '127.0.0.1', port = 38379, allowed_hosts = {} }

  -- Origin absent is allowed
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379'), default_policy, nil)

  -- Default loopback origins allowed
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://localhost:5173' }), default_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://127.0.0.1:3000' }), default_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://[::1]:8080' }), default_policy, nil)

  -- External, null, and duplicate origins rejected
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://evil.com' }), default_policy, '403 Forbidden')
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: null' }), default_policy, '403 Forbidden')
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://localhost:5173', 'Origin: https://evil.com' }), default_policy, '403 Forbidden')

  -- Exact origin decoupled from Host (F-01)
  local exact_policy = { host = '127.0.0.1', port = 38379, allowed_hosts = { 'http://localhost:5173' } }
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://localhost:5173' }), exact_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://localhost:9999' }), exact_policy, '403 Forbidden')

  -- Default port normalization (http:80, https:443)
  local norm_policy = {
    host = '127.0.0.1',
    port = 38379,
    allowed_hosts = { 'http://a.example.com', 'http://b.example.com:80', 'https://c.example.com', 'https://d.example.com:443' },
  }
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://a.example.com:80' }), norm_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://b.example.com' }), norm_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://c.example.com:443' }), norm_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://d.example.com' }), norm_policy, nil)

  -- host:port entry
  local host_port_policy = { host = '127.0.0.1', port = 38379, allowed_hosts = { 'app.example.com:8443' } }
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://app.example.com:8443' }), host_port_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://app.example.com:8443' }), host_port_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://app.example.com:443' }), host_port_policy, '403 Forbidden')

  -- Bare host rejects suffix-spoof
  local bare_policy = { host = '127.0.0.1', port = 38379, allowed_hosts = { 'example.com' } }
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://example.com' }), bare_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: https://example.com.evil.com' }), bare_policy, '403 Forbidden')

  -- Unbracketed IPv6 in allowed_hosts matches bracketed Origin
  local ipv6_policy = { host = '127.0.0.1', port = 38379, allowed_hosts = { '::1' } }
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://[::1]:5173' }), ipv6_policy, nil)
  expect_upgrade_status(make_upgrade_req('127.0.0.1:38379', { 'Origin: http://127.0.0.1:5173' }), ipv6_policy, '403 Forbidden')
end

T['S-05 parse_http_request enforces strict RFC 9112 syntax'] = function()
  local invalid = {
    'GET / HTTP/1.1\r\nHost: 127.0.0.1\0foo\r\n\r\n',
    'GET / HTTP/1.1\rHost: 127.0.0.1\r\n\r\n',
    'GET / HTTP/1.1\nHost: 127.0.0.1\r\n\r\n',
    'GET / HTTP/1.1\r\nX-A: a\rb\r\n\r\n',
    'GET / HTTP/1.1\r\nX-A: a\nb\r\n\r\n',
    'GET  / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n',
    'GET\t/\tHTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n',
    'G@T / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n',
    'GET / HTTP/1\r\nHost: 127.0.0.1\r\n\r\n',
    'GET / FOO/1.1\r\nHost: 127.0.0.1\r\n\r\n',
    'GET / HTTP/1.1\r\nNoColonHeader\r\n\r\n',
    'GET / HTTP/1.1\r\nHost : 127.0.0.1\r\n\r\n',
    'GET / HTTP/1.1\r\nBad Header: val\r\n\r\n',
    'GET / HTTP/1.1\r\nX-Test: a\x07b\r\n\r\n',
    'GET / HTTP/1.1\r\nX-Test: a\x7fb\r\n\r\n',
  }
  for _, raw in ipairs(invalid) do
    eq(http_server.parse_http_request(raw), nil)
  end

  local with_tab = http_server.parse_http_request('GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Tab: a\tb\r\n\r\n')
  eq(with_tab ~= nil, true)
  ---@cast with_tab WtrHttpRequest
  eq(with_tab.headers['x-tab'], 'a\tb')

  local with_trailing_nul = http_server.parse_http_request('GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n\0\0\0')
  eq(with_trailing_nul ~= nil, true)
  ---@cast with_trailing_nul WtrHttpRequest
  eq(with_trailing_nul.headers['host'], '127.0.0.1')
end

T['S-06 decode_frame_buffer rejects invalid control frames immediately with 1002'] = function()
  local cases = {
    string.char(0x89, 126),
    string.char(0x88, 126),
    string.char(0x89, 127),
    string.char(0x09, 0x00),
    string.char(0x89, 127, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00),
  }
  for _, bytes in ipairs(cases) do
    local rx = buffer.new(16)
    rx:put(bytes)
    local frame, err = ws_server.decode_frame_buffer(rx)
    eq(frame, nil)
    eq(err, 1002)
  end
end

T['S-06 frame encoders enforce 125-byte control payload limit'] = function()
  eq(#ws_server.encode_frame_header(0x9, 125), 2)
  eq(#ws_server.encode_frame(0x9, string.rep('p', 125)), 127)
  eq(#ws_server.encode_close_frame(1000, string.rep('r', 123)), 127)

  local ok_hdr = pcall(ws_server.encode_frame_header, 0x9, 126)
  eq(ok_hdr, false)

  local ok_frame = pcall(ws_server.encode_frame, 0xA, string.rep('p', 126))
  eq(ok_frame, false)

  local ok_close = pcall(ws_server.encode_close_frame, 1000, string.rep('r', 124))
  eq(ok_close, false)
end

T['P-01 encode_frame_header produces exact 2-, 4-, and 10-byte headers matching encode_frame'] = function()
  local lengths = {
    { len = 0, hdr_len = 2 },
    { len = 1, hdr_len = 2 },
    { len = 125, hdr_len = 2 },
    { len = 126, hdr_len = 4 },
    { len = 65535, hdr_len = 4 },
    { len = 65536, hdr_len = 10 },
    { len = 70000, hdr_len = 10 },
  }
  for _, case in ipairs(lengths) do
    local payload = string.rep('A', case.len)
    local hdr = ws_server.encode_frame_header(0x2, case.len)
    local frame = ws_server.encode_frame(0x2, payload)
    eq(#hdr, case.hdr_len)
    eq(frame:sub(1, case.hdr_len), hdr)
    eq(#frame, case.hdr_len + case.len)
  end
end

T['build_frame_chunks handles empty and small string payloads'] = function()
  local empty_chunks = ws_server.build_frame_chunks(0x2, '')
  eq(#empty_chunks, 1)
  eq(empty_chunks[1], ws_server.encode_frame(0x2, ''))

  local small_chunks = ws_server.build_frame_chunks(0x2, 'hello')
  eq(#small_chunks, 2)
  eq(small_chunks[2], 'hello')
  eq(table.concat(small_chunks), ws_server.encode_frame(0x2, 'hello'))
end

T['build_frame_chunks skips empty parts and avoids concatenating multi-part arrays'] = function()
  local chunks = ws_server.build_frame_chunks(0x2, { '', 'abc', '', 'def', '' })
  eq(#chunks, 3)
  eq(chunks[2], 'abc')
  eq(chunks[3], 'def')
  eq(table.concat(chunks), ws_server.encode_frame(0x2, 'abcdef'))

  local all_empty = ws_server.build_frame_chunks(0x2, { '', '' })
  eq(#all_empty, 1)
  eq(all_empty[1], ws_server.encode_frame(0x2, ''))
end

T['build_frame_chunks encodes 16-bit and 64-bit extended headers across multi-part arrays'] = function()
  local hdr126 = 'header'
  local body120 = string.rep('b', 120)
  local chunks126 = ws_server.build_frame_chunks(0x2, { hdr126, body120 })
  eq(#chunks126, 3)
  eq(#chunks126[1], 4)
  eq(chunks126[2], hdr126)
  eq(chunks126[3], body120)
  eq(table.concat(chunks126), ws_server.encode_frame(0x2, hdr126 .. body120))

  local hdr300 = 'meta:'
  local body295 = string.rep('z', 295)
  local chunks300 = ws_server.build_frame_chunks(0x2, { hdr300, body295 })
  eq(#chunks300, 3)
  eq(#chunks300[1], 4)
  eq(table.concat(chunks300), ws_server.encode_frame(0x2, hdr300 .. body295))

  local hdr64 = 'H'
  local body64 = string.rep('x', 65536)
  local chunks64 = ws_server.build_frame_chunks(0x2, { hdr64, body64 })
  eq(#chunks64, 3)
  eq(#chunks64[1], 10)
  eq(chunks64[2], hdr64)
  eq(chunks64[3], body64)
  eq(table.concat(chunks64), ws_server.encode_frame(0x2, hdr64 .. body64))
end

T['P-04 decode_frame_buffer unmasks accurately across all 4 alignments, lengths, and masks'] = function()
  local lengths = { 0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64, 65, 125, 126, 257, 1024 }
  local masks = {
    { 0xfe, 0xdc, 0xba, 0x98 },
    { 0, 0, 0, 0 },
  }

  for _, mask in ipairs(masks) do
    for _, len in ipairs(lengths) do
      ---@type string[]
      local parts = {}
      for i = 1, len do
        parts[i] = string.char((i * 37 + len) % 256)
      end
      local payload = table.concat(parts)
      local masked_frame = build_masked_frame_any(true, 0x2, payload, mask)

      for pad = 0, 3 do
        local rx = buffer.new(len + 32)
        if pad > 0 then
          rx:put(string.rep('X', pad))
          rx:skip(pad)
        end
        rx:put(masked_frame)

        local decoded, err = ws_server.decode_frame_buffer(rx, true)
        eq(err, nil)
        eq(decoded ~= nil, true)
        ---@cast decoded WtrWsFrame
        eq(decoded.masked, true)
        eq(decoded.payload, payload)
        eq(#rx, 0)
      end
    end
  end
end

return T
