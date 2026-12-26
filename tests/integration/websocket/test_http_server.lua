local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

---@type integer
local port = 0

---Send a raw HTTP request over TCP and return the response (closing after `\r\n\r\n` when `stop_on_headers` is true, else on EOF).
---@param raw_req string
---@param target_port? integer
---@param stop_on_headers? boolean
---@return string raw
---@return boolean complete
local function send_raw_http(raw_req, target_port, stop_on_headers)
  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local received = ''
  local done = false

  client:connect('127.0.0.1', target_port or port, function(connect_err)
    assert(not connect_err, 'failed to connect to server')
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
      if stop_on_headers ~= false and received:find('\r\n\r\n', 1, true) then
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
  if not client:is_closing() then
    client:read_stop()
    client:close()
  end

  return received, done
end

---@param method? string
---@param headers? string[]
---@param target? string
---@return { complete: boolean, status_line: string, body: string, raw: string }
local function http_request(method, headers, target)
  local lines = {
    (method or 'GET') .. ' ' .. (target or '/') .. ' HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
  }
  if headers then
    for _, h in ipairs(headers) do
      table.insert(lines, h)
    end
  end
  table.insert(lines, '')
  table.insert(lines, '')

  local raw, complete = send_raw_http(table.concat(lines, '\r\n'), port, false)
  local status_line = raw:match('^([^\r\n]+)') or ''
  local sep = raw:find('\r\n\r\n', 1, true)
  local body = sep and raw:sub(sep + 4) or ''
  return {
    complete = complete,
    status_line = status_line,
    body = body,
    raw = raw,
  }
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
          error(err or 'child server failed to start')
        end
      ]])
      local bound = child.lua_get([[require('websocket-text-relay.websocket.server-thread').get_port()]])
      assert(type(bound) == 'number' and bound > 0, 'child server failed to bind ephemeral port')
      port = math.floor(bound)
    end,
    post_once = function()
      child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
      child.stop()
    end,
  },
})

T['returns 404 JSON for unknown plain GET route without Upgrade header'] = function()
  for _, target in ipairs({ '/', '///', '/unknown', '/unknown/' }) do
    local res = http_request('GET', {}, target)
    eq(res.complete, true)
    eq(res.status_line, 'HTTP/1.1 404 Not Found')
    eq(res.raw:find('Content-Type: application/json; charset=utf-8', 1, true) ~= nil, true)
    eq(vim.json.decode(res.body), { error = 'Not found' })
  end
end

T['GET /status returns JSON and ignores trailing slashes and query params'] = function()
  local child_pid = child.lua_get('math.floor(vim.uv.os_getpid())')
  for _, target in ipairs({ '/status', '/status/', '/status///', '/status?foo=bar', '/status/?foo=bar' }) do
    local res = http_request('GET', {}, target)
    eq(res.complete, true)
    eq(res.status_line, 'HTTP/1.1 200 OK')
    eq(res.raw:find('Content-Type: application/json; charset=utf-8\r\n', 1, true) ~= nil, true)
    eq(res.raw:find('Cache-Control: no-store\r\n', 1, true) ~= nil, true)
    eq(res.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
    eq(res.body:find('"clients":[]', 1, true) ~= nil, true)
    local decoded = vim.json.decode(res.body)
    eq(decoded.status, nil)
    eq(decoded, { server = { pid = child_pid }, watchedFiles = {}, clients = {} })
  end

  local post_res = http_request('POST', {}, '/status')
  eq(post_res.complete, true)
  eq(post_res.status_line, 'HTTP/1.1 405 Method Not Allowed')

  local bad_origin = http_request('GET', { 'Origin: https://evil.com' }, '/status')
  eq(bad_origin.complete, true)
  eq(bad_origin.status_line, 'HTTP/1.1 403 Forbidden')

  local bad_host_raw = send_raw_http('GET /status HTTP/1.1\r\nHost: evil.com:' .. tostring(port) .. '\r\n\r\n', port, false)
  eq(vim.startswith(bad_host_raw, 'HTTP/1.1 403 Forbidden\r\n'), true)
end

T['rejects non-GET method with 405'] = function()
  local res = http_request('POST', {
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 405 Method Not Allowed')
  eq(res.raw:find('Allow: GET', 1, true) ~= nil, true)
end

T['rejects wrong Upgrade header value with 426'] = function()
  local res = http_request('GET', {
    'Connection: Upgrade',
    'Upgrade: h2c',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 426 Upgrade Required')
end

T['rejects Upgrade: websocket without Connection: Upgrade with 426'] = function()
  local res = http_request('GET', {
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 426 Upgrade Required')
end

T['rejects missing or unsupported Sec-WebSocket-Version with 426'] = function()
  local missing = http_request('GET', {
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(missing.complete, true)
  eq(missing.status_line, 'HTTP/1.1 426 Upgrade Required')
  eq(missing.raw:find('Sec-WebSocket-Version: 13', 1, true) ~= nil, true)

  local wrong = http_request('GET', {
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 8',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  })
  eq(wrong.complete, true)
  eq(wrong.status_line, 'HTTP/1.1 426 Upgrade Required')
  eq(wrong.raw:find('Sec-WebSocket-Version: 13', 1, true) ~= nil, true)
end

T['rejects missing or invalid Sec-WebSocket-Key with 400'] = function()
  local missing = http_request('GET', {
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
  })
  eq(missing.complete, true)
  eq(missing.status_line, 'HTTP/1.1 400 Bad Request')

  local invalid = http_request('GET', {
    'Connection: Upgrade',
    'Upgrade: websocket',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: not-a-valid-key',
  })
  eq(invalid.complete, true)
  eq(invalid.status_line, 'HTTP/1.1 400 Bad Request')
end

T['rejects oversized HTTP headers with 431'] = function()
  local res = http_request('GET', {
    'X-Pad: ' .. string.rep('a', 9000),
  })
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 431 Request Header Fields Too Large')
end

T['upgrades valid WebSocket request with 101 and RFC 6455 Sec-WebSocket-Accept'] = function()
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

  local received = send_raw_http(req)
  eq(vim.startswith(received, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(received:find('Upgrade: websocket\r\n', 1, true) ~= nil, true)
  eq(received:find('Connection: Upgrade\r\n', 1, true) ~= nil, true)
  eq(received:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n', 1, true) ~= nil, true)
end

T['negotiates optional Sec-WebSocket-Protocol: wtr.v2 with exact case-sensitive token matching'] = function()
  local cases = {
    {
      name = 'absent header',
      headers = {},
      expect_subprotocol = false,
    },
    {
      name = 'single matching token',
      headers = { 'Sec-WebSocket-Protocol: wtr.v2' },
      expect_subprotocol = true,
    },
    {
      name = 'comma-separated token list',
      headers = { 'Sec-WebSocket-Protocol: chat, wtr.v2, other' },
      expect_subprotocol = true,
    },
    {
      name = 'duplicate header lines',
      headers = {
        'Sec-WebSocket-Protocol: chat',
        'Sec-WebSocket-Protocol: wtr.v2',
      },
      expect_subprotocol = true,
    },
    {
      name = 'non-matching tokens',
      headers = { 'Sec-WebSocket-Protocol: wtr.v1, other' },
      expect_subprotocol = false,
    },
    {
      name = 'wrong-case token',
      headers = { 'Sec-WebSocket-Protocol: WTR.V2' },
      expect_subprotocol = false,
    },
  }

  for _, case in ipairs(cases) do
    local lines = {
      'GET / HTTP/1.1',
      'Host: 127.0.0.1:' .. tostring(port),
      'Connection: Upgrade',
      'Upgrade: websocket',
      'Sec-WebSocket-Version: 13',
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    }
    for _, h in ipairs(case.headers) do
      table.insert(lines, h)
    end
    table.insert(lines, '')
    table.insert(lines, '')

    local received = send_raw_http(table.concat(lines, '\r\n'))
    eq({ name = case.name, ok = vim.startswith(received, 'HTTP/1.1 101 Switching Protocols\r\n') }, { name = case.name, ok = true })
    eq({ name = case.name, ok = received:find('Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n', 1, true) ~= nil }, { name = case.name, ok = true })
    if case.expect_subprotocol then
      eq({ name = case.name, ok = received:find('Sec-WebSocket-Protocol: wtr.v2\r\n', 1, true) ~= nil }, { name = case.name, ok = true })
    else
      eq({ name = case.name, found = received:find('Sec-WebSocket-Protocol:', 1, true) }, { name = case.name, found = nil })
    end
  end
end

---@param target_port integer
---@param host_header? string
---@param extra_headers? string[]
---@return string
local function make_upgrade_req(target_port, host_header, extra_headers)
  local lines = {
    'GET / HTTP/1.1',
    'Host: ' .. (host_header or ('127.0.0.1:' .. tostring(target_port))),
    'Connection: Upgrade',
    'Upgrade: websocket',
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
  return table.concat(lines, '\r\n')
end

---@param target_port integer
---@return uv.uv_tcp_t client
---@return { eof: boolean, data: string } state
local function open_idle_tcp(target_port)
  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local state = { eof = false, data = '' }
  local connected = false

  client:connect('127.0.0.1', target_port, function(connect_err)
    assert(not connect_err, 'failed to connect to server')
    connected = true
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        state.eof = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
        return
      end
      state.data = state.data .. chunk
    end)
  end)

  vim.wait(2000, function()
    return connected
  end, 10)
  eq(connected, true)

  return client, state
end

---@param handle uv.uv_tcp_t
local function close_tcp_safe(handle)
  if not handle:is_closing() then
    handle:read_stop()
    handle:close()
  end
end

---@param fn fun(aux: any)
local function with_aux_child(fn)
  local aux = MiniTest.new_child_neovim()
  aux.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
  local ok, err = pcall(fn, aux)
  pcall(function()
    aux.cmd('WtrDisable')
  end)
  pcall(function()
    aux.lua([[require('websocket-text-relay.websocket.http-server').stop()]])
  end)
  pcall(aux.stop)
  if not ok then
    error(err, 0)
  end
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

T['S-01 Host validation rejects wrong hostname and wrong port, accepts loopback aliases'] = function()
  local wrong_host = send_raw_http(make_upgrade_req(port, 'evil.com:' .. tostring(port)))
  eq(vim.startswith(wrong_host, 'HTTP/1.1 403 Forbidden\r\n'), true)

  local wrong_port = send_raw_http(make_upgrade_req(port, '127.0.0.1:9999'))
  eq(vim.startswith(wrong_port, 'HTTP/1.1 403 Forbidden\r\n'), true)

  local localhost_ok = send_raw_http(make_upgrade_req(port, 'localhost:' .. tostring(port)))
  eq(vim.startswith(localhost_ok, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

  local ipv4_ok = send_raw_http(make_upgrade_req(port, '127.0.0.1:' .. tostring(port)))
  eq(vim.startswith(ipv4_ok, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
end

T['S-01 Origin validation with default empty allowed_hosts allows loopback and rejects external or null'] = function()
  local ok_resp = send_raw_http(make_upgrade_req(port, nil, { 'Origin: http://localhost:3000' }))
  eq(vim.startswith(ok_resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

  local evil_resp = send_raw_http(make_upgrade_req(port, nil, { 'Origin: https://evil.com' }))
  eq(vim.startswith(evil_resp, 'HTTP/1.1 403 Forbidden\r\n'), true)

  local null_resp = send_raw_http(make_upgrade_req(port, nil, { 'Origin: null' }))
  eq(vim.startswith(null_resp, 'HTTP/1.1 403 Forbidden\r\n'), true)
end

T['S-01 exact Origin allowlist is decoupled from Host header'] = function()
  with_aux_child(function(aux)
    aux.lua([[require('websocket-text-relay').setup({ port = 0, allowed_hosts = { 'http://localhost:5173' } })]])
    aux.cmd('WtrEnable')
    local bound = aux.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local ok_resp = send_raw_http(make_upgrade_req(aux_port, '127.0.0.1:' .. tostring(aux_port), { 'Origin: http://localhost:5173' }), aux_port)
    eq(vim.startswith(ok_resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

    local wrong_origin_port = send_raw_http(make_upgrade_req(aux_port, '127.0.0.1:' .. tostring(aux_port), { 'Origin: http://localhost:9999' }), aux_port)
    eq(vim.startswith(wrong_origin_port, 'HTTP/1.1 403 Forbidden\r\n'), true)
  end)
end

T['S-01 bare host allowlist matches host and rejects suffix spoof'] = function()
  with_aux_child(function(aux)
    aux.lua([[require('websocket-text-relay').setup({ port = 0, allowed_hosts = { 'niels4.github.io' } })]])
    aux.cmd('WtrEnable')
    local bound = aux.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local ok_resp = send_raw_http(make_upgrade_req(aux_port, nil, { 'Origin: https://niels4.github.io' }), aux_port)
    eq(vim.startswith(ok_resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

    local spoof_resp = send_raw_http(make_upgrade_req(aux_port, nil, { 'Origin: https://niels4.github.io.evil.com' }), aux_port)
    eq(vim.startswith(spoof_resp, 'HTTP/1.1 403 Forbidden\r\n'), true)
  end)
end

T['S-01 allow_network_access permits non-loopback Host with matching port while still checking port and Origin'] = function()
  with_aux_child(function(aux)
    aux.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0, allow_network_access = true })]])
    aux.cmd('WtrEnable')
    local bound = aux.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local lan_ok = send_raw_http(make_upgrade_req(aux_port, 'my-lan-box.local:' .. tostring(aux_port)), aux_port)
    eq(vim.startswith(lan_ok, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

    local wrong_port = send_raw_http(make_upgrade_req(aux_port, 'my-lan-box.local:9999'), aux_port)
    eq(vim.startswith(wrong_port, 'HTTP/1.1 403 Forbidden\r\n'), true)

    local bad_origin = send_raw_http(make_upgrade_req(aux_port, 'my-lan-box.local:' .. tostring(aux_port), { 'Origin: https://evil.com' }), aux_port)
    eq(vim.startswith(bad_origin, 'HTTP/1.1 403 Forbidden\r\n'), true)
  end)
end

T['S-03 valid Upgrade with 12 KiB pipelined binary payload succeeds and preserves full leftover'] = function()
  with_aux_child(function(aux)
    aux.lua([[
      _G._wtr_expected_leftover = string.rep('\0ABC\255123', 1536)
      _G._wtr_leftover_len = nil
      _G._wtr_leftover_match = nil
      local http_server = require('websocket-text-relay.websocket.http-server')
      _G._wtr_aux_port = http_server.start({
        host = '127.0.0.1',
        port = 0,
        on_upgrade = function(c, _req, leftover)
          _G._wtr_leftover_len = #leftover
          _G._wtr_leftover_match = (leftover == _G._wtr_expected_leftover)
          http_server.close_client(c)
        end,
      })
    ]])
    local bound = aux.lua_get([[_G._wtr_aux_port]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local payload = string.rep('\0ABC\255123', 1536)
    eq(#payload, 12288)
    local resp = send_raw_http(make_upgrade_req(aux_port) .. payload, aux_port)
    eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

    local done = vim.wait(2000, function()
      return aux.lua_get([[_G._wtr_leftover_len ~= nil]])
    end, 10)
    eq(done, true)
    eq(aux.lua_get([[_G._wtr_leftover_len]]), 12288)
    eq(aux.lua_get([[_G._wtr_leftover_match]]), true)
  end)
end

T['S-05 rejects malformed HTTP request lines and headers with 400'] = function()
  local cases = {
    'GET  / HTTP/1.1\r\nHost: 127.0.0.1:' .. tostring(port) .. '\r\n\r\n',
    'GET / HTTP/1\r\nHost: 127.0.0.1:' .. tostring(port) .. '\r\n\r\n',
    'GET / HTTP/1.1\r\nHost: 127.0.0.1:' .. tostring(port) .. '\0\r\n\r\n',
    'GET / HTTP/1.1\r\nMalformedHeader\r\nHost: 127.0.0.1:' .. tostring(port) .. '\r\n\r\n',
    'GET / HTTP/1.1\r\nHost : 127.0.0.1:' .. tostring(port) .. '\r\n\r\n',
    'GET / HTTP/1.1\r\nHost: 127.0.0.1:' .. tostring(port) .. '\r\nX-Ctrl: bad\x07val\r\n\r\n',
  }
  for _, raw_req in ipairs(cases) do
    local resp = send_raw_http(raw_req)
    eq(vim.startswith(resp, 'HTTP/1.1 400 Bad Request\r\n'), true)
  end
end

T['S-02 handshake_timeout_ms closes idle non-upgraded client and resets client count'] = function()
  with_aux_child(function(aux)
    aux.lua([[
      local http_server = require('websocket-text-relay.websocket.http-server')
      _G._wtr_aux_port = http_server.start({
        host = '127.0.0.1',
        port = 0,
        handshake_timeout_ms = 100,
        on_upgrade = function(c)
          http_server.close_client(c)
        end,
      })
    ]])
    local bound = aux.lua_get([[_G._wtr_aux_port]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local c1, s1 = open_idle_tcp(aux_port)
    local seen = vim.wait(1000, function()
      return aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]) == 1
    end, 10)
    eq(seen, true)

    local closed = vim.wait(2000, function()
      return s1.eof and aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]) == 0
    end, 20)
    close_tcp_safe(c1)
    eq(closed, true)
    eq(s1.eof, true)
    eq(aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]), 0)
  end)
end

T['S-02 max_connections drops excess connection immediately and recovers when slot frees'] = function()
  with_aux_child(function(aux)
    aux.lua([[
      local http_server = require('websocket-text-relay.websocket.http-server')
      _G._wtr_aux_port = http_server.start({
        host = '127.0.0.1',
        port = 0,
        max_connections = 2,
        handshake_timeout_ms = 5000,
        on_upgrade = function(c)
          http_server.close_client(c)
        end,
      })
    ]])
    local bound = aux.lua_get([[_G._wtr_aux_port]])
    assert(type(bound) == 'number' and bound > 0, 'aux server failed to bind')
    local aux_port = math.floor(bound)

    local c1 = open_idle_tcp(aux_port)
    local c2 = open_idle_tcp(aux_port)
    local at_cap = vim.wait(1000, function()
      return aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]) == 2
    end, 10)
    if not at_cap then
      close_tcp_safe(c1)
      close_tcp_safe(c2)
    end
    eq(at_cap, true)

    local c3, s3 = open_idle_tcp(aux_port)
    local rejected = vim.wait(1000, function()
      return s3.eof
    end, 10)
    close_tcp_safe(c3)
    eq(rejected, true)
    eq(s3.data, '')
    eq(aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]), 2)

    close_tcp_safe(c1)
    local freed = vim.wait(1000, function()
      return aux.lua_get([[require('websocket-text-relay.websocket.http-server').get_client_count()]]) == 1
    end, 10)
    eq(freed, true)

    local ok_resp = send_raw_http(make_upgrade_req(aux_port), aux_port)
    close_tcp_safe(c2)
    eq(vim.startswith(ok_resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  end)
end

return T
