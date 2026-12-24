local MiniTest = require('mini.test')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set()

---@param bytes string
---@return string
local function to_hex(bytes)
  local out = {}
  for i = 1, #bytes do
    out[i] = ('%02x'):format(bytes:byte(i) or 0)
  end
  return table.concat(out)
end

T['WS_ACCEPT_GUID matches RFC 6455 and http-server re-exports compute_accept_key'] = function()
  eq(ws_hashing.WS_ACCEPT_GUID, '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
  eq(http_server.compute_accept_key, ws_hashing.compute_accept_key)
end

T['base64_encode matches RFC 4648 test vectors'] = function()
  eq(ws_hashing.base64_encode(''), '')
  eq(ws_hashing.base64_encode('f'), 'Zg==')
  eq(ws_hashing.base64_encode('fo'), 'Zm8=')
  eq(ws_hashing.base64_encode('foo'), 'Zm9v')
  eq(ws_hashing.base64_encode('foob'), 'Zm9vYg==')
  eq(ws_hashing.base64_encode('fooba'), 'Zm9vYmE=')
  eq(ws_hashing.base64_encode('foobar'), 'Zm9vYmFy')
end

T['sha1_binary matches standard test vectors and block-padding boundaries'] = function()
  eq(to_hex(ws_hashing.sha1_binary('')), 'da39a3ee5e6b4b0d3255bfef95601890afd80709')
  eq(to_hex(ws_hashing.sha1_binary('abc')), 'a9993e364706816aba3e25717850c26c9cd0d89d')
  eq(to_hex(ws_hashing.sha1_binary('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq')), '84983e441c3bd26ebaae4aa1f95129e5e54670f1')
  -- 55 bytes (exact single-block fit), 56 bytes (spills to 2 blocks), 64 bytes (full block)
  eq(to_hex(ws_hashing.sha1_binary(string.rep('a', 55))), 'c1c8bbdc22796e28c0e15163d20899b65621d65a')
  eq(to_hex(ws_hashing.sha1_binary(string.rep('a', 56))), 'c2db330f6083854c99d4b5bfb6e8f29f201be699')
  eq(to_hex(ws_hashing.sha1_binary(string.rep('a', 64))), '0098ba824b5c16427bd7a1122a5a442a25ec644d')
end

T['compute_accept_key matches RFC 6455 test vector'] = function()
  eq(ws_hashing.compute_accept_key('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=')
end

T['has_header_token matches comma-separated tokens case-insensitively'] = function()
  eq(ws_hashing.has_header_token(nil, 'upgrade'), false)
  eq(ws_hashing.has_header_token('', 'upgrade'), false)
  eq(ws_hashing.has_header_token('Upgrade', 'upgrade'), true)
  eq(ws_hashing.has_header_token('keep-alive, Upgrade', 'upgrade'), true)
  eq(ws_hashing.has_header_token('h2c , WebSocket , custom', 'websocket'), true)
  eq(ws_hashing.has_header_token('websockets', 'websocket'), false)
  eq(ws_hashing.has_header_token('my-upgrade', 'upgrade'), false)
end

T['generate_websocket_key produces 24-byte valid base64 accepted by http-server'] = function()
  local key1, err1 = ws_hashing.generate_websocket_key()
  eq(err1, nil)
  eq(key1 ~= nil, true)
  ---@cast key1 string
  eq(#key1, 24)
  eq(key1:match('^[A-Za-z0-9+/]+[AQgw]==$') ~= nil, true)

  local key2, err2 = ws_hashing.generate_websocket_key()
  eq(err2, nil)
  eq(key2 ~= nil, true)
  ---@cast key2 string
  eq(#key2, 24)
  eq(key1 ~= key2, true)

  local raw = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:38379',
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: ' .. key1,
    '',
    '',
  }, '\r\n')
  local req = http_server.parse_http_request(raw)
  eq(req ~= nil, true)
  ---@cast req WtrHttpRequest
  eq(http_server.validate_upgrade_request(req), nil)
end

return T
