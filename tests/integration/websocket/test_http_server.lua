local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

---@type integer
local port = 0

---@param extra_args string[]
---@return { code: integer, status_line: string, raw: string }
local function curl(extra_args)
  local cmd = { 'curl', '-sS', '-i', '--http1.1', '--max-time', '2' }
  for _, arg in ipairs(extra_args) do
    table.insert(cmd, arg)
  end
  table.insert(cmd, ('http://127.0.0.1:%d/'):format(port))

  local res = vim.system(cmd, { text = true }):wait()
  local raw = res.stdout or ''
  local status_line = raw:match('^([^\r\n]+)') or ''
  return {
    code = res.code,
    status_line = status_line,
    raw = raw,
  }
end

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
      child.lua([[require('websocket-text-relay').setup({ port = 0 })]])
      child.cmd('WtrEnable')
      local bound = child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]])
      assert(type(bound) == 'number' and bound > 0, 'child server failed to bind ephemeral port')
      port = math.floor(bound)
    end,
    post_once = function()
      child.cmd('WtrDisable')
      child.stop()
    end,
  },
})

T['rejects plain GET without Upgrade header with 426'] = function()
  local res = curl({})
  eq(res.code, 0)
  eq(res.status_line, 'HTTP/1.1 426 Upgrade Required')
  eq(res.raw:find('Upgrade: websocket', 1, true) ~= nil, true)
end

T['rejects non-GET method with 405'] = function()
  local res = curl({
    '-X',
    'POST',
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Version: 13',
    '-H',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.code, 0)
  eq(res.status_line, 'HTTP/1.1 405 Method Not Allowed')
  eq(res.raw:find('Allow: GET', 1, true) ~= nil, true)
end

T['rejects wrong Upgrade header value with 426'] = function()
  local res = curl({
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: h2c',
    '-H',
    'Sec-WebSocket-Version: 13',
    '-H',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.code, 0)
  eq(res.status_line, 'HTTP/1.1 426 Upgrade Required')
end

T['rejects Upgrade: websocket without Connection: Upgrade with 426'] = function()
  local res = curl({
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Version: 13',
    '-H',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.code, 0)
  eq(res.status_line, 'HTTP/1.1 426 Upgrade Required')
end

T['rejects missing or unsupported Sec-WebSocket-Version with 426'] = function()
  local missing = curl({
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(missing.code, 0)
  eq(missing.status_line, 'HTTP/1.1 426 Upgrade Required')
  eq(missing.raw:find('Sec-WebSocket-Version: 13', 1, true) ~= nil, true)

  local wrong = curl({
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Version: 8',
    '-H',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(wrong.code, 0)
  eq(wrong.status_line, 'HTTP/1.1 426 Upgrade Required')
  eq(wrong.raw:find('Sec-WebSocket-Version: 13', 1, true) ~= nil, true)
end

T['rejects missing or invalid Sec-WebSocket-Key with 400'] = function()
  local missing = curl({
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Version: 13',
  })
  eq(missing.code, 0)
  eq(missing.status_line, 'HTTP/1.1 400 Bad Request')

  local invalid = curl({
    '-H',
    'Connection: Upgrade',
    '-H',
    'Upgrade: websocket',
    '-H',
    'Sec-WebSocket-Version: 13',
    '-H',
    'Sec-WebSocket-Key: not-a-valid-key',
  })
  eq(invalid.code, 0)
  eq(invalid.status_line, 'HTTP/1.1 400 Bad Request')
end

T['rejects oversized HTTP headers with 431'] = function()
  local res = curl({
    '-H',
    'X-Pad: ' .. string.rep('a', 9000),
  })
  eq(res.code, 0)
  eq(res.status_line, 'HTTP/1.1 431 Request Header Fields Too Large')
end

T['upgrades valid WebSocket request with 101 and RFC 6455 Sec-WebSocket-Accept'] = function()
  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local received = ''
  local done = false

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  client:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect to server')
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        done = true
        if not client:is_closing() then
          client:close()
        end
        return
      end
      received = received .. chunk
      if received:find('\r\n\r\n', 1, true) then
        done = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
      end
    end)
    client:write(req)
  end)

  vim.wait(2000, function()
    return done
  end, 10)

  eq(vim.startswith(received, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(received:find('Upgrade: websocket\r\n', 1, true) ~= nil, true)
  eq(received:find('Connection: Upgrade\r\n', 1, true) ~= nil, true)
  eq(received:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n', 1, true) ~= nil, true)
end

---Send a raw HTTP request over TCP and return the response head.
---@param raw_req string
---@return string
local function send_raw_http(raw_req)
  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local received = ''
  local done = false

  client:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect to server')
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        done = true
        if not client:is_closing() then
          client:close()
        end
        return
      end
      received = received .. chunk
      if received:find('\r\n\r\n', 1, true) then
        done = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
      end
    end)
    client:write(raw_req)
  end)

  vim.wait(2000, function()
    return done
  end, 10)

  return received
end

T['rejects upgrade request missing Host header with 400'] = function()
  local req = table.concat({
    'GET / HTTP/1.1',
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  local resp = send_raw_http(req)
  eq(vim.startswith(resp, 'HTTP/1.1 400 Bad Request\r\n'), true)
end

T['upgrades request with multi-token Upgrade header and duplicate Connection lines'] = function()
  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Connection: Upgrade',
    'Connection: keep-alive',
    'Upgrade: h2c, websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  local resp = send_raw_http(req)
  eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(resp:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n', 1, true) ~= nil, true)
end

return T
