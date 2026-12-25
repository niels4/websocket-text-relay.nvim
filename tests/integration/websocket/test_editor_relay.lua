local buffer = require('string.buffer')
local client_codec = require('websocket-text-relay.websocket.client-codec')
local MiniTest = require('mini.test')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

local OPCODE = ws_frame.OPCODE
local RESPONSE_CODES = client_codec.RESPONSE_API_CODES

---@class E2eWsClient
---@field send_binary fun(payload: WsSendPayload)
---@field watch fun(ends_with: string)
---@field unwatch fun(ends_with: string)
---@field recv_message fun(timeout_ms?: integer): WsServerMessage?
---@field recv_file_update fun(timeout_ms?: integer): WsFileUpdateServerMessage?
---@field recv_file_update_timed fun(timeout_ms?: integer): WsFileUpdateServerMessage?, number?
---@field echo fun(tag?: string, timeout_ms?: integer): WsServerMessage[]
---@field drain_until_echo fun(settle_ms: integer, tag?: string, timeout_ms?: integer): WsServerMessage[]
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()

---@type E2eWsClient[]
local active_clients = {}

---@type string[]
local active_temp_dirs = {}

local child_stopped = false

---Create a unique temporary directory under `/opt/dev/tmp/` and track it for cleanup.
---@return string
local function make_temp_dir()
  local dir = ('/opt/dev/tmp/wtr-e2e-%d-%d'):format(math.floor(vim.uv.os_getpid()), math.floor(vim.uv.hrtime()))
  local ok = vim.fn.mkdir(dir, 'p')
  if ok ~= 1 then
    error('failed to create temp dir: ' .. dir)
  end
  active_temp_dirs[#active_temp_dirs + 1] = dir
  return dir
end

---Write exact raw bytes to `path`, creating parent directories as needed.
---@param path string
---@param data string
local function write_bytes(path, data)
  local parent = vim.fs.dirname(path)
  if parent and parent ~= '' then
    vim.fn.mkdir(parent, 'p')
  end
  local fd, open_err = vim.uv.fs_open(path, 'w', 420)
  if not fd then
    error('fs_open failed for ' .. path .. ': ' .. tostring(open_err))
  end
  local ok, write_err = vim.uv.fs_write(fd, data, 0)
  vim.uv.fs_close(fd)
  if not ok then
    error('fs_write failed for ' .. path .. ': ' .. tostring(write_err))
  end
end

local function cleanup_temp_dirs()
  for i = #active_temp_dirs, 1, -1 do
    local dir = active_temp_dirs[i]
    active_temp_dirs[i] = nil
    pcall(vim.fn.delete, dir, 'rf')
  end
end

local function close_all_clients()
  for i = #active_clients, 1, -1 do
    local c = active_clients[i]
    active_clients[i] = nil
    pcall(c.close)
  end
end

local function stop_child_if_running()
  if not child_stopped then
    child_stopped = true
    pcall(function()
      child.cmd('WtrDisable')
    end)
    pcall(function()
      child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
    end)
    pcall(child.stop)
  end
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

---Read the bound server port from `relay-manager`.
---@return integer
local function get_child_port()
  local bound = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  if type(bound) ~= 'number' or bound <= 0 then
    error('child server did not report a positive bound port: ' .. tostring(bound))
  end
  return math.floor(bound)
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

---Poll `GET /status` until `expected_clients` are connected and the host editor client is present.
---@param target_port integer
---@param expected_clients integer
---@param expected_pid integer
---@param timeout_ms? integer
---@return table<string, any>
local function wait_status_with_editor(target_port, expected_clients, expected_pid, timeout_ms)
  ---@type table<string, any>?
  local last = nil
  local ok = vim.wait(timeout_ms or 2000, function()
    local res = get_status(target_port)
    local decoded = res.decoded
    if not res.complete or res.status_line ~= 'HTTP/1.1 200 OK' or decoded == nil or type(decoded.clients) ~= 'table' then
      return false
    end
    last = decoded
    return #decoded.clients == expected_clients and has_host_editor_client(decoded.clients, expected_pid)
  end, 10)
  eq(ok, true)
  if last == nil then
    error('wait_status_with_editor did not receive a valid /status payload')
  end
  return last
end

---Connect a test WebSocket watcher client to `127.0.0.1:<target_port>` using Binary Protocol v2.
---@param target_port integer
---@return E2eWsClient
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
  ---@return WsServerMessage?
  local function recv_message(timeout_ms)
    ---@type WsServerMessage?
    local out = nil
    vim.wait(timeout_ms or 2000, function()
      local msg = try_pop_message()
      if msg ~= nil then
        out = msg
        return true
      end
      return closed
    end, 2)
    return out
  end

  ---@param timeout_ms? integer
  ---@return WsFileUpdateServerMessage?, number?
  local function recv_file_update_timed(timeout_ms)
    ---@type WsFileUpdateServerMessage?
    local out = nil
    ---@type number?
    local recv_hr = nil
    vim.wait(timeout_ms or 2000, function()
      local msg = try_pop_message()
      if msg ~= nil then
        if msg.api_code == RESPONSE_CODES.FILE_UPDATE then
          ---@cast msg WsFileUpdateServerMessage
          out = msg
          recv_hr = vim.uv.hrtime()
          return true
        end
        if msg.api_code ~= RESPONSE_CODES.LOG then
          error('expected FILE_UPDATE, got api_code=' .. tostring(msg.api_code))
        end
      end
      return closed
    end, 2)
    return out, recv_hr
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

  ---@type E2eWsClient
  local client = {
    send_binary = send_binary,
    watch = function(ends_with)
      local payload, err = client_codec.encode_watch_file(ends_with)
      if not payload then
        error('encode_watch_file failed: ' .. tostring(err))
      end
      send_binary(payload)
    end,
    unwatch = function(ends_with)
      local payload, err = client_codec.encode_unwatch_file(ends_with)
      if not payload then
        error('encode_unwatch_file failed: ' .. tostring(err))
      end
      send_binary(payload)
    end,
    recv_message = recv_message,
    recv_file_update = function(timeout_ms)
      local msg = recv_file_update_timed(timeout_ms)
      return msg
    end,
    recv_file_update_timed = recv_file_update_timed,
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
---@param watcher E2eWsClient
---@param settle_ms integer
---@param tag string
local function assert_no_extra_messages(watcher, settle_ms, tag)
  local extras = watcher.drain_until_echo(settle_ms, tag)
  eq(#extras, 0)
end

---Configure child Neovim, enable WTR on an ephemeral port, and wait for the host editor client.
---@param setup_opts? table<string, any>
---@return integer port
---@return integer child_pid
local function enable_and_wait_editor(setup_opts)
  local opts = vim.tbl_extend('force', { port = 0 }, setup_opts or {})
  child.lua(string.format('require("websocket-text-relay").setup(%s)', vim.inspect(opts)))
  child.cmd('WtrEnable')
  local bound_port = get_child_port()
  local child_pid = get_child_pid()
  wait_status_with_editor(bound_port, 1, child_pid)
  return bound_port, child_pid
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child_stopped = false
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
    end,
    post_case = function()
      close_all_clients()
      stop_child_if_running()
      cleanup_temp_dirs()
    end,
    post_once = function()
      close_all_clients()
      stop_child_if_running()
      cleanup_temp_dirs()
    end,
  },
})

-- 1. Host editor auto-connect & allow_network_access (0.0.0.0)
T['WtrEnable connects host editor client including allow_network_access = true (0.0.0.0)'] = function()
  local port, child_pid = enable_and_wait_editor({ host = '127.0.0.1' })
  local status = wait_status_with_editor(port, 1, child_pid)
  local host_client = status.clients[1]
  eq(host_client.isEditor, true)
  eq(host_client.name, 'neovim')
  eq(host_client.pid, child_pid)

  -- Restart with allow_network_access = true (binds 0.0.0.0; host editor must connect via 127.0.0.1).
  child.cmd('WtrDisable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)

  local net_port = enable_and_wait_editor({ allow_network_access = true })
  eq(child.lua_get([[require('websocket-text-relay.options').opts.host]]), '0.0.0.0')

  local net_status = wait_status_with_editor(net_port, 1, child_pid)
  local net_editor = net_status.clients[1]
  eq(net_editor.isEditor, true)
  eq(net_editor.name, 'neovim')
  eq(net_editor.pid, child_pid)

  -- Verify edits still relay end-to-end when server is bound on 0.0.0.0.
  local dir = make_temp_dir()
  local file_path = dir .. '/net.txt'
  child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'over-wildcard' })
      _G._net_buf = buf
    ]],
    file_path
  ))

  local watcher = connect_watcher(net_port)
  watcher.watch('net.txt')
  assert_file_update(watcher.recv_file_update(), 'net.txt', 'over-wildcard\n')
  assert_no_extra_messages(watcher, 60, 'net-initial')

  child.lua([[vim.api.nvim_buf_set_lines(_G._net_buf, 0, -1, false, { 'over-wildcard-v2' })]])
  assert_file_update(watcher.recv_file_update(), 'net.txt', 'over-wildcard-v2\n')
  assert_no_extra_messages(watcher, 60, 'net-edit')
end

-- 2. Initial WATCH_FILE (REQUEST_FILE path) & disk-matching get_buffer_contents serialization
T['WATCH_FILE sends single FILE_UPDATE with disk-matching serialization'] = function()
  local dir = make_temp_dir()
  local cases = {
    {
      name = 'unix_default.txt',
      lines = { 'alpha', 'beta' },
      fileformat = 'unix',
      eol = true,
      fixeol = true,
      expected = 'alpha\nbeta\n',
    },
    {
      name = 'dos_crlf.txt',
      lines = { 'line1', 'line2' },
      fileformat = 'dos',
      eol = true,
      fixeol = true,
      expected = 'line1\r\nline2\r\n',
    },
    {
      name = 'noeol_nofixeol.txt',
      lines = { 'raw-no-eol' },
      fileformat = 'unix',
      eol = false,
      fixeol = false,
      expected = 'raw-no-eol',
    },
    {
      name = 'empty_nonbinary.txt',
      lines = { '' },
      fileformat = 'unix',
      eol = true,
      fixeol = true,
      expected = '',
    },
  }

  for _, c in ipairs(cases) do
    local path = dir .. '/' .. c.name
    child.lua(string.format(
      [[
        local buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_buf_set_name(buf, %q)
        vim.bo[buf].fileformat = %q
        vim.bo[buf].binary = false
        vim.bo[buf].eol = %s
        vim.bo[buf].fixeol = %s
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, %s)
      ]],
      path,
      c.fileformat,
      tostring(c.eol),
      tostring(c.fixeol),
      vim.inspect(c.lines)
    ))
  end

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })
  local watcher = connect_watcher(port)
  watcher.echo('ready')

  for _, c in ipairs(cases) do
    watcher.watch(c.name)
    assert_file_update(watcher.recv_file_update(), c.name, c.expected)
    assert_no_extra_messages(watcher, 60, 'single-' .. c.name)
  end
end

-- 3. Waiting-browser sync (WATCHED_FILES path)
T['syncs waiting browser immediately when editor connects after WATCH_FILE'] = function()
  local dir = make_temp_dir()
  local file_path = dir .. '/waiting.txt'

  child.lua(string.format(
    [[
      require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0, updates_per_second = 30 })
      local options = require('websocket-text-relay.options')
      local server_thread = require('websocket-text-relay.websocket.server-thread')
      local bound_port, err = server_thread.start(options.opts)
      if not bound_port then
        error(err or 'failed to start server-thread')
      end
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'before-editor-connect' })
    ]],
    file_path
  ))

  local bound = child.lua_get([[require('websocket-text-relay.websocket.server-thread').get_port()]])
  if type(bound) ~= 'number' or bound <= 0 then
    error('invalid bound port: ' .. tostring(bound))
  end
  local port = math.floor(bound)
  local child_pid = get_child_pid()

  local watcher = connect_watcher(port)
  watcher.watch('waiting.txt')
  watcher.echo('watched-before-editor')

  child.lua(string.format(
    [[
    require('websocket-text-relay.editor.editor-relay').start({
      host = '127.0.0.1',
      port = %d,
      updates_per_second = 30,
    })
  ]],
    port
  ))
  wait_status_with_editor(port, 2, child_pid)

  assert_file_update(watcher.recv_file_update(), 'waiting.txt', 'before-editor-connect\n')
  assert_no_extra_messages(watcher, 60, 'waiting-sync-single')
end

-- 4. Live buffer edits & eligibility filtering
T['streams nvim_buf_set_lines and feedkeys edits while filtering ineligible buffers'] = function()
  local dir = make_temp_dir()
  local watched_path = dir .. '/watched.txt'
  local unwatched_path = dir .. '/other.txt'
  local nofile_path = dir .. '/nofile/watched.txt'
  local unlisted_path = dir .. '/unlisted/watched.txt'

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })

  child.lua(string.format(
    [[
      local watched = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(watched, %q)
      vim.api.nvim_buf_set_lines(watched, 0, -1, false, { 'init' })
      vim.api.nvim_set_current_buf(watched)
      _G._watched = watched

      local unwatched = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(unwatched, %q)
      vim.api.nvim_buf_set_lines(unwatched, 0, -1, false, { 'other-init' })
      _G._unwatched = unwatched

      local unnamed = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_lines(unnamed, 0, -1, false, { 'unnamed-init' })
      _G._unnamed = unnamed

      local nofile = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(nofile, %q)
      vim.bo[nofile].buftype = 'nofile'
      vim.api.nvim_buf_set_lines(nofile, 0, -1, false, { 'nofile-init' })
      _G._nofile = nofile

      local unlisted = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_buf_set_name(unlisted, %q)
      vim.api.nvim_buf_set_lines(unlisted, 0, -1, false, { 'unlisted-init' })
      _G._unlisted = unlisted
    ]],
    watched_path,
    unwatched_path,
    nofile_path,
    unlisted_path
  ))

  local watcher = connect_watcher(port)
  watcher.watch('watched.txt')
  assert_file_update(watcher.recv_file_update(), 'watched.txt', 'init\n')
  assert_no_extra_messages(watcher, 60, 'after-init')

  -- Live edit via nvim_buf_set_lines.
  child.lua([[vim.api.nvim_buf_set_lines(_G._watched, 0, -1, false, { 'via-api' })]])
  assert_file_update(watcher.recv_file_update(), 'watched.txt', 'via-api\n')
  assert_no_extra_messages(watcher, 60, 'after-api')

  -- Live edit via nvim_feedkeys in insert mode.
  child.lua([[
    vim.api.nvim_set_current_buf(_G._watched)
    local keys = vim.api.nvim_replace_termcodes('A-typed<Esc>', true, false, true)
    vim.api.nvim_feedkeys(keys, 'x', false)
  ]])
  local typed_update = nil
  local typed_ok = vim.wait(2000, function()
    local msg = watcher.recv_file_update(50)
    if msg then
      typed_update = msg
      if msg.contents == 'via-api-typed\n' then
        return true
      end
    end
    return false
  end, 5)
  eq(typed_ok, true)
  assert_file_update(typed_update, 'watched.txt', 'via-api-typed\n')
  assert_no_extra_messages(watcher, 60, 'after-feedkeys')

  -- Edits on unwatched, unnamed, nofile, and unlisted buffers must send nothing.
  child.lua([[
    vim.api.nvim_buf_set_lines(_G._unwatched, 0, -1, false, { 'other-edit' })
    vim.api.nvim_buf_set_lines(_G._unnamed, 0, -1, false, { 'unnamed-edit' })
    vim.api.nvim_buf_set_lines(_G._nofile, 0, -1, false, { 'nofile-edit' })
    vim.api.nvim_buf_set_lines(_G._unlisted, 0, -1, false, { 'unlisted-edit' })
  ]])
  assert_no_extra_messages(watcher, 100, 'ineligible-edits')
end

-- 5. Leading + trailing throttling at updates_per_second
T['throttles edits with leading edge, burst coalescing, and continuous streaming'] = function()
  local dir = make_temp_dir()
  local file_path = dir .. '/throttle.txt'

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 5 }) -- 200 ms interval

  child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 't0' })
      _G._tbuf = buf
    ]],
    file_path
  ))

  local watcher = connect_watcher(port)
  watcher.watch('throttle.txt')
  assert_file_update(watcher.recv_file_update(), 'throttle.txt', 't0\n')
  assert_no_extra_messages(watcher, 40, 't-init')

  -- Leading edge fires promptly (< 150 ms).
  local t_lead_start = vim.uv.hrtime()
  child.lua([[vim.api.nvim_buf_set_lines(_G._tbuf, 0, -1, false, { 'lead' })]])
  local lead_msg, lead_hr = watcher.recv_file_update_timed(1000)
  assert_file_update(lead_msg, 'throttle.txt', 'lead\n')
  eq(lead_hr ~= nil, true)
  local lead_ms = ((lead_hr or 0) - t_lead_start) / 1e6
  eq(lead_ms < 150, true)

  -- Rapid burst inside the 200 ms cooldown coalesces into a single trailing frame with final state.
  child.lua([[
    for i = 1, 5 do
      vim.api.nvim_buf_set_lines(_G._tbuf, 0, -1, false, { 'burst-' .. tostring(i) })
    end
  ]])
  local burst_frames = {}
  local burst_final_hr = nil
  local burst_ok = vim.wait(1000, function()
    local msg, hr = watcher.recv_file_update_timed(50)
    if msg then
      burst_frames[#burst_frames + 1] = msg.contents
      if msg.contents == 'burst-5\n' then
        burst_final_hr = hr
        return true
      end
    end
    return false
  end, 5)
  eq(burst_ok, true)
  eq(burst_frames, { 'burst-5\n' })
  local burst_delay_ms = ((burst_final_hr or 0) - (lead_hr or 0)) / 1e6
  eq(burst_delay_ms >= 140, true)
  assert_no_extra_messages(watcher, 260, 'after-burst')

  -- Continuous edits spanning multiple 200 ms windows stream without starvation and deliver final state.
  child.lua([[
    local step = 0
    local timer = assert(vim.uv.new_timer())
    _G._stream_timer = timer
    timer:start(0, 40, vim.schedule_wrap(function()
      step = step + 1
      vim.api.nvim_buf_set_lines(_G._tbuf, 0, -1, false, { 'stream-' .. tostring(step) })
      if step >= 15 then
        timer:stop()
        timer:close()
        _G._stream_timer = nil
      end
    end))
  ]])

  ---@type string[]
  local stream_frames = {}
  local stream_ok = vim.wait(3000, function()
    local msg = watcher.recv_file_update(50)
    if msg then
      stream_frames[#stream_frames + 1] = msg.contents
      if msg.contents == 'stream-15\n' then
        return true
      end
    end
    return false
  end, 5)
  eq(stream_ok, true)
  eq(stream_frames[#stream_frames], 'stream-15\n')
  eq(#stream_frames >= 2, true)
  eq(#stream_frames < 15, true)
  assert_no_extra_messages(watcher, 260, 'after-stream')
end

-- 6. Buffer lifecycle autocmds & watch transitions (duplicate-listener prevention)
T['handles BufReadPost, BufFilePost, and BufDelete/BufUnload lifecycle autocmds'] = function()
  local dir = make_temp_dir()
  local opened_path = dir .. '/opened.txt'
  local renamed_path = dir .. '/renamed.txt'
  local away_path = dir .. '/away.log'
  local unload_path = dir .. '/unload.txt'
  local delete_path = dir .. '/delete.txt'
  write_bytes(opened_path, 'from-disk\n')
  write_bytes(unload_path, 'to-unload\n')
  write_bytes(delete_path, 'to-delete\n')

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })
  local watcher = connect_watcher(port)
  watcher.watch('opened.txt')
  watcher.watch('renamed.txt')
  watcher.watch('unload.txt')
  watcher.watch('delete.txt')
  watcher.echo('watches-ready')

  -- BufReadPost: opening a matching file from disk relays disk contents and subsequent edits.
  child.cmd('edit ' .. vim.fn.fnameescape(opened_path))
  assert_file_update(watcher.recv_file_update(), 'opened.txt', 'from-disk\n')
  assert_no_extra_messages(watcher, 60, 'opened-initial')
  child.lua([[vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'after-open-edit' })]])
  assert_file_update(watcher.recv_file_update(), 'opened.txt', 'after-open-edit\n')
  assert_no_extra_messages(watcher, 60, 'opened-edit')

  -- BufFilePost: renaming an unnamed buffer into a watched suffix immediately relays.
  child.lua([[
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'unnamed-body' })
    _G._rename_buf = buf
  ]])
  assert_no_extra_messages(watcher, 60, 'before-rename')
  child.cmd('file ' .. vim.fn.fnameescape(renamed_path))
  assert_file_update(watcher.recv_file_update(), 'renamed.txt', 'unnamed-body\n')
  assert_no_extra_messages(watcher, 60, 'after-rename-in')
  child.lua([[vim.api.nvim_buf_set_lines(_G._rename_buf, 0, -1, false, { 'renamed-v2' })]])
  assert_file_update(watcher.recv_file_update(), 'renamed.txt', 'renamed-v2\n')
  assert_no_extra_messages(watcher, 60, 'after-rename-edit')

  -- BufFilePost: renaming away from watched suffix stops relaying.
  child.cmd('file ' .. vim.fn.fnameescape(away_path))
  child.lua([[vim.api.nvim_buf_set_lines(_G._rename_buf, 0, -1, false, { 'after-rename-away' })]])
  assert_no_extra_messages(watcher, 80, 'after-rename-away')

  -- BufUnload and BufDelete clean up cleanly with zero errors or relays.
  child.cmd('edit ' .. vim.fn.fnameescape(unload_path))
  assert_file_update(watcher.recv_file_update(), 'unload.txt', 'to-unload\n')
  child.lua([[_G._unload_buf = vim.api.nvim_get_current_buf()]])
  child.cmd('bunload!')
  eq(child.lua_get([[vim.v.errmsg]]), '')
  assert_no_extra_messages(watcher, 60, 'after-bunload')

  child.cmd('edit ' .. vim.fn.fnameescape(delete_path))
  assert_file_update(watcher.recv_file_update(), 'delete.txt', 'to-delete\n')
  child.cmd('bdelete!')
  eq(child.lua_get([[vim.v.errmsg]]), '')
  assert_no_extra_messages(watcher, 60, 'after-bdelete')
end

T['prevents duplicate listeners across UNWATCH/WATCH and WtrDisable/WtrEnable cycles'] = function()
  local dir = make_temp_dir()
  local file_path = dir .. '/dedup.txt'

  local port, child_pid = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })

  child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'v0' })
      _G._dbuf = buf
    ]],
    file_path
  ))

  local watcher = connect_watcher(port)
  watcher.watch('dedup.txt')
  assert_file_update(watcher.recv_file_update(), 'dedup.txt', 'v0\n')
  assert_no_extra_messages(watcher, 60, 'd-init')

  -- Cycle A: UNWATCH_FILE -> re-watch BEFORE any edit (dormant entry reused).
  watcher.unwatch('dedup.txt')
  watcher.echo('unwatched-a')
  watcher.watch('dedup.txt')
  assert_file_update(watcher.recv_file_update(), 'dedup.txt', 'v0\n')
  assert_no_extra_messages(watcher, 60, 'rewatched-a')
  child.lua([[vim.api.nvim_buf_set_lines(_G._dbuf, 0, -1, false, { 'v1' })]])
  assert_file_update(watcher.recv_file_update(), 'dedup.txt', 'v1\n')
  assert_no_extra_messages(watcher, 60, 'single-after-a')

  -- Cycle B: UNWATCH_FILE -> edit while unwatched (triggers on_lines self-detach) -> re-watch.
  watcher.unwatch('dedup.txt')
  watcher.echo('unwatched-b')
  child.lua([[vim.api.nvim_buf_set_lines(_G._dbuf, 0, -1, false, { 'v2-unwatched' })]])
  assert_no_extra_messages(watcher, 80, 'edit-while-unwatched')
  watcher.watch('dedup.txt')
  assert_file_update(watcher.recv_file_update(), 'dedup.txt', 'v2-unwatched\n')
  assert_no_extra_messages(watcher, 60, 'rewatched-b')
  child.lua([[vim.api.nvim_buf_set_lines(_G._dbuf, 0, -1, false, { 'v3' })]])
  assert_file_update(watcher.recv_file_update(), 'dedup.txt', 'v3\n')
  assert_no_extra_messages(watcher, 60, 'single-after-b')

  -- Cycle C: WtrDisable -> WtrEnable WITHOUT editing buffer in between.
  child.cmd('WtrDisable')
  eq(watcher.wait_closed(1000), true)
  watcher.close()

  child.cmd('WtrEnable')
  local port2 = get_child_port()
  wait_status_with_editor(port2, 1, child_pid)

  local watcher2 = connect_watcher(port2)
  watcher2.watch('dedup.txt')
  assert_file_update(watcher2.recv_file_update(), 'dedup.txt', 'v3\n')
  assert_no_extra_messages(watcher2, 60, 'rewatched-c')
  child.lua([[vim.api.nvim_buf_set_lines(_G._dbuf, 0, -1, false, { 'v4' })]])
  assert_file_update(watcher2.recv_file_update(), 'dedup.txt', 'v4\n')
  assert_no_extra_messages(watcher2, 60, 'single-after-c')
end

-- 7. Buffer reloads (:edit! and :checktime)
T['relays disk reloads via :edit! and :checktime autoread and keeps relaying edits'] = function()
  local dir = make_temp_dir()
  local edit_path = dir .. '/reload_edit.txt'
  local check_path = dir .. '/reload_check.txt'
  write_bytes(edit_path, 'edit-initial\n')
  write_bytes(check_path, 'check-initial\n')

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })
  child.lua([[vim.o.autoread = true]])

  local watcher = connect_watcher(port)
  watcher.watch('reload_edit.txt')
  watcher.watch('reload_check.txt')
  watcher.echo('reload-watches')

  -- :edit! (on_detach + BufReadPost)
  child.cmd('edit ' .. vim.fn.fnameescape(edit_path))
  assert_file_update(watcher.recv_file_update(), 'reload_edit.txt', 'edit-initial\n')
  assert_no_extra_messages(watcher, 60, 'edit-open')

  write_bytes(edit_path, 'edit-from-disk-reloaded\n')
  child.cmd('edit!')
  assert_file_update(watcher.recv_file_update(), 'reload_edit.txt', 'edit-from-disk-reloaded\n')
  assert_no_extra_messages(watcher, 60, 'edit-bang')

  child.lua([[vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'edit-after-reload' })]])
  assert_file_update(watcher.recv_file_update(), 'reload_edit.txt', 'edit-after-reload\n')
  assert_no_extra_messages(watcher, 60, 'edit-post-reload')

  -- :checktime (autoread -> BufReadPost + on_reload)
  child.cmd('edit ' .. vim.fn.fnameescape(check_path))
  assert_file_update(watcher.recv_file_update(), 'reload_check.txt', 'check-initial\n')
  assert_no_extra_messages(watcher, 60, 'check-open')

  write_bytes(check_path, 'check-reloaded-externally-longer-content\n')
  local future = os.time() + 2
  vim.uv.fs_utime(check_path, future, future)
  child.cmd('checktime')
  assert_file_update(watcher.recv_file_update(), 'reload_check.txt', 'check-reloaded-externally-longer-content\n')
  assert_no_extra_messages(watcher, 60, 'check-after-reload')

  child.lua([[vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'check-after-nvim-edit' })]])
  assert_file_update(watcher.recv_file_update(), 'reload_check.txt', 'check-after-nvim-edit\n')
  assert_no_extra_messages(watcher, 60, 'check-post-edit')
end

-- 8. Teardown & reload lifecycle
T['handles rapid WtrEnable/WtrDisable mid-connect cleanly'] = function()
  local res = child.lua_get([[(function()
    require('websocket-text-relay').setup({ host = '127.0.0.1', port = 0 })
    vim.cmd('WtrEnable')
    vim.cmd('WtrDisable')
    local immediate_enabled = require('websocket-text-relay.editor.relay-manager').is_enabled()
    local immediate_relay = require('websocket-text-relay.editor.editor-relay').is_running()
    local immediate_autocmds = #vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelayEditor' })
    vim.wait(60, function()
      return false
    end, 10)
    return {
      errmsg = vim.v.errmsg,
      enabled = immediate_enabled,
      relay_running = immediate_relay,
      autocmds = immediate_autocmds,
      after_enabled = require('websocket-text-relay.editor.relay-manager').is_enabled(),
      after_relay = require('websocket-text-relay.editor.editor-relay').is_running(),
    }
  end)()]])

  eq(res.errmsg, '')
  eq(res.enabled, false)
  eq(res.relay_running, false)
  eq(res.autocmds, 0)
  eq(res.after_enabled, false)
  eq(res.after_relay, false)
end

T['WtrReload restarts server, reconnects host editor, and resumes relaying'] = function()
  local dir = make_temp_dir()
  local file_path = dir .. '/reload_cmd.txt'
  local port, child_pid = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 30 })

  child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'before-reload' })
      _G._rbuf = buf
    ]],
    file_path
  ))

  local watcher1 = connect_watcher(port)
  watcher1.watch('reload_cmd.txt')
  assert_file_update(watcher1.recv_file_update(), 'reload_cmd.txt', 'before-reload\n')

  child.cmd('WtrReload')
  eq(watcher1.wait_closed(1000), true)
  watcher1.close()

  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
  local new_port = get_child_port()
  wait_status_with_editor(new_port, 1, child_pid)

  local watcher2 = connect_watcher(new_port)
  watcher2.watch('reload_cmd.txt')
  assert_file_update(watcher2.recv_file_update(), 'reload_cmd.txt', 'before-reload\n')
  assert_no_extra_messages(watcher2, 60, 'reload-initial')

  child.lua([[vim.api.nvim_buf_set_lines(_G._rbuf, 0, -1, false, { 'after-reload' })]])
  assert_file_update(watcher2.recv_file_update(), 'reload_cmd.txt', 'after-reload\n')
  assert_no_extra_messages(watcher2, 60, 'reload-edit')
end

T['VimLeavePre exits quickly with active watched buffer and pending throttle timer'] = function()
  local dir = make_temp_dir()
  local file_path = dir .. '/exit.txt'

  local port = enable_and_wait_editor({ host = '127.0.0.1', updates_per_second = 1 }) -- 1000 ms cooldown

  child.lua(string.format(
    [[
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, %q)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'exit-0' })
      _G._ebuf = buf
    ]],
    file_path
  ))

  local watcher = connect_watcher(port)
  watcher.watch('exit.txt')
  assert_file_update(watcher.recv_file_update(), 'exit.txt', 'exit-0\n')

  -- Leading edge edit starts a 1000 ms cooldown; second edit queues a pending trailing timer.
  child.lua([[vim.api.nvim_buf_set_lines(_G._ebuf, 0, -1, false, { 'exit-1' })]])
  assert_file_update(watcher.recv_file_update(), 'exit.txt', 'exit-1\n')
  child.lua([[vim.api.nvim_buf_set_lines(_G._ebuf, 0, -1, false, { 'exit-2-pending' })]])

  local t0 = vim.uv.hrtime()
  child.stop()
  child_stopped = true
  local stop_ms = (vim.uv.hrtime() - t0) / 1e6

  eq(stop_ms < 1000, true)
  eq(watcher.wait_closed(1000), true)
end

return T
