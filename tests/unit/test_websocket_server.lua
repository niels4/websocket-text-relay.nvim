local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      http_server.stop()
    end,
  },
})

---Send raw HTTP bytes (optionally split across multiple writes) and return bytes received until EOF or `\r\n\r\n`.
---@param port integer
---@param chunks string[]
---@param stop_on_headers boolean
---@return string
local function send_raw(port, chunks, stop_on_headers)
  local client = assert(vim.uv.new_tcp(), 'failed to create client tcp handle')
  local done = false
  ---@type string[]
  local received = {}

  client:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect to test server')
    client:read_start(function(read_err, data)
      if read_err or not data then
        done = true
        if not client:is_closing() then
          client:close()
        end
        return
      end
      table.insert(received, data)
      if stop_on_headers and table.concat(received):find('\r\n\r\n', 1, true) then
        done = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
      end
    end)

    local function write_next(idx)
      if idx > #chunks then
        return
      end
      client:write(chunks[idx], function()
        write_next(idx + 1)
      end)
    end
    write_next(1)
  end)

  vim.wait(2000, function()
    return done
  end, 10)
  return table.concat(received)
end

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

T['http_server upgrades split request with 101 and passes leftover bytes to on_upgrade'] = function()
  ---@type WtrHttpRequest?
  local captured_req = nil
  ---@type string?
  local captured_leftover = nil

  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    on_upgrade = function(client, req, leftover)
      captured_req = req
      captured_leftover = leftover
      if not client:is_closing() then
        client:close()
      end
    end,
  })
  eq(err, nil)
  eq(type(port) == 'number' and port > 0, true)
  ---@cast port integer

  local resp = send_raw(port, {
    'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n',
    'Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\nPIPELINED',
  }, true)

  vim.wait(1000, function()
    return captured_req ~= nil
  end, 10)

  eq(captured_req ~= nil, true)
  ---@cast captured_req WtrHttpRequest
  eq(captured_req.method, 'GET')
  eq(captured_leftover, 'PIPELINED')
  eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(resp:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=', 1, true) ~= nil, true)
end

T['http_server returns 426 Upgrade Required for plain HTTP requests without calling on_upgrade'] = function()
  local upgraded = false

  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    on_upgrade = function(client)
      upgraded = true
      if not client:is_closing() then
        client:close()
      end
    end,
  })
  eq(err, nil)
  ---@cast port integer

  local resp = send_raw(port, {
    'GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n',
  }, false)

  eq(upgraded, false)
  eq(vim.startswith(resp, 'HTTP/1.1 426 Upgrade Required'), true)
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

return T
