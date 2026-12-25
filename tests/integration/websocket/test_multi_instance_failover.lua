local buffer = require('string.buffer')
local client_codec = require('websocket-text-relay.websocket.client-codec')
local MiniTest = require('mini.test')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')

local eq = MiniTest.expect.equality

local OPCODE = ws_frame.OPCODE
local RESPONSE_CODES = client_codec.RESPONSE_API_CODES
local TEMP_ROOT = '/opt/dev/tmp'

---@class MiWsClient
---@field send_binary fun(payload: WsSendPayload)
---@field watch fun(ends_with: string)
---@field recv_file_update fun(timeout_ms?: integer): WsFileUpdateServerMessage?
---@field echo fun(tag?: string, timeout_ms?: integer): WsServerMessage[]
---@field drain_until_echo fun(settle_ms: integer, tag?: string, timeout_ms?: integer): WsServerMessage[]
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()

---@class MiChildEntry
---@field child any
---@field stopped boolean

---@class MiDummyServer
---@field port integer
---@field close fun()

---@type MiChildEntry[]
local active_children = {}

---@type MiWsClient[]
local active_clients = {}

---@type MiDummyServer[]
local active_dummy_servers = {}

---@type string[]
local active_temp_dirs = {}

---Create a unique temporary directory under `/opt/dev/tmp/wtr-mi-*` and track it for cleanup.
---@return string
local function make_temp_dir()
  local root_ok = vim.fn.mkdir(TEMP_ROOT, 'p')
  if root_ok ~= 1 then
    error('failed to ensure temp root exists: ' .. TEMP_ROOT)
  end
  local dir = ('%s/wtr-mi-%d-%d'):format(TEMP_ROOT, math.floor(vim.uv.os_getpid()), math.floor(vim.uv.hrtime()))
  local ok = vim.fn.mkdir(dir, 'p')
  if ok ~= 1 then
    error('failed to create temp dir: ' .. dir)
  end
  active_temp_dirs[#active_temp_dirs + 1] = dir
  return dir
end

---Recursively remove all tracked temporary directories.
local function cleanup_temp_dirs()
  for i = #active_temp_dirs, 1, -1 do
    local dir = active_temp_dirs[i]
    active_temp_dirs[i] = nil
    pcall(vim.fn.delete, dir, 'rf')
  end
end

---Close all tracked WebSocket clients.
local function close_all_clients()
  for i = #active_clients, 1, -1 do
    local c = active_clients[i]
    active_clients[i] = nil
    pcall(c.close)
  end
end

---Close all tracked dummy HTTP servers.
local function close_all_dummy_servers()
  for i = #active_dummy_servers, 1, -1 do
    local srv = active_dummy_servers[i]
    active_dummy_servers[i] = nil
    pcall(srv.close)
  end
end

---Stop a tracked child Neovim instance immediately via `child.stop()` (triggers `VimLeavePre`).
---@param entry MiChildEntry
---@return number elapsed_ms
local function stop_child_exit(entry)
  if entry.stopped then
    return 0
  end
  entry.stopped = true
  local start_hr = vim.uv.hrtime()
  entry.child.stop()
  return (vim.uv.hrtime() - start_hr) / 1e6
end

---Stop all remaining tracked child Neovim instances defensively.
local function stop_all_children()
  for i = #active_children, 1, -1 do
    local entry = active_children[i]
    active_children[i] = nil
    if not entry.stopped then
      entry.stopped = true
      pcall(function()
        entry.child.cmd('WtrDisable')
      end)
      pcall(function()
        entry.child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
      end)
      pcall(entry.child.stop)
    end
  end
end

---Spawn and track a clean child Neovim instance loaded with the test scaffold.
---@return MiChildEntry
local function spawn_child()
  local c = MiniTest.new_child_neovim()
  c.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
  c.lua([[
    _G._test_notifications = {}
    vim.notify = function(msg)
      _G._test_notifications[#_G._test_notifications + 1] = msg
    end
  ]])
  ---@type MiChildEntry
  local entry = {
    child = c,
    stopped = false,
  }
  active_children[#active_children + 1] = entry
  return entry
end

---Return the child Neovim process PID.
---@param entry MiChildEntry
---@return integer
local function get_child_pid(entry)
  local pid = entry.child.lua_get([[math.floor(vim.uv.os_getpid())]])
  if type(pid) ~= 'number' or pid <= 0 then
    error('child did not report a positive pid: ' .. tostring(pid))
  end
  return math.floor(pid)
end

---@class MiChildState
---@field enabled boolean
---@field server boolean
---@field role string
---@field port integer?
---@field thread_running boolean
---@field editor_connected boolean

---Read relay state from a child Neovim instance in a single RPC call.
---@param entry MiChildEntry
---@return MiChildState
local function get_child_state(entry)
  local raw = entry.child.lua_get([[(function()
    local cmds = require('websocket-text-relay.wtr-commands')
    local st = require('websocket-text-relay.websocket.server-thread')
    local er = require('websocket-text-relay.editor.editor-relay')
    return {
      enabled = cmds.is_enabled(),
      server = cmds.is_server(),
      role = cmds.get_role(),
      port = cmds.get_port(),
      thread_running = st.is_running(),
      editor_connected = er.is_connected(),
    }
  end)()]])
  if type(raw) ~= 'table' then
    error('failed to read child state')
  end
  local port_val = raw.port
  ---@type integer?
  local port = nil
  if type(port_val) == 'number' and port_val > 0 then
    port = math.floor(port_val)
  end
  return {
    enabled = raw.enabled == true,
    server = raw.server == true,
    role = tostring(raw.role),
    port = port,
    thread_running = raw.thread_running == true,
    editor_connected = raw.editor_connected == true,
  }
end

---Bootstrap Child A on an ephemeral port (`port = 0`) and immediately pin its saved options to `shared_port`.
---@param host_entry MiChildEntry
---@param opts table<string, any>
---@return integer shared_port
---@return integer host_pid
local function bootstrap_shared_port(host_entry, opts)
  local start_opts = vim.tbl_extend('force', opts, { port = 0 })
  host_entry.child.lua(string.format('require("websocket-text-relay").setup(%s)', vim.inspect(start_opts)))
  host_entry.child.cmd('WtrEnable')

  local state = get_child_state(host_entry)
  eq(state.enabled, true)
  eq(state.server, true)
  eq(state.role, 'server')
  local shared_port = state.port
  if shared_port == nil or shared_port <= 0 then
    error('host child did not report a positive bound port')
  end

  local pinned_opts = vim.tbl_extend('force', opts, { port = shared_port })
  host_entry.child.lua(string.format('require("websocket-text-relay.options").set_opts(%s)', vim.inspect(pinned_opts)))

  return shared_port, get_child_pid(host_entry)
end

---Create a listed file buffer in a child Neovim instance and store its handle under `global_name`.
---@param entry MiChildEntry
---@param file_path string
---@param lines string[]
---@param global_name string
local function create_child_buffer(entry, file_path, lines, global_name)
  entry.child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, %s)
      _G[%q] = buf
    ]],
    file_path,
    vim.inspect(lines),
    global_name
  ))
end

---Replace lines in a buffer previously created via `create_child_buffer`.
---@param entry MiChildEntry
---@param global_name string
---@param lines string[]
local function set_child_buffer_lines(entry, global_name, lines)
  entry.child.lua(string.format('vim.api.nvim_buf_set_lines(_G[%q], 0, -1, false, %s)', global_name, vim.inspect(lines)))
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

  local tcp = vim.uv.new_tcp()
  if not tcp then
    error('failed to create status tcp handle')
  end
  local received = ''
  local done = false
  local eof = false

  local function finish()
    done = true
    if not tcp:is_closing() then
      tcp:read_stop()
      tcp:close()
    end
  end

  tcp:connect('127.0.0.1', target_port, function(conn_err)
    if conn_err then
      finish()
      return
    end
    tcp:read_start(function(read_err, chunk)
      if read_err or not chunk then
        if not read_err and not chunk then
          eof = true
        end
        finish()
        return
      end
      received = received .. chunk
    end)
    tcp:write(raw_req)
  end)

  local waited = vim.wait(timeout_ms or 2000, function()
    return done
  end, 5)
  finish()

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

---Collect Neovim editor PIDs present in a decoded `/status` payload.
---@param decoded table<string, any>
---@return table<integer, boolean> pids
---@return integer count
local function collect_editor_pids(decoded)
  ---@type table<integer, boolean>
  local pids = {}
  local count = 0
  local clients = decoded.clients
  if type(clients) ~= 'table' then
    return pids, 0
  end
  for i = 1, #clients do
    local c = clients[i]
    if type(c) == 'table' and c.isEditor == true and c.name == 'neovim' and type(c.pid) == 'number' then
      local pid = math.floor(c.pid)
      if not pids[pid] then
        pids[pid] = true
        count = count + 1
      end
    end
  end
  return pids, count
end

---Poll `GET /status` until exactly `expected_pids` appear as connected Neovim editors.
---@param target_port integer
---@param expected_pids integer[]
---@param expected_server_pid? integer
---@param timeout_ms? integer
---@return table<string, any>
local function wait_status_editors(target_port, expected_pids, expected_server_pid, timeout_ms)
  ---@type table<string, any>?
  local last = nil
  local ok = vim.wait(timeout_ms or 3000, function()
    local res = get_status(target_port)
    local decoded = res.decoded
    if not res.complete or res.status_line ~= 'HTTP/1.1 200 OK' or decoded == nil then
      return false
    end
    local server = decoded.server
    if type(server) ~= 'table' then
      return false
    end
    if expected_server_pid ~= nil and server.pid ~= expected_server_pid then
      return false
    end
    local pids, count = collect_editor_pids(decoded)
    if count ~= #expected_pids then
      return false
    end
    for i = 1, #expected_pids do
      local pid = expected_pids[i]
      if pid == nil or not pids[pid] then
        return false
      end
    end
    last = decoded
    return true
  end, 10)
  eq(ok, true)
  if last == nil then
    error('wait_status_editors did not receive a matching /status payload')
  end
  return last
end

---Poll until exactly one of the provided children is `'server'` and all others are `'client'`.
---@param entries MiChildEntry[]
---@param shared_port integer
---@param timeout_ms? integer
---@return MiChildEntry leader
---@return MiChildEntry[] followers
local function wait_single_leader(entries, shared_port, timeout_ms)
  ---@type MiChildEntry?
  local leader = nil
  ---@type MiChildEntry[]
  local followers = {}

  local ok = vim.wait(timeout_ms or 3000, function()
    local server_count = 0
    ---@type MiChildEntry?
    local found_leader = nil
    ---@type MiChildEntry[]
    local found_followers = {}

    for i = 1, #entries do
      local entry = entries[i]
      if entry == nil then
        return false
      end
      local st = get_child_state(entry)
      if not st.enabled or not st.editor_connected or st.port ~= shared_port then
        return false
      end
      if st.server then
        if st.role ~= 'server' or not st.thread_running then
          return false
        end
        server_count = server_count + 1
        found_leader = entry
      else
        if st.role ~= 'client' or st.thread_running then
          return false
        end
        found_followers[#found_followers + 1] = entry
      end
    end

    if server_count == 1 and found_leader ~= nil and #found_followers == #entries - 1 then
      leader = found_leader
      followers = found_followers
      return true
    end
    return false
  end, 10)

  eq(ok, true)
  if leader == nil then
    error('wait_single_leader did not converge to a single leader')
  end
  return leader, followers
end

---Connect a test WebSocket watcher client to `127.0.0.1:<target_port>` using Binary Protocol v2.
---@param target_port integer
---@return MiWsClient
local function connect_watcher(target_port)
  local tcp = vim.uv.new_tcp()
  if not tcp then
    error('failed to create watcher tcp handle')
  end

  local key, key_err = ws_hashing.generate_websocket_key()
  if not key then
    error('failed to generate websocket key: ' .. tostring(key_err))
  end

  local upgraded = false
  local closed = false
  local rx_freed = false
  local hs_buf = ''
  local rx_buf = buffer.new(65536)
  local assembler = ws_frame.new_message_assembler(ws_frame.MAX_FRAME_BYTES)

  local function close_client()
    closed = true
    if not tcp:is_closing() then
      tcp:read_stop()
      tcp:close()
    end
    if not rx_freed then
      rx_freed = true
      assembler.reset()
      rx_buf:free()
    end
  end

  local req = table.concat({
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(target_port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: ' .. key,
    '',
    '',
  }, '\r\n')

  tcp:connect('127.0.0.1', target_port, function(conn_err)
    if conn_err then
      close_client()
      return
    end
    tcp:read_start(function(read_err, chunk)
      if read_err or not chunk then
        closed = true
        if not tcp:is_closing() then
          tcp:read_stop()
          tcp:close()
        end
        return
      end

      if not upgraded then
        hs_buf = hs_buf .. chunk
        local head_end = hs_buf:find('\r\n\r\n', 1, true)
        if head_end then
          local status_line = hs_buf:match('^([^\r\n]+)') or ''
          if status_line ~= 'HTTP/1.1 101 Switching Protocols' then
            closed = true
            return
          end
          local leftover = hs_buf:sub(head_end + 4)
          hs_buf = ''
          upgraded = true
          if #leftover > 0 and not rx_freed then
            rx_buf:put(leftover)
          end
        end
        return
      end

      if not rx_freed then
        rx_buf:put(chunk)
      end
    end)
    tcp:write(req)
  end)

  local ok = vim.wait(2000, function()
    return upgraded or closed
  end, 5)
  if not ok or not upgraded then
    close_client()
    error('watcher WebSocket upgrade failed on port ' .. tostring(target_port))
  end

  ---@param payload WsSendPayload
  local function send_binary(payload)
    local frame, enc_err = ws_frame.encode_masked_frame(OPCODE.BINARY, payload)
    if not frame then
      error('encode_masked_frame failed: ' .. tostring(enc_err))
    end
    if not tcp:is_closing() then
      tcp:write(frame)
    end
  end

  ---@return WsServerMessage?
  local function try_pop_message()
    if rx_freed then
      return nil
    end
    while not rx_freed do
      local frame, dec_err = ws_frame.decode_frame_buffer(rx_buf, false, true)
      if dec_err then
        error('watcher frame decode error: ' .. tostring(dec_err))
      end
      if not frame then
        return nil
      end
      local msg, msg_err = assembler.push(frame)
      if msg_err then
        error('watcher frame assemble error: ' .. tostring(msg_err))
      end
      if msg then
        if msg.opcode == OPCODE.PING then
          local pong, pong_err = ws_frame.encode_masked_frame(OPCODE.PONG, msg.payload)
          if pong and not tcp:is_closing() then
            tcp:write(pong)
          elseif pong_err then
            error('failed to encode pong: ' .. pong_err)
          end
        elseif msg.opcode == OPCODE.CLOSE then
          closed = true
          return nil
        elseif msg.opcode == OPCODE.BINARY then
          local parsed, parse_err = client_codec.parse_server_message(msg.payload)
          if not parsed then
            error('watcher protocol parse error: ' .. tostring(parse_err))
          end
          return parsed
        end
      end
    end
    return nil
  end

  ---@param timeout_ms? integer
  ---@return WsFileUpdateServerMessage?
  local function recv_file_update(timeout_ms)
    ---@type WsFileUpdateServerMessage?
    local out = nil
    vim.wait(timeout_ms or 2000, function()
      local msg = try_pop_message()
      if msg ~= nil then
        if msg.api_code == RESPONSE_CODES.FILE_UPDATE then
          ---@cast msg WsFileUpdateServerMessage
          out = msg
          return true
        end
        if msg.api_code ~= RESPONSE_CODES.LOG then
          error('expected FILE_UPDATE, got api_code=' .. tostring(msg.api_code))
        end
      end
      return closed
    end, 2)
    return out
  end

  ---@param tag? string
  ---@param timeout_ms? integer
  ---@return WsServerMessage[]
  local function echo(tag, timeout_ms)
    local body = tag or 'barrier'
    send_binary(client_codec.encode_echo_request(body))
    ---@type WsServerMessage[]
    local buffered = {}
    local matched = false
    vim.wait(timeout_ms or 2000, function()
      local msg = try_pop_message()
      if msg ~= nil then
        if msg.api_code == RESPONSE_CODES.ECHO_RESPONSE then
          ---@cast msg WsEchoResponseServerMessage
          eq(msg.data, body)
          matched = true
          return true
        end
        if msg.api_code ~= RESPONSE_CODES.LOG then
          buffered[#buffered + 1] = msg
        end
      end
      return closed
    end, 2)
    eq(matched, true)
    return buffered
  end

  ---@type MiWsClient
  local client = {
    send_binary = send_binary,
    watch = function(ends_with)
      local payload, err = client_codec.encode_watch_file(ends_with)
      if not payload then
        error('encode_watch_file failed: ' .. tostring(err))
      end
      send_binary(payload)
    end,
    recv_file_update = recv_file_update,
    echo = echo,
    drain_until_echo = function(settle_ms, tag, timeout_ms)
      if settle_ms > 0 then
        vim.uv.sleep(settle_ms)
      end
      return echo(tag, timeout_ms)
    end,
    wait_closed = function(timeout_ms)
      local is_closed = vim.wait(timeout_ms or 2000, function()
        return closed
      end, 5)
      return is_closed
    end,
    close = close_client,
  }

  active_clients[#active_clients + 1] = client
  return client
end

---Assert a received `FILE_UPDATE` message matches expected suffix and contents.
---@param msg WsFileUpdateServerMessage?
---@param expected_ends_with string
---@param expected_contents string
local function assert_file_update(msg, expected_ends_with, expected_contents)
  eq(msg ~= nil, true)
  ---@cast msg WsFileUpdateServerMessage
  eq(msg.ends_with, expected_ends_with)
  eq(msg.contents, expected_contents)
end

---Assert zero non-LOG messages arrive before an echo barrier after waiting `settle_ms`.
---@param watcher MiWsClient
---@param settle_ms integer
---@param tag string
local function assert_no_extra_messages(watcher, settle_ms, tag)
  local extras = watcher.drain_until_echo(settle_ms, tag)
  eq(#extras, 0)
end

---Start a dummy TCP server on `127.0.0.1:<port>` that answers every HTTP request with 404 and closes.
---@param port? integer
---@return MiDummyServer
local function start_dummy_404_server(port)
  local server = vim.uv.new_tcp()
  if not server then
    error('failed to create dummy server tcp handle')
  end
  local bind_ok, bind_err = server:bind('127.0.0.1', port or 0)
  if bind_ok ~= 0 then
    server:close()
    error('dummy server bind failed: ' .. tostring(bind_err))
  end

  ---@type uv.uv_tcp_t[]
  local sockets = {}

  local function close_socket(sock)
    if not sock:is_closing() then
      sock:read_stop()
      sock:close()
    end
  end

  local listen_ok, listen_err = server:listen(128, function(err)
    if err then
      return
    end
    local sock = vim.uv.new_tcp()
    if not sock then
      return
    end
    if not server:accept(sock) then
      close_socket(sock)
      return
    end
    sockets[#sockets + 1] = sock
    local responded = false
    sock:read_start(function(read_err, chunk)
      if read_err or not chunk then
        close_socket(sock)
        return
      end
      if not responded then
        responded = true
        local response = 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
        sock:write(response, function()
          close_socket(sock)
        end)
      end
    end)
  end)
  if listen_ok ~= 0 then
    server:close()
    error('dummy server listen failed: ' .. tostring(listen_err))
  end

  local sockname = server:getsockname()
  if not sockname or type(sockname.port) ~= 'number' or sockname.port <= 0 then
    server:close()
    error('dummy server failed to report bound port')
  end

  ---@type MiDummyServer
  local dummy = {
    port = math.floor(sockname.port),
    close = function()
      if not server:is_closing() then
        server:close()
      end
      for i = #sockets, 1, -1 do
        local sock = sockets[i]
        sockets[i] = nil
        if sock ~= nil then
          close_socket(sock)
        end
      end
    end,
  }
  active_dummy_servers[#active_dummy_servers + 1] = dummy
  return dummy
end

---Probe whether `127.0.0.1:<target_port>` is free by attempting bind + listen, then closing immediately.
---@param target_port integer
---@return boolean
local function is_port_free(target_port)
  local probe = vim.uv.new_tcp()
  if not probe then
    error('failed to create probe tcp handle')
  end
  local bind_ok = probe:bind('127.0.0.1', target_port)
  local free = false
  if bind_ok == 0 then
    local listen_ok = probe:listen(16, function() end)
    free = listen_ok == 0
  end
  if not probe:is_closing() then
    probe:close()
  end
  return free
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      close_all_clients()
      close_all_dummy_servers()
      stop_all_children()
      cleanup_temp_dirs()
    end,
    post_once = function()
      close_all_clients()
      close_all_dummy_servers()
      stop_all_children()
      cleanup_temp_dirs()
    end,
  },
})

-- 1. 2-instance startup & dual-editor relay
T['1. two instances share a port and relay files from both editors'] = function()
  local dir = make_temp_dir()
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { host = '127.0.0.1', updates_per_second = 30 })
  wait_status_editors(shared_port, { pid_a }, pid_a)

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  eq(pid_a ~= pid_b, true)

  b.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')

  local st_a = get_child_state(a)
  local st_b = get_child_state(b)
  eq(st_a.enabled, true)
  eq(st_a.server, true)
  eq(st_a.role, 'server')
  eq(st_a.port, shared_port)
  eq(st_a.thread_running, true)

  eq(st_b.enabled, true)
  eq(st_b.server, false)
  eq(st_b.role, 'client')
  eq(st_b.port, shared_port)
  eq(st_b.thread_running, false)

  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)

  create_child_buffer(a, dir .. '/a_dual.txt', { 'a-init' }, '_buf_a')
  create_child_buffer(b, dir .. '/b_dual.txt', { 'b-init' }, '_buf_b')

  local watcher = connect_watcher(shared_port)
  watcher.watch('a_dual.txt')
  assert_file_update(watcher.recv_file_update(), 'a_dual.txt', 'a-init\n')
  watcher.watch('b_dual.txt')
  assert_file_update(watcher.recv_file_update(), 'b_dual.txt', 'b-init\n')
  assert_no_extra_messages(watcher, 60, 'dual-initial')

  set_child_buffer_lines(a, '_buf_a', { 'a-live' })
  assert_file_update(watcher.recv_file_update(), 'a_dual.txt', 'a-live\n')
  set_child_buffer_lines(b, '_buf_b', { 'b-live' })
  assert_file_update(watcher.recv_file_update(), 'b_dual.txt', 'b-live\n')
  assert_no_extra_messages(watcher, 60, 'dual-live')
end

-- 2. 2-instance failover on host WtrDisable + old host rejoins as client
T['2. host WtrDisable promotes client without duplicate listeners and old host rejoins as client'] = function()
  local dir = make_temp_dir()
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { host = '127.0.0.1', updates_per_second = 30 })

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  b.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')
  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)

  create_child_buffer(a, dir .. '/a_failover.txt', { 'a-before' }, '_buf_a')
  create_child_buffer(b, dir .. '/b_failover.txt', { 'b-before' }, '_buf_b')

  local watcher1 = connect_watcher(shared_port)
  watcher1.watch('b_failover.txt')
  assert_file_update(watcher1.recv_file_update(), 'b_failover.txt', 'b-before\n')
  assert_no_extra_messages(watcher1, 60, 'before-disable')

  a.child.cmd('WtrDisable')
  local st_a_off = get_child_state(a)
  eq(st_a_off.enabled, false)
  eq(st_a_off.server, false)
  eq(st_a_off.role, 'disabled')
  eq(st_a_off.port, nil)
  eq(st_a_off.thread_running, false)

  eq(watcher1.wait_closed(2000), true)
  watcher1.close()

  wait_single_leader({ b }, shared_port)
  wait_status_editors(shared_port, { pid_b }, pid_b)

  local watcher2 = connect_watcher(shared_port)
  watcher2.watch('b_failover.txt')
  assert_file_update(watcher2.recv_file_update(), 'b_failover.txt', 'b-before\n')
  assert_no_extra_messages(watcher2, 80, 'post-promote-initial')

  set_child_buffer_lines(b, '_buf_b', { 'b-after-promote' })
  assert_file_update(watcher2.recv_file_update(), 'b_failover.txt', 'b-after-promote\n')
  assert_no_extra_messages(watcher2, 80, 'post-promote-live-no-dup')

  -- Old host A re-enables using pinned shared_port and joins as client of B.
  a.child.cmd('WtrEnable')
  local st_a_rejoin = get_child_state(a)
  local st_b_host = get_child_state(b)
  eq(st_a_rejoin.enabled, true)
  eq(st_a_rejoin.server, false)
  eq(st_a_rejoin.role, 'client')
  eq(st_a_rejoin.port, shared_port)
  eq(st_a_rejoin.thread_running, false)
  eq(st_b_host.server, true)
  eq(st_b_host.role, 'server')

  wait_status_editors(shared_port, { pid_a, pid_b }, pid_b)

  watcher2.watch('a_failover.txt')
  assert_file_update(watcher2.recv_file_update(), 'a_failover.txt', 'a-before\n')
  set_child_buffer_lines(a, '_buf_a', { 'a-via-b' })
  assert_file_update(watcher2.recv_file_update(), 'a_failover.txt', 'a-via-b\n')
  assert_no_extra_messages(watcher2, 60, 'old-host-as-client')
end

-- 3. 2-instance failover on host exit (VimLeavePre / child_a.stop())
T['3. host exit completes cleanly under 1000ms and promotes peer client'] = function()
  local dir = make_temp_dir()
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { host = '127.0.0.1', updates_per_second = 30 })

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  b.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')
  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)

  create_child_buffer(b, dir .. '/b_exit.txt', { 'b-exit-init' }, '_buf_b')

  local exit_ms = stop_child_exit(a)
  eq(exit_ms < 1000, true)

  wait_single_leader({ b }, shared_port)
  wait_status_editors(shared_port, { pid_b }, pid_b)

  local watcher = connect_watcher(shared_port)
  watcher.watch('b_exit.txt')
  assert_file_update(watcher.recv_file_update(), 'b_exit.txt', 'b-exit-init\n')
  assert_no_extra_messages(watcher, 60, 'exit-initial')

  set_child_buffer_lines(b, '_buf_b', { 'b-exit-live' })
  assert_file_update(watcher.recv_file_update(), 'b_exit.txt', 'b-exit-live\n')
  assert_no_extra_messages(watcher, 60, 'exit-live')
end

-- 4. 3-instance election race
T['4. three-instance election race elects exactly one leader and relays from both survivors'] = function()
  local dir = make_temp_dir()
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { host = '127.0.0.1', updates_per_second = 30 })

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  b.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')

  local c = spawn_child()
  local pid_c = get_child_pid(c)
  c.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  c.child.cmd('WtrEnable')

  eq(pid_a ~= pid_b and pid_b ~= pid_c and pid_a ~= pid_c, true)
  wait_status_editors(shared_port, { pid_a, pid_b, pid_c }, pid_a)

  create_child_buffer(b, dir .. '/b_race.txt', { 'b-race-init' }, '_buf_b')
  create_child_buffer(c, dir .. '/c_race.txt', { 'c-race-init' }, '_buf_c')

  local exit_ms = stop_child_exit(a)
  eq(exit_ms < 1000, true)

  local leader, followers = wait_single_leader({ b, c }, shared_port)
  eq(#followers, 1)
  local leader_pid = get_child_pid(leader)
  wait_status_editors(shared_port, { pid_b, pid_c }, leader_pid)

  local watcher = connect_watcher(shared_port)
  watcher.watch('b_race.txt')
  assert_file_update(watcher.recv_file_update(), 'b_race.txt', 'b-race-init\n')
  watcher.watch('c_race.txt')
  assert_file_update(watcher.recv_file_update(), 'c_race.txt', 'c-race-init\n')
  assert_no_extra_messages(watcher, 60, 'race-initial')

  set_child_buffer_lines(b, '_buf_b', { 'b-race-live' })
  assert_file_update(watcher.recv_file_update(), 'b_race.txt', 'b-race-live\n')
  set_child_buffer_lines(c, '_buf_c', { 'c-race-live' })
  assert_file_update(watcher.recv_file_update(), 'c_race.txt', 'c-race-live\n')
  assert_no_extra_messages(watcher, 60, 'race-live')
end

-- 5. Client and host :WtrReload
T['5. client and host WtrReload converge cleanly with one server and one client'] = function()
  local dir = make_temp_dir()
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { host = '127.0.0.1', updates_per_second = 30 })

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  b.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')
  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)

  create_child_buffer(a, dir .. '/a_reload.txt', { 'a-r0' }, '_buf_a')
  create_child_buffer(b, dir .. '/b_reload.txt', { 'b-r0' }, '_buf_b')

  -- Client Child B reloads while Host Child A stays server uninterrupted.
  b.child.cmd('WtrReload')
  local st_a_after_b = get_child_state(a)
  eq(st_a_after_b.server, true)
  eq(st_a_after_b.role, 'server')
  eq(st_a_after_b.port, shared_port)

  local st_b_after_b = get_child_state(b)
  eq(st_b_after_b.enabled, true)
  eq(st_b_after_b.server, false)
  eq(st_b_after_b.role, 'client')
  eq(st_b_after_b.port, shared_port)
  eq(st_b_after_b.thread_running, false)
  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)

  -- Host Child A (pinned to shared_port) reloads; A and B converge cleanly with exactly one server.
  a.child.cmd('WtrReload')
  local leader, followers = wait_single_leader({ a, b }, shared_port)
  eq(#followers, 1)
  local leader_pid = get_child_pid(leader)
  wait_status_editors(shared_port, { pid_a, pid_b }, leader_pid)

  local watcher = connect_watcher(shared_port)
  watcher.watch('a_reload.txt')
  assert_file_update(watcher.recv_file_update(), 'a_reload.txt', 'a-r0\n')
  watcher.watch('b_reload.txt')
  assert_file_update(watcher.recv_file_update(), 'b_reload.txt', 'b-r0\n')
  assert_no_extra_messages(watcher, 60, 'reload-initial')

  set_child_buffer_lines(a, '_buf_a', { 'a-r1' })
  assert_file_update(watcher.recv_file_update(), 'a_reload.txt', 'a-r1\n')
  set_child_buffer_lines(b, '_buf_b', { 'b-r1' })
  assert_file_update(watcher.recv_file_update(), 'b_reload.txt', 'b-r1\n')
  assert_no_extra_messages(watcher, 60, 'reload-live')
end

-- 6. Clean WtrDisable & VimLeavePre during retry/backoff
T['6. WtrDisable and VimLeavePre during reconnecting backoff stop cleanly with no stray retries'] = function()
  local dummy1 = start_dummy_404_server(0)
  local dummy_port = dummy1.port

  local a = spawn_child()
  a.child.lua(string.format('require("websocket-text-relay").setup({ host = "127.0.0.1", port = %d, updates_per_second = 30 })', dummy_port))
  a.child.cmd('WtrEnable')

  -- Wait for Child A to enter 'reconnecting' on the first 50..80 ms backoff step.
  local entered_reconnecting = vim.wait(2000, function()
    return get_child_state(a).role == 'reconnecting'
  end, 5)
  eq(entered_reconnecting, true)

  -- (a) WtrDisable during 'reconnecting' cancels timer and stays disabled after deadline passes.
  a.child.cmd('WtrDisable')
  local st_disabled = get_child_state(a)
  eq(st_disabled.enabled, false)
  eq(st_disabled.server, false)
  eq(st_disabled.role, 'disabled')
  eq(st_disabled.port, nil)
  eq(st_disabled.thread_running, false)

  dummy1.close()
  vim.wait(200, function()
    return false
  end, 10)

  eq(is_port_free(dummy_port), true)
  local st_after_wait = get_child_state(a)
  eq(st_after_wait.enabled, false)
  eq(st_after_wait.server, false)
  eq(st_after_wait.role, 'disabled')
  eq(st_after_wait.thread_running, false)

  -- (b) Re-bind dummy HTTP 404 server, re-enable Child A, wait for 'reconnecting', and exit cleanly < 1000 ms.
  local dummy2 = start_dummy_404_server(dummy_port)
  a.child.cmd('WtrEnable')
  local reconnecting_again = vim.wait(2000, function()
    return get_child_state(a).role == 'reconnecting'
  end, 5)
  eq(reconnecting_again, true)

  local exit_ms = stop_child_exit(a)
  eq(exit_ms < 1000, true)
  dummy2.close()
end

-- 7. Non-EADDRINUSE startup failure & allow_network_access = true (0.0.0.0) sharing
T['7. invalid host fails fast without retry and allow_network_access = true shares port over 0.0.0.0'] = function()
  local bad = spawn_child()
  bad.child.lua([[require('websocket-text-relay').setup({ host = 'not-an-ip-address', port = 0, updates_per_second = 30 })]])
  bad.child.cmd('WtrEnable')

  local st_bad = get_child_state(bad)
  eq(st_bad.enabled, false)
  eq(st_bad.server, false)
  eq(st_bad.role, 'disabled')
  eq(st_bad.port, nil)
  eq(st_bad.thread_running, false)

  local saw_enabled = bad.child.lua_get([[(function()
    for _, msg in ipairs(_G._test_notifications) do
      if msg == 'WTR Enabled' then
        return true
      end
    end
    return false
  end)()]])
  eq(saw_enabled, false)

  vim.wait(120, function()
    return false
  end, 10)
  local st_bad_later = get_child_state(bad)
  eq(st_bad_later.enabled, false)
  eq(st_bad_later.role, 'disabled')
  eq(st_bad_later.thread_running, false)

  -- Two instances with allow_network_access = true (0.0.0.0) share a port cleanly.
  local a = spawn_child()
  local shared_port, pid_a = bootstrap_shared_port(a, { allow_network_access = true, updates_per_second = 30 })
  eq(a.child.lua_get([[require('websocket-text-relay.options').opts.host]]), '0.0.0.0')

  local b = spawn_child()
  local pid_b = get_child_pid(b)
  b.child.lua(string.format('require("websocket-text-relay").setup({ allow_network_access = true, port = %d, updates_per_second = 30 })', shared_port))
  b.child.cmd('WtrEnable')
  eq(b.child.lua_get([[require('websocket-text-relay.options').opts.host]]), '0.0.0.0')

  local st_b = get_child_state(b)
  eq(st_b.enabled, true)
  eq(st_b.server, false)
  eq(st_b.role, 'client')
  eq(st_b.port, shared_port)
  eq(st_b.thread_running, false)

  wait_status_editors(shared_port, { pid_a, pid_b }, pid_a)
end

return T
