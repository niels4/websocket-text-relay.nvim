local bit = require('bit')
local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

local API_ECHO_REQUEST = string.char(0xFC)
local API_ECHO_RESPONSE = string.char(0xFD)

---@type (fun())[]
local active_closers = {}

local child_stopped = false

---Track a socket closer so `post_case` and `post_once` never leak handles.
---@param closer fun()
local function track_closer(closer)
  active_closers[#active_closers + 1] = closer
end

local function close_all_sockets()
  for i = #active_closers, 1, -1 do
    local closer = active_closers[i]
    active_closers[i] = nil
    pcall(closer)
  end
end

local function stop_child_if_running()
  if not child_stopped then
    child_stopped = true
    pcall(function()
      child.cmd('WtrDisable')
    end)
    pcall(child.stop)
  end
end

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

---@class ThreadTestWsClient
---@field send fun(opcode: integer, payload: string, fin?: boolean)
---@field recv_frame fun(timeout_ms?: integer): WtrWsFrame?
---@field echo fun(tag?: string, timeout_ms?: integer)
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()
---@field handshake_response string

---Connect a test WebSocket client to `127.0.0.1:<port>` and complete the RFC 6455 upgrade.
---@param target_port integer
---@return ThreadTestWsClient
local function connect_ws(target_port)
  local tcp = assert(vim.uv.new_tcp(), 'failed to create client tcp handle')
  local raw_buf = ''
  local upgraded = false
  local closed = false
  local handshake_response = ''

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(target_port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
    '',
    '',
  }, '\r\n')

  local function close_client()
    closed = true
    if not tcp:is_closing() then
      tcp:read_stop()
      tcp:close()
    end
  end
  track_closer(close_client)

  tcp:connect('127.0.0.1', target_port, function(connect_err)
    if connect_err then
      close_client()
      return
    end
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
  end, 5)
  if not ok or not upgraded then
    close_client()
    error('WebSocket upgrade did not complete on port ' .. tostring(target_port))
  end

  local function send(opcode, payload, fin)
    tcp:write(encode_client_frame(opcode, payload, fin))
  end

  local function recv_frame(timeout_ms)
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
    end, 5)
    return decoded
  end

  return {
    handshake_response = handshake_response,
    send = send,
    recv_frame = recv_frame,
    echo = function(tag, timeout_ms)
      local body = tag or 'echo-check'
      send(0x2, API_ECHO_REQUEST .. body)
      local frame = recv_frame(timeout_ms or 2000)
      eq(frame ~= nil, true)
      ---@cast frame WtrWsFrame
      eq(frame.opcode, 0x2)
      eq(frame.payload, API_ECHO_RESPONSE .. body)
    end,
    wait_closed = function(timeout_ms)
      return vim.wait(timeout_ms or 2000, function()
        return closed
      end, 5)
    end,
    close = close_client,
  }
end

---@class ThreadTestRawClient
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()

---Connect a raw TCP client to `127.0.0.1:<port>` without sending an HTTP upgrade request.
---Leaves the server's 5000 ms handshake timer running until disconnect or shutdown.
---@param target_port integer
---@return ThreadTestRawClient
local function connect_idle_tcp(target_port)
  local tcp = assert(vim.uv.new_tcp(), 'failed to create idle tcp handle')
  local connected = false
  local closed = false

  local function close_client()
    closed = true
    if not tcp:is_closing() then
      tcp:read_stop()
      tcp:close()
    end
  end
  track_closer(close_client)

  tcp:connect('127.0.0.1', target_port, function(connect_err)
    if connect_err then
      close_client()
      return
    end
    connected = true
    tcp:read_start(function(read_err, chunk)
      if read_err or not chunk then
        closed = true
        if not tcp:is_closing() then
          tcp:close()
        end
      end
    end)
  end)

  local ok = vim.wait(2000, function()
    return connected or closed
  end, 5)
  if not ok or not connected then
    close_client()
    error('idle TCP client failed to connect on port ' .. tostring(target_port))
  end

  return {
    wait_closed = function(timeout_ms)
      return vim.wait(timeout_ms or 2000, function()
        return closed
      end, 5)
    end,
    close = close_client,
  }
end

---Fetch `GET /status` over TCP from `127.0.0.1:<target_port>`.
---@param target_port integer
---@param timeout_ms? integer
---@return { complete: boolean, status_line: string, body: string, decoded: table<string, any>? }
local function get_status(target_port, timeout_ms)
  local raw_req = table.concat({
    'GET /status HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(target_port),
    '',
    '',
  }, '\r\n')

  local client = assert(vim.uv.new_tcp(), 'failed to create status tcp handle')
  local received = ''
  local done = false
  local eof = false

  local function close_client()
    done = true
    if not client:is_closing() then
      client:read_stop()
      client:close()
    end
  end
  track_closer(close_client)

  client:connect('127.0.0.1', target_port, function(connect_err)
    if connect_err then
      close_client()
      return
    end
    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        if not read_err and not chunk then
          eof = true
        end
        close_client()
        return
      end
      received = received .. chunk
    end)
    client:write(raw_req)
  end)

  local waited = vim.wait(timeout_ms or 2000, function()
    return done
  end, 5)
  close_client()

  local status_line = received:match('^([^\r\n]+)') or ''
  local sep = received:find('\r\n\r\n', 1, true)
  local body = sep and received:sub(sep + 4) or ''
  ---@type table<string, any>?
  local decoded = nil
  if body ~= '' then
    local ok, value = pcall(vim.json.decode, body)
    if ok and type(value) == 'table' then
      decoded = value
    end
  end

  return {
    complete = waited and eof,
    status_line = status_line,
    body = body,
    decoded = decoded,
  }
end

---Fetch `GET /status` and assert HTTP 200 plus expected client count.
---@param target_port integer
---@param expected_clients integer
local function assert_status_clients(target_port, expected_clients)
  local res = get_status(target_port)
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 200 OK')
  local decoded = res.decoded
  if decoded == nil or type(decoded.clients) ~= 'table' then
    error('GET /status returned invalid JSON payload: ' .. res.body)
  end
  eq(#decoded.clients, expected_clients)
end

---Read the child Neovim process PID.
---@return integer
local function get_child_pid()
  local pid = child.lua_get([[math.floor(vim.uv.os_getpid())]])
  if type(pid) ~= 'number' or pid <= 0 then
    error('child did not report a positive pid: ' .. tostring(pid))
  end
  return math.floor(pid)
end

---Check whether a decoded `GET /status` clients array contains the host editor client.
---@param clients table<integer, table<string, any>?>
---@param expected_pid integer
---@return boolean
local function has_host_editor_client(clients, expected_pid)
  for i = 1, #clients do
    local c = clients[i]
    if type(c) == 'table' and c.isEditor == true and c.name == 'neovim' and c.pid == expected_pid then
      return true
    end
  end
  return false
end

---Poll `GET /status` until `expected_clients` are connected and the host Neovim editor client is present.
---@param target_port integer
---@param expected_clients integer
---@param expected_pid integer
---@param timeout_ms? integer
local function wait_status_with_editor(target_port, expected_clients, expected_pid, timeout_ms)
  local ok = vim.wait(timeout_ms or 2000, function()
    local res = get_status(target_port)
    local decoded = res.decoded
    if not res.complete or res.status_line ~= 'HTTP/1.1 200 OK' or decoded == nil or type(decoded.clients) ~= 'table' then
      return false
    end
    return #decoded.clients == expected_clients and has_host_editor_client(decoded.clients, expected_pid)
  end, 10)
  eq(ok, true)
end

---Read the currently bound server port from child Neovim.
---@return integer
local function get_child_port()
  local bound = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  if type(bound) ~= 'number' or bound <= 0 then
    error('child server did not report a positive bound port: ' .. tostring(bound))
  end
  return math.floor(bound)
end

---Obtain a freshly freed TCP port via ephemeral `WtrEnable` + `WtrDisable` in child Neovim.
---@return integer
local function obtain_free_port()
  child.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })]])
  child.cmd('WtrEnable')
  local free_port = get_child_port()
  child.cmd('WtrDisable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  return free_port
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child_stopped = false
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
    end,
    post_case = function()
      close_all_sockets()
      stop_child_if_running()
    end,
    post_once = function()
      close_all_sockets()
      stop_child_if_running()
    end,
  },
})

T['serves WebSocket echo and HTTP /status while main thread is blocked'] = function()
  child.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })]])
  child.cmd('WtrEnable')
  local port = get_child_port()
  local child_pid = get_child_pid()

  local ws = connect_ws(port)
  ws.echo('warmup')
  wait_status_with_editor(port, 2, child_pid)

  -- Stall child Neovim's main thread for 600 ms via notification (no return serialization).
  child.lua_notify(
    [[_G._stall_done = false; _G._stall_start_hr = vim.uv.hrtime(); vim.uv.sleep(600); _G._stall_end_hr = vim.uv.hrtime(); _G._stall_done = true]]
  )
  vim.uv.sleep(100)

  local io_start_hr = vim.uv.hrtime()
  ws.echo('during-main-stall', 1000)
  assert_status_clients(port, 2)
  local io_end_hr = vim.uv.hrtime()
  local io_ms = (io_end_hr - io_start_hr) / 1e6

  local rpc_start_hr = vim.uv.hrtime()
  local stall = child.lua_get('{ done = _G._stall_done, start_hr = _G._stall_start_hr, end_hr = _G._stall_end_hr }')
  local rpc_wait_ms = (vim.uv.hrtime() - rpc_start_hr) / 1e6

  ws.close()

  eq(stall.done, true)
  eq(stall.start_hr <= io_start_hr, true)
  eq(io_end_hr <= stall.end_hr, true)
  eq(io_ms < 150, true)
  eq(rpc_wait_ms >= 150, true)
end

T['cleans up and recovers after busy-port and invalid-host startup failures'] = function()
  local busy_result = child.lua_get([[(function()
    local relay_manager = require('websocket-text-relay.editor.relay-manager')
    local server_thread = require('websocket-text-relay.websocket.server-thread')
    local wtr = require('websocket-text-relay.wtr-commands')

    local tcp = assert(vim.uv.new_tcp())
    assert(tcp:bind('127.0.0.1', 0))
    assert(tcp:listen(128, function() end))
    local busy_port = tcp:getsockname().port

    local st_port, st_err, st_err_code = server_thread.start({
      host = '127.0.0.1',
      port = busy_port,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    local st_running = server_thread.is_running()
    local st_get_port = server_thread.get_port()

    require('websocket-text-relay').setup({ host = '127.0.0.1', port = busy_port })
    local cmd_ok, cmd_err = wtr.enable()
    local cmd_running = relay_manager.is_enabled()
    local cmd_is_server = relay_manager.is_server()
    local cmd_get_port = relay_manager.get_port()

    wtr.disable()
    local after_disable_running = relay_manager.is_enabled()
    local after_disable_port = relay_manager.get_port()

    if not tcp:is_closing() then
      tcp:close()
    end

    return {
      busy_port = busy_port,
      st_port = st_port,
      st_err = st_err,
      st_err_code = st_err_code,
      st_running = st_running,
      st_get_port = st_get_port,
      cmd_ok = cmd_ok,
      cmd_err = cmd_err,
      cmd_running = cmd_running,
      cmd_is_server = cmd_is_server,
      cmd_get_port = cmd_get_port,
      after_disable_running = after_disable_running,
      after_disable_port = after_disable_port,
    }
  end)()]])

  eq(busy_result.st_port, nil)
  eq(type(busy_result.st_err) == 'string' and #busy_result.st_err > 0, true)
  eq(busy_result.st_err_code, 'EADDRINUSE')
  eq(busy_result.st_running, false)
  eq(busy_result.st_get_port, nil)
  eq(busy_result.cmd_ok, true)
  eq(busy_result.cmd_err, nil)
  eq(busy_result.cmd_running, true)
  eq(busy_result.cmd_is_server, false)
  eq(busy_result.cmd_get_port, busy_result.busy_port)
  eq(busy_result.after_disable_running, false)
  eq(busy_result.after_disable_port, nil)

  local host_result = child.lua_get([[(function()
    local relay_manager = require('websocket-text-relay.editor.relay-manager')
    local server_thread = require('websocket-text-relay.websocket.server-thread')
    local wtr = require('websocket-text-relay.wtr-commands')

    local st_port, st_err, st_err_code = server_thread.start({
      host = 'not-an-ip-address',
      port = 0,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    })
    local st_running = server_thread.is_running()
    local st_get_port = server_thread.get_port()

    require('websocket-text-relay').setup({ host = 'not-an-ip-address', port = 0 })
    local cmd_ok, cmd_err = wtr.enable()
    local cmd_running = relay_manager.is_enabled()
    local cmd_get_port = relay_manager.get_port()

    return {
      st_port = st_port,
      st_err = st_err,
      st_err_code = st_err_code,
      st_running = st_running,
      st_get_port = st_get_port,
      cmd_ok = cmd_ok,
      cmd_err = cmd_err,
      cmd_running = cmd_running,
      cmd_get_port = cmd_get_port,
    }
  end)()]])

  eq(host_result.st_port, nil)
  eq(type(host_result.st_err) == 'string' and #host_result.st_err > 0, true)
  eq(host_result.st_err_code, nil)
  eq(host_result.st_running, false)
  eq(host_result.st_get_port, nil)
  eq(host_result.cmd_ok, false)
  eq(type(host_result.cmd_err) == 'string' and #host_result.cmd_err > 0, true)
  eq(host_result.cmd_running, false)
  eq(host_result.cmd_get_port, nil)

  -- Recovery: subsequent valid ephemeral start succeeds and serves HTTP /status.
  child.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })]])
  child.cmd('WtrEnable')
  local recovered_port = get_child_port()
  local child_pid = get_child_pid()
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
  wait_status_with_editor(recovered_port, 1, child_pid)
end

T['rebinds exact same port across repeated WtrEnable, WtrDisable, and WtrReload cycles'] = function()
  local specific_port = obtain_free_port()
  local child_pid = get_child_pid()
  child.lua(string.format([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = %d })]], specific_port))

  for cycle = 1, 5 do
    child.cmd('WtrEnable')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
    eq(get_child_port(), specific_port)
    wait_status_with_editor(specific_port, 1, child_pid)

    local ws = connect_ws(specific_port)
    ws.echo('enable-cycle-' .. tostring(cycle))
    ws.close()

    child.cmd('WtrDisable')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  end

  child.cmd('WtrEnable')
  eq(get_child_port(), specific_port)
  wait_status_with_editor(specific_port, 1, child_pid)

  for cycle = 1, 3 do
    if cycle == 2 then
      -- Reload while an active WebSocket client is connected.
      local active_ws = connect_ws(specific_port)
      active_ws.echo('before-reload-' .. tostring(cycle))
      wait_status_with_editor(specific_port, 2, child_pid)

      child.cmd('WtrReload')
      eq(active_ws.wait_closed(1000), true)
      active_ws.close()
    else
      child.cmd('WtrReload')
    end

    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
    eq(get_child_port(), specific_port)
    wait_status_with_editor(specific_port, 1, child_pid)

    local ws = connect_ws(specific_port)
    ws.echo('reload-cycle-' .. tostring(cycle))
    ws.close()
  end

  child.cmd('WtrDisable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
end

T['tears down active WS and mid-handshake TCP clients quickly on WtrDisable'] = function()
  child.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })]])
  child.cmd('WtrEnable')
  local port = get_child_port()
  local child_pid = get_child_pid()

  local ws = connect_ws(port)
  ws.echo('before-disable')
  local idle = connect_idle_tcp(port)

  wait_status_with_editor(port, 2, child_pid)

  local t0 = vim.uv.hrtime()
  child.cmd('WtrDisable')
  local disable_ms = (vim.uv.hrtime() - t0) / 1e6

  eq(disable_ms < 500, true)
  eq(ws.wait_closed(1000), true)
  eq(idle.wait_closed(1000), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)

  ws.close()
  idle.close()
end

T['exits cleanly on VimLeavePre / child.stop() with active WS and idle TCP clients'] = function()
  child.lua([[require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })]])
  child.cmd('WtrEnable')
  local port = get_child_port()
  local child_pid = get_child_pid()

  local ws = connect_ws(port)
  ws.echo('before-exit')
  local idle = connect_idle_tcp(port)

  wait_status_with_editor(port, 2, child_pid)

  local t0 = vim.uv.hrtime()
  child.stop()
  child_stopped = true
  local stop_ms = (vim.uv.hrtime() - t0) / 1e6

  eq(stop_ms < 1000, true)
  eq(ws.wait_closed(1000), true)
  eq(idle.wait_closed(1000), true)

  ws.close()
  idle.close()
end

T['enforces server-thread idempotency, guards, and start(opts, 0) port-release recovery'] = function()
  local result = child.lua_get([[(function()
    local server_thread = require('websocket-text-relay.websocket.server-thread')

    local base_opts = {
      host = '127.0.0.1',
      port = 0,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    }

    -- stop() when idle is a no-op.
    server_thread.stop()
    local idle_running = server_thread.is_running()
    local idle_port = server_thread.get_port()

    -- Double start() returns original port without rebinding; double stop() is a no-op.
    local p1, e1 = server_thread.start(base_opts)
    local p2, e2 = server_thread.start(base_opts)
    server_thread.stop()
    server_thread.stop()
    local after_double_stop_running = server_thread.is_running()
    local after_double_stop_port = server_thread.get_port()

    -- Invalid start_timeout_ms returns (nil, err) and leaves controller idle.
    local bad_p, bad_err = server_thread.start(base_opts, -1)
    local after_bad_running = server_thread.is_running()
    local after_bad_port = server_thread.get_port()

    -- Queued vim.schedule calling start() during start() does not spawn a second server.
    _G._sched_done = false
    _G._sched_port = nil
    _G._sched_err = nil
    vim.schedule(function()
      local sp, se = server_thread.start(base_opts)
      _G._sched_port = sp
      _G._sched_err = se
      _G._sched_done = true
    end)
    local sp1, se1 = server_thread.start(base_opts)
    local sched_waited = vim.wait(1000, function()
      return _G._sched_done
    end, 5)
    local sched_port = _G._sched_port
    local sched_err = _G._sched_err
    local during_sched_running = server_thread.is_running()
    local during_sched_port = server_thread.get_port()
    server_thread.stop()
    local after_sched_stop_running = server_thread.is_running()
    local after_sched_stop_port = server_thread.get_port()

    -- Obtain a known-free specific_port via ephemeral start + stop.
    local free_port, free_err = server_thread.start(base_opts)
    if free_port == nil then
      error('failed to obtain free port: ' .. tostring(free_err))
    end
    server_thread.stop()

    local specific_opts = {
      host = '127.0.0.1',
      port = free_port,
      updates_per_second = 30,
      allow_network_access = false,
      allowed_hosts = {},
    }

    -- start(opts, 0): either fast-starts on free_port or times out cleanly releasing state.
    local p0, err0 = server_thread.start(specific_opts, 0)
    local p0_running_after = nil
    local p0_port_after = nil
    if p0 ~= nil then
      server_thread.stop()
    else
      p0_running_after = server_thread.is_running()
      p0_port_after = server_thread.get_port()
    end

    -- Subsequent start on the exact same specific_port proves worker was joined and released it.
    local rebound_port, rebound_err = server_thread.start(specific_opts)
    local rebound_running = server_thread.is_running()
    local rebound_get_port = server_thread.get_port()

    return {
      idle_running = idle_running,
      idle_port = idle_port,
      p1 = p1,
      e1 = e1,
      p2 = p2,
      e2 = e2,
      after_double_stop_running = after_double_stop_running,
      after_double_stop_port = after_double_stop_port,
      bad_p = bad_p,
      bad_err = bad_err,
      after_bad_running = after_bad_running,
      after_bad_port = after_bad_port,
      sp1 = sp1,
      se1 = se1,
      sched_waited = sched_waited,
      sched_port = sched_port,
      sched_err = sched_err,
      during_sched_running = during_sched_running,
      during_sched_port = during_sched_port,
      after_sched_stop_running = after_sched_stop_running,
      after_sched_stop_port = after_sched_stop_port,
      free_port = free_port,
      p0 = p0,
      err0 = err0,
      p0_running_after = p0_running_after,
      p0_port_after = p0_port_after,
      rebound_port = rebound_port,
      rebound_err = rebound_err,
      rebound_running = rebound_running,
      rebound_get_port = rebound_get_port,
    }
  end)()]])

  eq(result.idle_running, false)
  eq(result.idle_port, nil)

  eq(result.e1, nil)
  eq(type(result.p1) == 'number' and result.p1 > 0, true)
  eq(result.e2, nil)
  eq(result.p2, result.p1)
  eq(result.after_double_stop_running, false)
  eq(result.after_double_stop_port, nil)

  eq(result.bad_p, nil)
  eq(type(result.bad_err) == 'string' and #result.bad_err > 0, true)
  eq(result.after_bad_running, false)
  eq(result.after_bad_port, nil)

  eq(result.se1, nil)
  eq(type(result.sp1) == 'number' and result.sp1 > 0, true)
  eq(result.sched_waited, true)
  local sched_safe = result.sched_port == result.sp1 or (result.sched_port == nil and type(result.sched_err) == 'string' and #result.sched_err > 0)
  eq(sched_safe, true)
  eq(result.during_sched_running, true)
  eq(result.during_sched_port, result.sp1)
  eq(result.after_sched_stop_running, false)
  eq(result.after_sched_stop_port, nil)

  if result.p0 ~= nil then
    eq(result.p0, result.free_port)
  else
    eq(type(result.err0) == 'string' and #result.err0 > 0, true)
    eq(result.p0_running_after, false)
    eq(result.p0_port_after, nil)
  end

  eq(result.rebound_err, nil)
  eq(result.rebound_port, result.free_port)
  eq(result.rebound_running, true)
  eq(result.rebound_get_port, result.free_port)

  assert_status_clients(math.floor(result.free_port), 0)

  child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
  eq(child.lua_get([[require('websocket-text-relay.websocket.server-thread').is_running()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.websocket.server-thread').get_port()]]), vim.NIL)
end

return T
