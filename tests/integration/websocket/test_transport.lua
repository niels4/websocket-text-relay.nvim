local MiniTest = require('mini.test')
local http_server = require('websocket-text-relay.websocket.http-server')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      ws_server.stop()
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
          client:read_stop()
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
  if not client:is_closing() then
    client:read_stop()
    client:close()
  end
  return table.concat(received)
end

---@class WtrTestConn
---@field client uv.uv_tcp_t
---@field is_closed fun(): boolean
---@field close fun()

---@param port integer
---@return WtrTestConn
local function connect_idle(port)
  local client = assert(vim.uv.new_tcp(), 'failed to create idle client tcp handle')
  local connected = false
  local closed = false

  client:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect idle test client')
    connected = true
    client:read_start(function(read_err, data)
      if read_err or not data then
        closed = true
        if not client:is_closing() then
          client:close()
        end
      end
    end)
  end)

  vim.wait(2000, function()
    return connected or closed
  end, 10)

  return {
    client = client,
    is_closed = function()
      return closed
    end,
    close = function()
      closed = true
      if not client:is_closing() then
        client:read_stop()
        client:close()
      end
    end,
  }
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

T['http_server returns 404 Not Found for unknown plain HTTP requests without calling on_upgrade'] = function()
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
  eq(vim.startswith(resp, 'HTTP/1.1 404 Not Found'), true)
end

T['S-02 http_server enforces max_connections and reclaims slots on disconnect'] = function()
  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    max_connections = 2,
    on_upgrade = function(client)
      http_server.close_client(client)
    end,
  })
  eq(err, nil)
  ---@cast port integer

  ---@type WtrTestConn[]
  local conns = {}
  local ok, run_err = pcall(function()
    local c1 = connect_idle(port)
    table.insert(conns, c1)
    local c2 = connect_idle(port)
    table.insert(conns, c2)

    vim.wait(1000, function()
      return http_server.get_client_count() == 2
    end, 10)
    eq(http_server.get_client_count(), 2)

    local c3 = connect_idle(port)
    table.insert(conns, c3)
    vim.wait(1000, function()
      return c3.is_closed()
    end, 10)
    eq(c3.is_closed(), true)
    eq(http_server.get_client_count(), 2)

    c1.close()
    vim.wait(1000, function()
      return http_server.get_client_count() == 1
    end, 10)
    eq(http_server.get_client_count(), 1)

    local c4 = connect_idle(port)
    table.insert(conns, c4)
    vim.wait(1000, function()
      return http_server.get_client_count() == 2
    end, 10)
    eq(http_server.get_client_count(), 2)
    eq(c4.is_closed(), false)
  end)

  for _, conn in ipairs(conns) do
    conn.close()
  end
  http_server.stop()
  if not ok then
    error(run_err)
  end
end

T['S-02 http_server closes idle non-upgraded socket after handshake_timeout_ms'] = function()
  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    handshake_timeout_ms = 80,
    on_upgrade = function(client)
      http_server.close_client(client)
    end,
  })
  eq(err, nil)
  ---@cast port integer

  local c = connect_idle(port)
  local ok, run_err = pcall(function()
    vim.wait(1000, function()
      return http_server.get_client_count() == 1
    end, 10)
    eq(http_server.get_client_count(), 1)

    vim.wait(1000, function()
      return c.is_closed() and http_server.get_client_count() == 0
    end, 10)
    eq(c.is_closed(), true)
    eq(http_server.get_client_count(), 0)
  end)

  c.close()
  http_server.stop()
  if not ok then
    error(run_err)
  end
end

T['S-02 write_and_close handles duplicate tracked calls and untracked tcp handles cleanly'] = function()
  local upgraded = false
  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    on_upgrade = function(client)
      upgraded = true
      http_server.write_and_close(client, 'first', 200)
      http_server.write_and_close(client, 'second', 200)
    end,
  })
  eq(err, nil)
  ---@cast port integer

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')
  local resp = send_raw(port, { req }, false)

  vim.wait(1000, function()
    return upgraded and http_server.get_client_count() == 0
  end, 10)
  eq(upgraded, true)
  eq(http_server.get_client_count(), 0)
  eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)

  -- Untracked TCP handle
  local untracked = assert(vim.uv.new_tcp(), 'failed to create untracked tcp handle')
  local connected = false
  untracked:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect untracked handle')
    connected = true
  end)
  vim.wait(1000, function()
    return connected
  end, 10)
  eq(connected, true)

  http_server.write_and_close(untracked, 'bye', 200)
  vim.wait(1000, function()
    return untracked:is_closing()
  end, 10)
  eq(untracked:is_closing(), true)
end

T['S-03 & P-03 http_server upgrades 1-byte chunks across delimiter'] = function()
  local captured = false
  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    on_upgrade = function(client)
      captured = true
      http_server.close_client(client)
    end,
  })
  eq(err, nil)
  ---@cast port integer

  local raw = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  ---@type string[]
  local chunks = {}
  for i = 1, #raw do
    chunks[i] = raw:sub(i, i)
  end

  local resp = send_raw(port, chunks, true)
  vim.wait(1000, function()
    return captured
  end, 10)
  eq(captured, true)
  eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
end

T['S-03 & P-03 http_server upgrades with 12 KiB pipelined binary payload and rejects >8192B headers'] = function()
  ---@type string?
  local captured_leftover = nil
  local port, err = http_server.start({
    host = '127.0.0.1',
    port = 0,
    on_upgrade = function(client, _req, leftover)
      captured_leftover = leftover
      http_server.close_client(client)
    end,
  })
  eq(err, nil)
  ---@cast port integer

  local pipelined = string.rep('\0\1\2\255', 3 * 1024)
  eq(#pipelined, 12288)

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n') .. pipelined

  local resp = send_raw(port, { req }, true)
  vim.wait(1000, function()
    return captured_leftover ~= nil
  end, 10)
  eq(vim.startswith(resp, 'HTTP/1.1 101 Switching Protocols\r\n'), true)
  eq(captured_leftover, pipelined)

  local oversized = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'X-Big: ' .. string.rep('a', 9000),
    '',
    '',
  }, '\r\n')
  local resp431 = send_raw(port, { oversized }, false)
  eq(vim.startswith(resp431, 'HTTP/1.1 431 Request Header Fields Too Large'), true)
end

T['S-04 http_server.start returns nil, err, nil for invalid host without throwing or notifying'] = function()
  ---@type string[]
  local notifications = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(notifications, msg)
  end
  local ok, port, err, err_code = pcall(http_server.start, {
    host = 'not-an-ip-address',
    port = 0,
    on_upgrade = function(client)
      http_server.close_client(client)
    end,
  })
  vim.notify = orig_notify

  eq(ok, true)
  eq(port, nil)
  eq(err ~= nil, true)
  eq(err_code, nil)
  eq(http_server.is_running(), false)
  eq(#notifications, 0)
end

---@param listen boolean
---@return uv.uv_tcp_t sock
---@return integer port
local function bind_ephemeral(listen)
  local sock = assert(vim.uv.new_tcp(), 'failed to create holder tcp socket')
  local bind_ok, bind_err = sock:bind('127.0.0.1', 0)
  if not bind_ok then
    sock:close()
    error('failed to bind holder socket: ' .. tostring(bind_err))
  end
  if listen then
    local listen_ok, listen_err = sock:listen(16, function() end)
    if not listen_ok then
      sock:close()
      error('failed to listen on holder socket: ' .. tostring(listen_err))
    end
  end
  local info = assert(sock:getsockname(), 'failed to inspect holder socket name')
  return sock, info.port
end

T['http_server.start and ws_server.start report EADDRINUSE when port is already bound and listening'] = function()
  local holder, busy_port = bind_ephemeral(true)
  local ok, run_err = pcall(function()
    local hp, herr, hcode = http_server.start({
      host = '127.0.0.1',
      port = busy_port,
      on_upgrade = function(client)
        http_server.close_client(client)
      end,
    })
    eq(hp, nil)
    eq(type(herr) == 'string' and #herr > 0, true)
    eq(hcode, 'EADDRINUSE')
    eq(http_server.is_running(), false)

    local wp, werr, wcode = ws_server.start({
      host = '127.0.0.1',
      port = busy_port,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    eq(wp, nil)
    eq(type(werr) == 'string' and #werr > 0, true)
    eq(wcode, 'EADDRINUSE')
    eq(ws_server.is_running(), false)
  end)

  if not holder:is_closing() then
    holder:close()
  end
  if not ok then
    error(run_err)
  end
end

T['http_server.start and ws_server.start report EADDRINUSE when port is bound without listen'] = function()
  local holder, busy_port = bind_ephemeral(false)
  local ok, run_err = pcall(function()
    local hp, herr, hcode = http_server.start({
      host = '127.0.0.1',
      port = busy_port,
      on_upgrade = function(client)
        http_server.close_client(client)
      end,
    })
    eq(hp, nil)
    eq(type(herr) == 'string' and #herr > 0, true)
    eq(hcode, 'EADDRINUSE')
    eq(http_server.is_running(), false)

    local wp, werr, wcode = ws_server.start({
      host = '127.0.0.1',
      port = busy_port,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    eq(wp, nil)
    eq(type(werr) == 'string' and #werr > 0, true)
    eq(wcode, 'EADDRINUSE')
    eq(ws_server.is_running(), false)
  end)

  if not holder:is_closing() then
    holder:close()
  end
  if not ok then
    error(run_err)
  end
end

T['http_server.start and ws_server.start report nil err_code for invalid host and EADDRNOTAVAIL for unreachable IP'] = function()
  local wp_bad, werr_bad, wcode_bad = ws_server.start({
    host = 'not-an-ip-address',
    port = 0,
    updates_per_second = 30,
    allow_network_access = false,
    allowed_hosts = {},
  })
  eq(wp_bad, nil)
  eq(type(werr_bad) == 'string' and #werr_bad > 0, true)
  eq(wcode_bad, nil)
  eq(ws_server.is_running(), false)

  local hp_unreach, herr_unreach, hcode_unreach = http_server.start({
    host = '192.0.2.1',
    port = 0,
    on_upgrade = function(client)
      http_server.close_client(client)
    end,
  })
  eq(hp_unreach, nil)
  eq(type(herr_unreach) == 'string' and #herr_unreach > 0, true)
  eq(hcode_unreach, 'EADDRNOTAVAIL')
  eq(http_server.is_running(), false)

  local wp_unreach, werr_unreach, wcode_unreach = ws_server.start({
    host = '192.0.2.1',
    port = 0,
    updates_per_second = 30,
    allow_network_access = false,
    allowed_hosts = {},
  })
  eq(wp_unreach, nil)
  eq(type(werr_unreach) == 'string' and #werr_unreach > 0, true)
  eq(wcode_unreach, 'EADDRNOTAVAIL')
  eq(ws_server.is_running(), false)
end

T['S-07 double ws_server.start returns existing port without rebinding or notifying'] = function()
  ---@type string[]
  local notifications = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(notifications, msg)
  end

  local ok, run_err = pcall(function()
    local port1, err1 = ws_server.start({
      host = '127.0.0.1',
      port = 0,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    eq(err1, nil)
    eq(type(port1) == 'number' and port1 > 0, true)

    local port2, err2 = ws_server.start({
      host = '0.0.0.0',
      port = 9999,
      updates_per_second = 30,
      allow_network_access = true,
      allowed_hosts = {},
    })
    eq(err2, nil)
    eq(port2, port1)
    eq(#notifications, 0)

    ws_server.stop()
  end)

  vim.notify = orig_notify
  if not ok then
    error(run_err)
  end
end

T['ws_server.stop cleanly tears down an active upgraded client and allows restart'] = function()
  local port1, err1 = ws_server.start({
    host = '127.0.0.1',
    port = 0,
    updates_per_second = 30,
    allow_network_access = false,
    allowed_hosts = {},
  })
  eq(err1, nil)
  eq(type(port1) == 'number' and port1 > 0, true)
  ---@cast port1 integer

  local client = assert(vim.uv.new_tcp(), 'failed to create ws client tcp handle')
  local upgraded = false
  local closed = false
  ---@type string[]
  local received = {}

  client:connect('127.0.0.1', port1, function(connect_err)
    assert(not connect_err, 'failed to connect ws client')
    client:read_start(function(read_err, data)
      if read_err or not data then
        closed = true
        if not client:is_closing() then
          client:read_stop()
          client:close()
        end
        return
      end
      if not upgraded then
        table.insert(received, data)
        if table.concat(received):find('\r\n\r\n', 1, true) then
          upgraded = true
        end
      end
    end)

    local req = table.concat({
      'GET / HTTP/1.1',
      'Host: 127.0.0.1:' .. tostring(port1),
      'Upgrade: websocket',
      'Connection: Upgrade',
      'Sec-WebSocket-Version: 13',
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
      '',
      '',
    }, '\r\n')
    client:write(req)
  end)

  local ok, run_err = pcall(function()
    vim.wait(1000, function()
      return upgraded and next(require('websocket-text-relay.websocket.state').clients) ~= nil
    end, 10)
    eq(upgraded, true)
    eq(next(require('websocket-text-relay.websocket.state').clients) ~= nil, true)
    eq(vim.startswith(table.concat(received), 'HTTP/1.1 101 Switching Protocols\r\n'), true)
    eq(http_server.get_client_count(), 1)

    ws_server.stop()
    eq(http_server.get_client_count(), 0)
    eq(ws_server.is_running(), false)

    vim.wait(1000, function()
      return closed
    end, 10)
    eq(closed, true)

    local port2, err2 = ws_server.start({
      host = '127.0.0.1',
      port = 0,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    eq(err2, nil)
    eq(type(port2) == 'number' and port2 > 0, true)
    eq(ws_server.is_running(), true)
  end)

  if not client:is_closing() then
    client:read_stop()
    client:close()
  end
  if not ok then
    error(run_err)
  end
end

return T
