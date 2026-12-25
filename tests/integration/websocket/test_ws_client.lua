local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local ws_client = require('websocket-text-relay.websocket.ws-client')
local initial_is_open = ws_client.is_open()
local initial_state = ws_client.get_state()
local initial_send_ok, initial_send_err = ws_client.send_binary('early')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality
local OPCODE = ws_frame.OPCODE

---@class WtrMockServer
---@field port integer
---@field close fun()

---@type WtrMockServer[]
local active_mock_servers = {}

---@param on_conn fun(sock: uv.uv_tcp_t)
---@return WtrMockServer
local function start_mock_tcp_server(on_conn)
  local srv, srv_err = vim.uv.new_tcp()
  if not srv then
    error('failed to create mock tcp server: ' .. tostring(srv_err))
  end
  local bind_ok, bind_err = srv:bind('127.0.0.1', 0)
  if not bind_ok then
    srv:close()
    error('failed to bind mock tcp server: ' .. tostring(bind_err))
  end
  local sockname = srv:getsockname()
  local port = sockname and sockname.port or 0
  ---@type uv.uv_tcp_t[]
  local peers = {}

  local listen_ok, listen_err = srv:listen(16, function(conn_err)
    if conn_err then
      return
    end
    local peer = vim.uv.new_tcp()
    if not peer then
      return
    end
    if not srv:accept(peer) then
      peer:close()
      return
    end
    peers[#peers + 1] = peer
    on_conn(peer)
  end)
  if not listen_ok then
    srv:close()
    error('failed to listen mock tcp server: ' .. tostring(listen_err))
  end

  local mock = {
    port = port,
    close = function()
      for _, peer in ipairs(peers) do
        if not peer:is_closing() then
          peer:read_stop()
          peer:close()
        end
      end
      if not srv:is_closing() then
        srv:close()
      end
    end,
  }
  active_mock_servers[#active_mock_servers + 1] = mock
  return mock
end

---@param on_upgrade fun(sock: uv.uv_tcp_t, raw_req: string)
---@param opts? { extra_headers?: string[], leftover?: string, split_bytes?: boolean }
---@return WtrMockServer
local function start_mock_ws_server(on_upgrade, opts)
  return start_mock_tcp_server(function(sock)
    local acc = ''
    local upgraded = false
    sock:read_start(function(read_err, chunk)
      if read_err or not chunk then
        if not sock:is_closing() then
          sock:read_stop()
          sock:close()
        end
        return
      end
      if upgraded then
        return
      end
      acc = acc .. chunk
      if acc:find('\r\n\r\n', 1, true) then
        upgraded = true
        local key = acc:match('[Ss][Ee][Cc]%-[Ww][Ee][Bb][Ss][Oo][Cc][Kk][Ee][Tt]%-[Kk][Ee][Yy]:%s*([^\r\n]+)')
        if not key then
          sock:close()
          return
        end
        local accept = ws_hashing.compute_accept_key(key)
        local lines = {
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          'Sec-WebSocket-Accept: ' .. accept,
        }
        if opts and opts.extra_headers then
          for _, h in ipairs(opts.extra_headers) do
            lines[#lines + 1] = h
          end
        end
        local resp = table.concat(lines, '\r\n') .. '\r\n\r\n' .. ((opts and opts.leftover) or '')
        if opts and opts.split_bytes then
          local function write_idx(i)
            if i > #resp or sock:is_closing() then
              if not sock:is_closing() then
                on_upgrade(sock, acc)
              end
              return
            end
            sock:write(resp:sub(i, i), function()
              write_idx(i + 1)
            end)
          end
          write_idx(1)
        else
          sock:write(resp, function(write_err)
            if not write_err and not sock:is_closing() then
              on_upgrade(sock, acc)
            end
          end)
        end
      end
    end)
  end)
end

---@return integer
local function get_unused_port()
  local srv = vim.uv.new_tcp()
  if not srv then
    error('failed to create temp tcp server')
  end
  local bind_ok = srv:bind('127.0.0.1', 0)
  if not bind_ok then
    srv:close()
    error('failed to bind temp tcp server')
  end
  local info = srv:getsockname()
  local port = info and info.port or 0
  srv:close()
  vim.wait(200, function()
    return srv:is_closing()
  end, 5)
  return port
end

---@param sock uv.uv_tcp_t
---@param on_frame fun(frame: WtrWsFrame)
local function read_masked_frames(sock, on_frame)
  local rx = buffer.new(4096)
  sock:read_start(function(read_err, chunk)
    if read_err or not chunk then
      rx:free()
      if not sock:is_closing() then
        sock:read_stop()
        sock:close()
      end
      return
    end
    rx:put(chunk)
    while true do
      local frame, err_code = ws_frame.decode_frame_buffer(rx, true)
      if err_code then
        rx:free()
        if not sock:is_closing() then
          sock:read_stop()
          sock:close()
        end
        return
      end
      if not frame then
        break
      end
      on_frame(frame)
    end
    if #rx == 0 then
      rx:reset()
    end
  end)
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      ws_client.close()
      for _, srv in ipairs(active_mock_servers) do
        srv.close()
      end
      active_mock_servers = {}
      ws_server.stop()
      vim.wait(50, function()
        return false
      end, 10)
    end,
  },
})

T['starts in closed state before first connect'] = function()
  eq(initial_is_open, false)
  eq(initial_state, 'closed')
  eq(initial_send_ok, false)
  eq(initial_send_err ~= nil, true)
end

T['exports constants and normalizes bind hosts and Host headers'] = function()
  eq(ws_client.is_open(), false)
  eq(ws_client.get_state(), 'closed')
  eq(ws_client.MAX_HTTP_HEADER_BYTES, 8192)
  eq(ws_client.MAX_WRITE_QUEUE_BYTES, 8 * 1024 * 1024)

  eq(ws_client.normalize_connect_host('0.0.0.0'), '127.0.0.1')
  eq(ws_client.normalize_connect_host('::'), '::1')
  eq(ws_client.normalize_connect_host('[::]'), '::1')
  eq(ws_client.normalize_connect_host('localhost'), '127.0.0.1')
  eq(ws_client.normalize_connect_host('LOCALHOST'), '127.0.0.1')
  eq(ws_client.normalize_connect_host('LocalHost'), '127.0.0.1')
  eq(ws_client.normalize_connect_host('[::1]'), '::1')
  eq(ws_client.normalize_connect_host('[2001:db8::1]'), '2001:db8::1')
  eq(ws_client.normalize_connect_host('127.0.0.1'), '127.0.0.1')
  eq(ws_client.normalize_connect_host('192.168.1.42'), '192.168.1.42')

  eq(ws_client.format_host_header('127.0.0.1', 38378), '127.0.0.1:38378')
  eq(ws_client.format_host_header('::1', 38378), '[::1]:38378')
  eq(ws_client.format_host_header('[::1]', 38378), '[::1]:38378')
end

T['parse_handshake_response parses valid HTTP/1.1 responses and rejects malformed heads'] = function()
  local raw = table.concat({
    'HTTP/1.1 101 Switching Protocols',
    'Upgrade: websocket',
    'Connection: keep-alive',
    'Connection: Upgrade',
    'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
    '',
    '',
  }, '\r\n')
  local resp = ws_client.parse_handshake_response(raw)
  eq(resp ~= nil, true)
  ---@cast resp WtrWsClientHandshakeResponse
  eq(resp.version, 'HTTP/1.1')
  eq(resp.status_code, 101)
  eq(resp.headers['upgrade'], 'websocket')
  eq(resp.headers['connection'], 'keep-alive, Upgrade')
  eq(resp.headers['sec-websocket-accept'], 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=')

  -- Status line without reason phrase
  local no_reason = ws_client.parse_handshake_response('HTTP/1.1 101\r\nUpgrade: websocket\r\n\r\n')
  eq(no_reason ~= nil, true)
  ---@cast no_reason WtrWsClientHandshakeResponse
  eq(no_reason.status_code, 101)

  -- Malformed inputs
  eq(ws_client.parse_handshake_response('HTTP/1.1 101 Switching Protocols\r\n'), nil)
  eq(ws_client.parse_handshake_response('HTTP/1.1 1010 Bad\r\n\r\n'), nil)
  eq(ws_client.parse_handshake_response('HTTP/1.1 101\r\nBad Header: x\r\n\r\n'), nil)
  eq(ws_client.parse_handshake_response('HTTP/1.1 101\r\nX-Nul: a\0b\r\n\r\n'), nil)
  eq(ws_client.parse_handshake_response('HTTP/1.1 101\r\nX-Ctrl: a\1b\r\n\r\n'), nil)
end

T['validate_handshake_response enforces RFC 6455 headers and rejects unsolicited extensions/protocol'] = function()
  local expected = 's3pPLMBiTxaQ9kYGzzhZRbK+xOo='
  local function make_resp(overrides)
    local headers = {
      ['upgrade'] = 'websocket',
      ['connection'] = 'keep-alive, Upgrade',
      ['sec-websocket-accept'] = expected,
    }
    if overrides and overrides.headers then
      for k, v in pairs(overrides.headers) do
        headers[k] = v == false and nil or v
      end
    end
    return {
      version = (overrides and overrides.version) or 'HTTP/1.1',
      status_code = (overrides and overrides.status_code) or 101,
      headers = headers,
    }
  end

  local ok, err = ws_client.validate_handshake_response(make_resp(), expected)
  eq(ok, true)
  eq(err, nil)

  local ok_ver = ws_client.validate_handshake_response(make_resp({ version = 'HTTP/1.0' }), expected)
  eq(ok_ver, false)

  local ok_status = ws_client.validate_handshake_response(make_resp({ status_code = 403 }), expected)
  eq(ok_status, false)

  local ok_upg = ws_client.validate_handshake_response(make_resp({ headers = { ['upgrade'] = 'h2c' } }), expected)
  eq(ok_upg, false)

  local ok_conn = ws_client.validate_handshake_response(make_resp({ headers = { ['connection'] = 'close' } }), expected)
  eq(ok_conn, false)

  local ok_acc = ws_client.validate_handshake_response(make_resp({ headers = { ['sec-websocket-accept'] = 'wrong=' } }), expected)
  eq(ok_acc, false)

  local ok_ext = ws_client.validate_handshake_response(make_resp({ headers = { ['sec-websocket-extensions'] = 'permessage-deflate' } }), expected)
  eq(ok_ext, false)

  local ok_ext_empty = ws_client.validate_handshake_response(make_resp({ headers = { ['sec-websocket-extensions'] = '' } }), expected)
  eq(ok_ext_empty, false)

  local ok_proto = ws_client.validate_handshake_response(make_resp({ headers = { ['sec-websocket-protocol'] = 'chat' } }), expected)
  eq(ok_proto, false)

  local ok_proto_empty = ws_client.validate_handshake_response(make_resp({ headers = { ['sec-websocket-protocol'] = '' } }), expected)
  eq(ok_proto_empty, false)
end

T['connects to live ws_server, echoes binary and >64 KiB scatter-gather frames without vim.notify'] = function()
  local notifications = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    notifications[#notifications + 1] = msg
  end

  local ok, run_err = pcall(function()
    local port, start_err = ws_server.start({
      host = '127.0.0.1',
      port = 0,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    eq(start_err, nil)
    ---@cast port integer

    local opened = false
    ---@type string[]
    local messages = {}
    ---@type string[]
    local errors = {}
    local closed = false

    -- Pass host = '0.0.0.0' to verify bind-to-connect normalization hits 127.0.0.1.
    ws_client.connect({
      host = '0.0.0.0',
      port = port,
      on_open = function()
        opened = true
      end,
      on_message = function(payload)
        messages[#messages + 1] = payload
      end,
      on_error = function(err_msg)
        errors[#errors + 1] = err_msg
      end,
      on_close = function()
        closed = true
      end,
    })

    -- send_binary before open fails cleanly
    local pre_ok, pre_err = ws_client.send_binary('early')
    eq(pre_ok, false)
    eq(pre_err ~= nil, true)

    vim.wait(1000, function()
      return opened
    end, 10)
    eq(opened, true)
    eq(ws_client.is_open(), true)
    eq(ws_client.get_state(), 'open')

    -- Small binary echo request (0xFC -> 0xFD)
    local sent_small, err_small = ws_client.send_binary(string.char(0xFC) .. 'hello\0world')
    eq(sent_small, true)
    eq(err_small, nil)

    vim.wait(1000, function()
      return #messages >= 1
    end, 10)
    eq(messages[1], string.char(0xFD) .. 'hello\0world')

    -- Large >64 KiB scatter-gather frame
    local big_body = string.rep('0123456789abcdef', 5000)
    eq(#big_body, 80000)
    local sent_big, err_big = ws_client.send_binary({ string.char(0xFC), big_body })
    eq(sent_big, true)
    eq(err_big, nil)

    vim.wait(2000, function()
      return #messages >= 2
    end, 10)
    eq(messages[2], string.char(0xFD) .. big_body)

    -- Oversized frame (> MAX_FRAME_BYTES) rejected cleanly without closing connection
    local oversized_ok, oversized_err = ws_client.send_binary({ string.rep('a', ws_frame.MAX_FRAME_BYTES + 1) })
    eq(oversized_ok, false)
    eq(oversized_err ~= nil, true)
    eq(ws_client.is_open(), true)

    eq(#errors, 0)
    eq(closed, false)
    eq(#notifications, 0)
  end)

  vim.notify = orig_notify
  if not ok then
    error(run_err)
  end
end

T['sends no Origin header, handles split handshake response, and drains pipelined leftover frames'] = function()
  local captured_req = ''
  local leftover_payload = '\0pipe\xffline'
  local leftover_frame = ws_frame.encode_frame(OPCODE.BINARY, leftover_payload)

  local srv = start_mock_ws_server(function(_sock, raw_req)
    captured_req = raw_req
  end, {
    leftover = leftover_frame,
    split_bytes = true,
  })

  ---@type string[]
  local events = {}
  local received = ''
  ws_client.connect({
    host = '127.0.0.1',
    port = srv.port,
    on_open = function()
      events[#events + 1] = 'open'
    end,
    on_message = function(payload)
      events[#events + 1] = 'message'
      received = payload
    end,
  })

  vim.wait(1000, function()
    return #events >= 2
  end, 10)
  eq(events, { 'open', 'message' })
  eq(received, leftover_payload)
  eq(captured_req:lower():find('\r\norigin:', 1, true), nil)
  eq(captured_req:find('Host: 127.0.0.1:' .. tostring(srv.port), 1, true) ~= nil, true)
end

T['rejects oversized >8192B handshake headers and unsolicited extension/protocol headers'] = function()
  local cases = {
    {
      name = 'oversized',
      extra_headers = { 'X-Pad: ' .. string.rep('a', 9000) },
      needle = 'MAX_HTTP_HEADER_BYTES',
    },
    {
      name = 'extensions',
      extra_headers = { 'Sec-WebSocket-Extensions: permessage-deflate' },
      needle = 'Sec-WebSocket-Extensions',
    },
    {
      name = 'protocol',
      extra_headers = { 'Sec-WebSocket-Protocol: sub' },
      needle = 'Sec-WebSocket-Protocol',
    },
  }

  for _, tc in ipairs(cases) do
    local srv = start_mock_ws_server(function() end, {
      extra_headers = tc.extra_headers,
    })
    local opened = false
    ---@type string?
    local got_err = nil
    local closed = false

    ws_client.connect({
      host = '127.0.0.1',
      port = srv.port,
      on_open = function()
        opened = true
      end,
      on_error = function(err_msg)
        got_err = err_msg
      end,
      on_close = function()
        closed = true
      end,
    })

    vim.wait(1000, function()
      return closed
    end, 10)
    eq(opened, false)
    eq(closed, true)
    eq(ws_client.get_state(), 'closed')
    eq(got_err ~= nil and got_err:find(tc.needle, 1, true) ~= nil, true)
  end
end

T['delivers [BinaryFrame][CloseFrame 1000] in FIFO order and echoes masked Close 1000'] = function()
  ---@type integer?
  local server_got_close_code = nil
  local server_got_masked = false
  local srv = start_mock_ws_server(function(sock)
    read_masked_frames(sock, function(frame)
      if frame.opcode == OPCODE.CLOSE then
        server_got_masked = frame.masked
        local code = ws_frame.parse_close_payload(frame.payload)
        server_got_close_code = code
      end
    end)
    sock:write(ws_frame.encode_frame(OPCODE.BINARY, 'final-msg') .. ws_frame.encode_close_frame(1000, 'bye'))
  end)

  ---@type string[]
  local events = {}
  ---@type integer?
  local close_code = nil

  ws_client.connect({
    host = '127.0.0.1',
    port = srv.port,
    on_open = function()
      events[#events + 1] = 'open'
    end,
    on_message = function(payload)
      events[#events + 1] = 'msg:' .. payload
    end,
    on_close = function(code)
      close_code = code
      events[#events + 1] = 'close:' .. tostring(code)
    end,
  })

  vim.wait(1000, function()
    return close_code ~= nil and server_got_close_code ~= nil
  end, 10)
  eq(events, { 'open', 'msg:final-msg', 'close:1000' })
  eq(close_code, 1000)
  eq(server_got_masked, true)
  eq(server_got_close_code, 1000)
end

T['auto-replies to server PING with masked PONG carrying the same payload'] = function()
  ---@type WtrWsFrame?
  local pong_frame = nil
  local srv = start_mock_ws_server(function(sock)
    read_masked_frames(sock, function(frame)
      if frame.opcode == OPCODE.PONG then
        pong_frame = frame
      end
    end)
    sock:write(ws_frame.encode_frame(OPCODE.PING, 'hb-123'))
  end)

  ws_client.connect({
    host = '127.0.0.1',
    port = srv.port,
  })

  vim.wait(1000, function()
    return pong_frame ~= nil
  end, 10)
  eq(pong_frame ~= nil, true)
  ---@cast pong_frame WtrWsFrame
  eq(pong_frame.opcode, OPCODE.PONG)
  eq(pong_frame.masked, true)
  eq(pong_frame.payload, 'hb-123')
end

T['rejects masked server frame with masked Close 1002 and text frame with masked Close 1003'] = function()
  local cases = {
    {
      name = 'masked',
      bad_frame = assert(ws_frame.encode_masked_frame(OPCODE.BINARY, 'bad', '1234')),
      expected_code = 1002,
    },
    {
      name = 'text',
      bad_frame = ws_frame.encode_frame(OPCODE.TEXT, 'hello'),
      expected_code = 1003,
    },
  }

  for _, tc in ipairs(cases) do
    ---@type integer?
    local server_close_code = nil
    local server_close_masked = false

    local srv = start_mock_ws_server(function(sock)
      read_masked_frames(sock, function(frame)
        if frame.opcode == OPCODE.CLOSE then
          server_close_masked = frame.masked
          server_close_code = ws_frame.parse_close_payload(frame.payload)
        end
      end)
      sock:write(tc.bad_frame)
    end)

    ---@type string[]
    local events = {}
    ---@type integer?
    local client_close_code = nil

    ws_client.connect({
      host = '127.0.0.1',
      port = srv.port,
      on_error = function()
        events[#events + 1] = 'error'
      end,
      on_close = function(code)
        client_close_code = code
        events[#events + 1] = 'close'
      end,
    })

    vim.wait(1000, function()
      return client_close_code ~= nil and server_close_code ~= nil
    end, 10)
    eq(events, { 'error', 'close' })
    eq(client_close_code, tc.expected_code)
    eq(server_close_masked, true)
    eq(server_close_code, tc.expected_code)
  end
end

T['times out handshake against silent TCP listener'] = function()
  local srv = start_mock_tcp_server(function()
    -- Accept and stay silent.
  end)

  ---@type string?
  local got_err = nil
  local closed = false

  ws_client.connect({
    host = '127.0.0.1',
    port = srv.port,
    handshake_timeout_ms = 60,
    on_error = function(err_msg)
      got_err = err_msg
    end,
    on_close = function()
      closed = true
    end,
  })

  vim.wait(1000, function()
    return closed
  end, 10)
  eq(closed, true)
  eq(ws_client.get_state(), 'closed')
  eq(got_err ~= nil and got_err:find('timed out', 1, true) ~= nil, true)
end

T['reports on_error then on_close on connection refused and invalid host pcall failure'] = function()
  -- Connection refused
  local unused_port = get_unused_port()
  ---@type string[]
  local refused_events = {}
  ws_client.connect({
    host = '127.0.0.1',
    port = unused_port,
    on_error = function()
      refused_events[#refused_events + 1] = 'error'
    end,
    on_close = function()
      refused_events[#refused_events + 1] = 'close'
    end,
  })

  vim.wait(1000, function()
    return #refused_events >= 2
  end, 10)
  eq(refused_events, { 'error', 'close' })
  eq(ws_client.get_state(), 'closed')

  -- Invalid host (pcall-wrapped tcp:connect)
  ---@type string[]
  local invalid_events = {}
  local ok = pcall(ws_client.connect, {
    host = 'not-an-ip-address',
    port = 12345,
    on_error = function()
      invalid_events[#invalid_events + 1] = 'error'
    end,
    on_close = function()
      invalid_events[#invalid_events + 1] = 'close'
    end,
  })
  eq(ok, true)

  vim.wait(1000, function()
    return #invalid_events >= 2
  end, 10)
  eq(invalid_events, { 'error', 'close' })
  eq(ws_client.get_state(), 'closed')
end

T['disconnect() suppresses stale scheduled on_message callbacks while still firing on_close'] = function()
  local srv = start_mock_ws_server(function(sock)
    read_masked_frames(sock, function(frame)
      if frame.opcode == OPCODE.CLOSE then
        sock:write(ws_frame.encode_close_frame(1000))
      end
    end)
  end, {
    leftover = ws_frame.encode_frame(OPCODE.BINARY, 'stale-msg'),
  })

  local opened = false
  local msg_count = 0
  ---@type integer?
  local close_code = nil
  local closed = false

  -- The leftover binary frame is queued immediately after on_open in the same FIFO drain.
  -- Calling disconnect() inside on_open must suppress that already-scheduled on_message
  -- while still allowing on_close(1000) to fire.
  ws_client.connect({
    host = '127.0.0.1',
    port = srv.port,
    on_open = function()
      opened = true
      ws_client.disconnect(1000)
    end,
    on_message = function()
      msg_count = msg_count + 1
    end,
    on_close = function(code)
      close_code = code
      closed = true
    end,
  })

  vim.wait(1000, function()
    return closed
  end, 10)
  eq(opened, true)
  eq(closed, true)
  eq(close_code, 1000)
  eq(msg_count, 0)
  eq(ws_client.get_state(), 'closed')
end

T['close() aborts immediately mid-connect, mid-handshake, and mid-closing'] = function()
  -- 1. Mid-connect
  local unused_port = get_unused_port()
  local c1_events = 0
  ws_client.connect({
    host = '127.0.0.1',
    port = unused_port,
    on_open = function()
      c1_events = c1_events + 1
    end,
    on_error = function()
      c1_events = c1_events + 1
    end,
    on_close = function()
      c1_events = c1_events + 1
    end,
  })
  ws_client.close()
  ws_client.close()
  eq(ws_client.get_state(), 'closed')

  -- 2. Mid-handshake (silent server)
  local hs_connected = false
  local hs_srv = start_mock_tcp_server(function()
    hs_connected = true
  end)
  local c2_events = 0
  ws_client.connect({
    host = '127.0.0.1',
    port = hs_srv.port,
    handshake_timeout_ms = 500,
    on_open = function()
      c2_events = c2_events + 1
    end,
    on_error = function()
      c2_events = c2_events + 1
    end,
    on_close = function()
      c2_events = c2_events + 1
    end,
  })
  vim.wait(1000, function()
    return hs_connected and ws_client.get_state() == 'handshaking'
  end, 5)
  eq(ws_client.get_state(), 'handshaking')
  ws_client.close()
  eq(ws_client.get_state(), 'closed')

  -- 3. Mid-closing (server never echoes Close; close() must cancel close_timer immediately)
  local cl_srv = start_mock_ws_server(function()
    -- Never reply to Close frame.
  end)
  local c3_opened = false
  local c3_close_count = 0
  ws_client.connect({
    host = '127.0.0.1',
    port = cl_srv.port,
    close_timeout_ms = 5000,
    on_open = function()
      c3_opened = true
    end,
    on_close = function()
      c3_close_count = c3_close_count + 1
    end,
  })
  vim.wait(1000, function()
    return c3_opened
  end, 10)
  eq(c3_opened, true)
  ws_client.disconnect(1000)
  eq(ws_client.get_state(), 'closing')
  ws_client.close()
  ws_client.close()
  eq(ws_client.get_state(), 'closed')

  vim.wait(120, function()
    return false
  end, 10)
  eq(c1_events, 0)
  eq(c2_events, 0)
  eq(c3_close_count, 0)
end

T['connect() supersedes an active session without delivering stale callbacks'] = function()
  ---@type uv.uv_tcp_t?
  local srv1_sock = nil
  local srv1 = start_mock_ws_server(function(sock)
    srv1_sock = sock
  end)
  local srv2 = start_mock_ws_server(function(sock)
    sock:write(ws_frame.encode_frame(OPCODE.BINARY, 'from-s2'))
  end)

  local s1_opened = false
  local s1_stale_events = 0
  ws_client.connect({
    host = '127.0.0.1',
    port = srv1.port,
    on_open = function()
      s1_opened = true
    end,
    on_message = function()
      s1_stale_events = s1_stale_events + 1
    end,
    on_error = function()
      s1_stale_events = s1_stale_events + 1
    end,
    on_close = function()
      s1_stale_events = s1_stale_events + 1
    end,
  })

  vim.wait(1000, function()
    return s1_opened and srv1_sock ~= nil
  end, 10)
  eq(s1_opened, true)
  eq(ws_client.is_open(), true)

  local s2_opened = false
  ---@type string[]
  local s2_messages = {}
  ---@type string[]
  local s2_errors = {}
  local s2_closed = false

  ws_client.connect({
    host = '127.0.0.1',
    port = srv2.port,
    on_open = function()
      s2_opened = true
    end,
    on_message = function(payload)
      s2_messages[#s2_messages + 1] = payload
    end,
    on_error = function(err_msg)
      s2_errors[#s2_errors + 1] = err_msg
    end,
    on_close = function()
      s2_closed = true
    end,
  })

  -- Attempt to trigger late callbacks on the superseded peer socket.
  if srv1_sock and not srv1_sock:is_closing() then
    srv1_sock:write(ws_frame.encode_frame(OPCODE.BINARY, 'stale-from-s1') .. ws_frame.encode_close_frame(1000))
  end

  vim.wait(1000, function()
    return s2_opened and #s2_messages >= 1
  end, 10)
  vim.wait(80, function()
    return false
  end, 10)

  eq(s1_stale_events, 0)
  eq(s2_opened, true)
  eq(s2_messages, { 'from-s2' })
  eq(#s2_errors, 0)
  eq(s2_closed, false)
  eq(ws_client.is_open(), true)
  eq(ws_client.get_state(), 'open')
end

T['supports synchronous re-entrant connect() inside on_close'] = function()
  local srv1 = start_mock_ws_server(function(sock)
    sock:write(ws_frame.encode_close_frame(1000, 'bye'))
  end)
  local srv2 = start_mock_ws_server(function(sock)
    sock:write(ws_frame.encode_frame(OPCODE.BINARY, 'reconnected'))
  end)

  local s1_close_count = 0
  ---@type integer?
  local s1_close_code = nil
  local s2_opened = false
  ---@type string[]
  local s2_messages = {}
  ---@type string[]
  local s2_errors = {}
  local s2_closed = false

  ws_client.connect({
    host = '127.0.0.1',
    port = srv1.port,
    on_close = function(code)
      s1_close_count = s1_close_count + 1
      s1_close_code = code
      eq(ws_client.is_open(), false)
      eq(ws_client.get_state(), 'closed')
      ws_client.connect({
        host = '127.0.0.1',
        port = srv2.port,
        on_open = function()
          s2_opened = true
        end,
        on_message = function(payload)
          s2_messages[#s2_messages + 1] = payload
        end,
        on_error = function(err_msg)
          s2_errors[#s2_errors + 1] = err_msg
        end,
        on_close = function()
          s2_closed = true
        end,
      })
    end,
  })

  vim.wait(1000, function()
    return s2_opened and #s2_messages >= 1
  end, 10)
  vim.wait(50, function()
    return false
  end, 10)

  eq(s1_close_count, 1)
  eq(s1_close_code, 1000)
  eq(s2_opened, true)
  eq(s2_messages, { 'reconnected' })
  eq(#s2_errors, 0)
  eq(s2_closed, false)
  eq(ws_client.is_open(), true)
  eq(ws_client.get_state(), 'open')
end

return T
