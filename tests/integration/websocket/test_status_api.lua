local bit = require('bit')
local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

local API_INIT = 0x01
local API_WATCH_FILE = 0x02
local API_UNWATCH_FILE = 0x03
local API_WATCHED_FILES_EMPTY = string.char(0x21, 0x00, 0x00)
local API_ECHO_REQUEST = string.char(0xFC)
local API_ECHO_RESPONSE = string.char(0xFD)
local API_LOG_ERROR = string.char(0x22, 0x03)

local SCHEMA_PATH = 'schemas/status.schema.json'

---@type integer
local port = 0

---@type table<string, any>
local status_schema = {}

---@class StatusTestWsClient
---@field send fun(opcode: integer, payload: string, fin?: boolean)
---@field recv_frame fun(timeout_ms?: integer): WtrWsFrame?
---@field echo fun(tag?: string)
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()
---@field handshake_response string

---@type StatusTestWsClient[]
local active_clients = {}

---Load and decode a JSON file from disk.
---@param path string
---@return table<string, any>
local function load_json_file(path)
  local lines = vim.fn.readfile(path)
  if #lines == 0 then
    error('JSON file is empty or unreadable: ' .. path)
  end
  local decoded = vim.json.decode(table.concat(lines, '\n'))
  if type(decoded) ~= 'table' then
    error('JSON file did not decode to an object: ' .. path)
  end
  return decoded
end

---Resolve a local JSON Pointer `$ref` (e.g. `#/$defs/client`) inside `root`.
---@param root table<string, any>
---@param ref string
---@return table<string, any>?
local function resolve_ref(root, ref)
  if not vim.startswith(ref, '#/') then
    return nil
  end
  ---@type any
  local current = root
  for segment in ref:sub(3):gmatch('[^/]+') do
    local key = segment:gsub('~1', '/'):gsub('~0', '~')
    if type(current) ~= 'table' then
      return nil
    end
    current = current[key]
  end
  if type(current) ~= 'table' then
    return nil
  end
  return current
end

---Validate a decoded JSON value against a JSON Schema (Draft 2020-12 subset used by status.schema.json).
---@param root table<string, any>
---@param schema table<string, any>
---@param val any
---@param path string
---@return boolean ok
---@return string? err
local function validate_schema(root, schema, val, path)
  local ref = schema['$ref']
  if type(ref) == 'string' then
    local target = resolve_ref(root, ref)
    if not target then
      return false, path .. ': unresolved $ref ' .. ref
    end
    return validate_schema(root, target, val, path)
  end

  local expected_type = schema.type
  if expected_type == 'object' then
    if type(val) ~= 'table' or vim.islist(val) then
      return false, path .. ': expected object'
    end

    local required = schema.required
    if type(required) == 'table' then
      for i = 1, #required do
        local key = required[i]
        if type(key) == 'string' and val[key] == nil then
          return false, path .. ': missing required property ' .. key
        end
      end
    end

    local properties = type(schema.properties) == 'table' and schema.properties or {}
    if schema.additionalProperties == false then
      for k in pairs(val) do
        if properties[k] == nil then
          return false, path .. ': unexpected property ' .. tostring(k)
        end
      end
    end

    for k, prop_schema in pairs(properties) do
      if val[k] ~= nil and type(prop_schema) == 'table' then
        local ok, err = validate_schema(root, prop_schema, val[k], path .. '.' .. tostring(k))
        if not ok then
          return false, err
        end
      end
    end

    return true, nil
  elseif expected_type == 'array' then
    if type(val) ~= 'table' or not vim.islist(val) then
      return false, path .. ': expected array'
    end

    if schema.uniqueItems == true then
      ---@type table<any, boolean>
      local seen = {}
      for i = 1, #val do
        local item = val[i]
        if type(item) == 'string' or type(item) == 'number' or type(item) == 'boolean' then
          if seen[item] then
            return false, path .. ': array contains duplicate item (uniqueItems)'
          end
          seen[item] = true
        end
      end
    end

    local item_schema = schema.items
    if type(item_schema) == 'table' then
      for i = 1, #val do
        local ok, err = validate_schema(root, item_schema, val[i], path .. '[' .. tostring(i) .. ']')
        if not ok then
          return false, err
        end
      end
    end

    return true, nil
  elseif expected_type == 'string' then
    if type(val) ~= 'string' then
      return false, path .. ': expected string'
    end
    if type(schema.minLength) == 'number' and #val < schema.minLength then
      return false, path .. ': string shorter than minLength ' .. tostring(schema.minLength)
    end
    if type(schema.maxLength) == 'number' and vim.fn.strchars(val) > schema.maxLength then
      return false, path .. ': string exceeds maxLength ' .. tostring(schema.maxLength)
    end
    return true, nil
  elseif expected_type == 'boolean' then
    if type(val) ~= 'boolean' then
      return false, path .. ': expected boolean'
    end
    return true, nil
  elseif expected_type == 'integer' then
    if type(val) ~= 'number' or val ~= math.floor(val) or val ~= val or val == math.huge or val == -math.huge then
      return false, path .. ': expected integer'
    end
    if type(schema.minimum) == 'number' and val < schema.minimum then
      return false, path .. ': integer below minimum ' .. tostring(schema.minimum)
    end
    if type(schema.maximum) == 'number' and val > schema.maximum then
      return false, path .. ': integer above maximum ' .. tostring(schema.maximum)
    end
    return true, nil
  elseif expected_type == 'number' then
    if type(val) ~= 'number' or val ~= val or val == math.huge or val == -math.huge then
      return false, path .. ': expected number'
    end
    if type(schema.minimum) == 'number' and val < schema.minimum then
      return false, path .. ': number below minimum ' .. tostring(schema.minimum)
    end
    if type(schema.maximum) == 'number' and val > schema.maximum then
      return false, path .. ': number above maximum ' .. tostring(schema.maximum)
    end
    return true, nil
  end

  return true, nil
end

---Assert that a decoded status payload conforms to `schemas/status.schema.json`.
---@param payload any
local function assert_valid_status(payload)
  local ok, err = validate_schema(status_schema, status_schema, payload, '$')
  if not ok then
    error('status schema validation failed: ' .. (err or 'unknown error'))
  end
end

---Encode an unsigned 32-bit integer as 4 big-endian bytes.
---@param value integer
---@return string
local function u32_be(value)
  local hi16 = math.floor(value / 65536)
  local lo16 = value - hi16 * 65536
  return string.char(math.floor(hi16 / 256) % 256, hi16 % 256, math.floor(lo16 / 256) % 256, lo16 % 256)
end

---Build a binary INIT payload.
---@param is_editor integer
---@param pid integer
---@param name? string
---@return string
local function make_init_payload(is_editor, pid, name)
  return string.char(API_INIT, is_editor) .. u32_be(pid) .. (name or '')
end

---Build a binary WATCH_FILE payload.
---@param ends_with string
---@return string
local function make_watch_file_payload(ends_with)
  return string.char(API_WATCH_FILE) .. ends_with
end

---Build a binary UNWATCH_FILE payload.
---@param ends_with string
---@return string
local function make_unwatch_file_payload(ends_with)
  return string.char(API_UNWATCH_FILE) .. ends_with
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

---Send a raw HTTP request to `127.0.0.1:<port>` and wait for EOF.
---@param method string
---@param target string
---@param headers? string[]
---@return { complete: boolean, status_line: string, body: string, raw: string, decoded: any }
local function http_request(method, target, headers)
  local lines = {
    method .. ' ' .. target .. ' HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
  }
  if headers then
    for i = 1, #headers do
      lines[#lines + 1] = headers[i]
    end
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = ''
  local raw_req = table.concat(lines, '\r\n')

  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local received = ''
  local done = false

  client:connect('127.0.0.1', port, function(connect_err)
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

  local status_line = received:match('^([^\r\n]+)') or ''
  local sep = received:find('\r\n\r\n', 1, true)
  local body = sep and received:sub(sep + 4) or ''
  ---@type any
  local decoded = nil
  if body ~= '' then
    local ok, value = pcall(vim.json.decode, body)
    if ok then
      decoded = value
    end
  end
  return {
    complete = done,
    status_line = status_line,
    body = body,
    raw = received,
    decoded = decoded,
  }
end

---Fetch `GET /status` and assert response status, headers, and schema conformance.
---@return { complete: boolean, status_line: string, body: string, raw: string, decoded: table<string, any> }
local function get_status()
  local res = http_request('GET', '/status')
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 200 OK')
  eq(res.raw:find('Content-Type: application/json; charset=utf-8\r\n', 1, true) ~= nil, true)
  eq(res.raw:find('Cache-Control: no-store\r\n', 1, true) ~= nil, true)
  eq(res.body:find('"pid":0', 1, true), nil)
  eq(res.body:find('"pid":null', 1, true), nil)
  assert_valid_status(res.decoded)
  ---@cast res { complete: boolean, status_line: string, body: string, raw: string, decoded: table<string, any> }
  return res
end

---Poll `GET /status` until `predicate(res.decoded)` returns true or timeout expires.
---@param predicate fun(decoded: table<string, any>): boolean
---@param timeout_ms? integer
---@return { complete: boolean, status_line: string, body: string, raw: string, decoded: table<string, any> }
local function wait_status(predicate, timeout_ms)
  ---@type { complete: boolean, status_line: string, body: string, raw: string, decoded: table<string, any> }?
  local last = nil
  local matched = vim.wait(timeout_ms or 2000, function()
    local res = get_status()
    last = res
    return predicate(res.decoded)
  end, 15)
  eq(matched, true)
  assert(last ~= nil, 'wait_status did not fetch any status response')
  return last
end

---Connect a test WebSocket client to `127.0.0.1:<port>` and track it for cleanup.
---@param sync_echo? boolean When true, synchronize with an ECHO_REQUEST -> ECHO_RESPONSE barrier.
---@return StatusTestWsClient
local function connect_ws(sync_echo)
  local tcp = assert(vim.uv.new_tcp(), 'failed to create client tcp handle')
  local raw_buf = ''
  local upgraded = false
  local closed = false
  local handshake_response = ''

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

  tcp:connect('127.0.0.1', port, function(connect_err)
    assert(not connect_err, 'failed to connect test ws client')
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
  end, 10)
  assert(ok and upgraded, 'WebSocket upgrade did not complete')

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
    end, 10)
    return decoded
  end

  ---@type StatusTestWsClient
  local client = {
    handshake_response = handshake_response,
    send = send,
    recv_frame = recv_frame,
    echo = function(tag)
      local body = tag or 'sync'
      send(0x2, API_ECHO_REQUEST .. body)
      local frame = recv_frame(2000)
      eq(frame ~= nil, true)
      ---@cast frame WtrWsFrame
      eq(frame.opcode, 0x2)
      eq(frame.payload, API_ECHO_RESPONSE .. body)
    end,
    wait_closed = function(timeout_ms)
      local is_closed = vim.wait(timeout_ms or 2000, function()
        return closed
      end, 10)
      return is_closed
    end,
    close = function()
      closed = true
      if not tcp:is_closing() then
        tcp:read_stop()
        tcp:close()
      end
    end,
  }

  active_clients[#active_clients + 1] = client
  if sync_echo then
    client.echo('connect-sync')
  end
  return client
end

---Start (or restart) the child Neovim server on an ephemeral port.
local function start_child_server()
  child.lua([[require('websocket-text-relay').setup({ port = 0 })]])
  child.lua([[
    local options = require('websocket-text-relay.options')
    local server_thread = require('websocket-text-relay.websocket.server-thread')
    local bound_port, err = server_thread.start(options.opts)
    if not bound_port then
      error(err or 'child ws-server failed to start')
    end
  ]])
  local bound = child.lua_get([[require('websocket-text-relay.websocket.server-thread').get_port()]])
  assert(type(bound) == 'number' and bound > 0, 'child ws-server failed to bind ephemeral port')
  port = math.floor(bound)
end

local function close_all_clients()
  for i = #active_clients, 1, -1 do
    active_clients[i].close()
    active_clients[i] = nil
  end
end

local T = MiniTest.new_set({
  hooks = {
    pre_once = function()
      status_schema = load_json_file(SCHEMA_PATH)
    end,
    pre_case = function()
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
      start_child_server()
    end,
    post_case = function()
      close_all_clients()
      pcall(function()
        child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
      end)
      pcall(child.stop)
    end,
  },
})

---@param client StatusTestWsClient
---@param expected_payload? string
local function expect_watched_files(client, expected_payload)
  local wf = client.recv_frame(2000)
  eq(wf ~= nil, true)
  ---@cast wf WtrWsFrame
  eq(wf.opcode, 0x2)
  eq(wf.payload, expected_payload or API_WATCHED_FILES_EMPTY)
end

T['schema document metadata and validator reject malformed payloads'] = function()
  eq(status_schema['$schema'], 'https://json-schema.org/draft/2020-12/schema')
  eq(status_schema['$id'], 'https://github.com/niels4/websocket-text-relay.nvim/schemas/status.schema.json')
  eq(status_schema.title, 'WtrStatusResponse')
  eq(type(status_schema.properties), 'table')
  eq(status_schema.properties.server ~= nil, true)
  eq(status_schema.properties.watchedFiles ~= nil, true)
  eq(status_schema.properties.clients ~= nil, true)
  eq(type(status_schema['$defs']), 'table')
  eq(status_schema['$defs'].client ~= nil, true)

  -- Baseline valid payload passes
  local valid_ok = validate_schema(status_schema, status_schema, {
    server = { pid = 100 },
    watchedFiles = {},
    clients = { { id = 1, name = 'Neovim', isEditor = true, pid = 42, watchedFiles = {} } },
  }, '$')
  eq(valid_ok, true)

  local invalid_cases = {
    {
      name = 'extra top-level status',
      payload = { status = 'ok', server = { pid = 100 }, watchedFiles = {}, clients = {} },
      expected_err = 'unexpected property status',
    },
    {
      name = 'snake_case is_editor',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', is_editor = false, watchedFiles = {} } },
      },
      expected_err = 'missing required property isEditor',
    },
    {
      name = 'client pid = 0',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, pid = 0, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].pid: integer below minimum 1',
    },
    {
      name = 'server pid = 0',
      payload = { server = { pid = 0 }, watchedFiles = {}, clients = {} },
      expected_err = '$.server.pid: integer below minimum 1',
    },
    {
      name = 'client pid = null',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, pid = vim.NIL, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].pid: expected integer',
    },
    {
      name = 'server pid = null',
      payload = { server = { pid = vim.NIL }, watchedFiles = {}, clients = {} },
      expected_err = '$.server.pid: expected integer',
    },
    {
      name = 'client id = 0',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 0, name = '', isEditor = false, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].id: integer below minimum 1',
    },
    {
      name = 'missing server',
      payload = { watchedFiles = {}, clients = {} },
      expected_err = 'missing required property server',
    },
    {
      name = 'clients is empty object',
      payload = { server = { pid = 100 }, watchedFiles = {}, clients = vim.empty_dict() },
      expected_err = '$.clients: expected array',
    },
    {
      name = 'clients is map',
      payload = { server = { pid = 100 }, watchedFiles = {}, clients = { a = 1 } },
      expected_err = '$.clients: expected array',
    },
    {
      name = 'name exceeds 256 characters',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = string.rep('a', 257), isEditor = false, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].name: string exceeds maxLength 256',
    },
    {
      name = 'client pid exceeds u32 max',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, pid = 4294967296, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].pid: integer above maximum 4294967295',
    },
    {
      name = 'server pid is float',
      payload = { server = { pid = 12.5 }, watchedFiles = {}, clients = {} },
      expected_err = '$.server.pid: expected integer',
    },
    {
      name = 'client pid is float',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, pid = 12.5, watchedFiles = {} } },
      },
      expected_err = '$.clients[1].pid: expected integer',
    },
    {
      name = 'missing root watchedFiles',
      payload = { server = { pid = 100 }, clients = {} },
      expected_err = 'missing required property watchedFiles',
    },
    {
      name = 'missing client watchedFiles',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false } },
      },
      expected_err = '$.clients[1]: missing required property watchedFiles',
    },
    {
      name = 'snake_case watched_files on root',
      payload = { server = { pid = 100 }, watchedFiles = {}, watched_files = {}, clients = {} },
      expected_err = '$: unexpected property watched_files',
    },
    {
      name = 'snake_case watched_files on client',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = {}, watched_files = {} } },
      },
      expected_err = '$.clients[1]: unexpected property watched_files',
    },
    {
      name = 'empty string item in root watchedFiles',
      payload = { server = { pid = 100 }, watchedFiles = { '' }, clients = {} },
      expected_err = '$.watchedFiles[1]: string shorter than minLength 1',
    },
    {
      name = 'empty string item in client watchedFiles',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = { '' } } },
      },
      expected_err = '$.clients[1].watchedFiles[1]: string shorter than minLength 1',
    },
    {
      name = 'root watchedFiles item exceeds 1024 chars',
      payload = { server = { pid = 100 }, watchedFiles = { string.rep('a', 1025) }, clients = {} },
      expected_err = '$.watchedFiles[1]: string exceeds maxLength 1024',
    },
    {
      name = 'client watchedFiles item exceeds 1024 chars',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = { string.rep('a', 1025) } } },
      },
      expected_err = '$.clients[1].watchedFiles[1]: string exceeds maxLength 1024',
    },
    {
      name = 'duplicate item in root watchedFiles',
      payload = { server = { pid = 100 }, watchedFiles = { 'app.js', 'app.js' }, clients = {} },
      expected_err = '$.watchedFiles: array contains duplicate item (uniqueItems)',
    },
    {
      name = 'duplicate item in client watchedFiles',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = { 'app.js', 'app.js' } } },
      },
      expected_err = '$.clients[1].watchedFiles: array contains duplicate item (uniqueItems)',
    },
    {
      name = 'non-string item in root watchedFiles',
      payload = { server = { pid = 100 }, watchedFiles = { 123 }, clients = {} },
      expected_err = '$.watchedFiles[1]: expected string',
    },
    {
      name = 'non-string item in client watchedFiles',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = { true } } },
      },
      expected_err = '$.clients[1].watchedFiles[1]: expected string',
    },
    {
      name = 'map instead of array for root watchedFiles',
      payload = { server = { pid = 100 }, watchedFiles = { a = 'b' }, clients = {} },
      expected_err = '$.watchedFiles: expected array',
    },
    {
      name = 'map instead of array for client watchedFiles',
      payload = {
        server = { pid = 100 },
        watchedFiles = {},
        clients = { { id = 1, name = '', isEditor = false, watchedFiles = { a = 'b' } } },
      },
      expected_err = '$.clients[1].watchedFiles: expected array',
    },
  }

  for i = 1, #invalid_cases do
    local case = invalid_cases[i]
    local ok, err = validate_schema(status_schema, status_schema, case.payload, '$')
    if ok then
      error('schema validator unexpectedly accepted: ' .. case.name)
    end
    eq(type(err) == 'string' and err:find(case.expected_err, 1, true) ~= nil, true)
  end
end

T['empty state returns server pid and raw empty clients array'] = function()
  local child_pid = child.lua_get('math.floor(vim.uv.os_getpid())')
  local res = get_status()
  eq(res.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
  eq(res.body:find('"clients":[]', 1, true) ~= nil, true)
  eq(res.decoded, { server = { pid = child_pid }, watchedFiles = {}, clients = {} })
end

T['uninitialized WebSocket client appears without pid field'] = function()
  connect_ws(false)
  local res = wait_status(function(decoded)
    return #decoded.clients == 1
  end)
  eq(res.decoded.watchedFiles, {})
  eq(res.decoded.clients, {
    { id = 1, name = '', isEditor = false, watchedFiles = {} },
  })
  eq(res.decoded.clients[1].pid, nil)
end

T['editor INIT with pid > 0 and watcher INIT with pid = 0'] = function()
  local editor = connect_ws(true)
  local watcher = connect_ws(true)

  editor.send(0x2, make_init_payload(1, 12345, 'Neovim'))
  expect_watched_files(editor)
  editor.echo('editor-init')

  watcher.send(0x2, make_init_payload(0, 0, 'Browser'))
  watcher.echo('watcher-init')

  local res = get_status()
  eq(res.decoded.watchedFiles, {})
  eq(res.decoded.clients, {
    { id = 1, name = 'Neovim', isEditor = true, pid = 12345, watchedFiles = {} },
    { id = 2, name = 'Browser', isEditor = false, watchedFiles = {} },
  })
  eq(res.decoded.clients[2].pid, nil)
end

T['high-bit unsigned u32 pid and multibyte UTF-8 name'] = function()
  local c1 = connect_ws(true)
  local c2 = connect_ws(true)

  local utf8_name = 'neovim-日本語-🚀'
  c1.send(0x2, make_init_payload(1, 0x80000000, 'high-bit'))
  expect_watched_files(c1)
  c1.echo('c1-init')

  c2.send(0x2, make_init_payload(1, 0xFFFFFFFF, utf8_name))
  expect_watched_files(c2)
  c2.echo('c2-init')

  local res = get_status()
  eq(res.decoded.watchedFiles, {})
  eq(res.decoded.clients, {
    { id = 1, name = 'high-bit', isEditor = true, pid = 2147483648, watchedFiles = {} },
    { id = 2, name = utf8_name, isEditor = true, pid = 4294967295, watchedFiles = {} },
  })
end

T['repeat valid INIT updates in place and pid = 0 clears pid'] = function()
  local ws = connect_ws(true)

  ws.send(0x2, make_init_payload(1, 5555, 'First'))
  expect_watched_files(ws)
  ws.echo('init-1')
  eq(get_status().decoded.clients, {
    { id = 1, name = 'First', isEditor = true, pid = 5555, watchedFiles = {} },
  })

  ws.send(0x2, make_init_payload(0, 9999, 'Second'))
  ws.echo('init-2')
  eq(get_status().decoded.clients, {
    { id = 1, name = 'Second', isEditor = false, pid = 9999, watchedFiles = {} },
  })

  ws.send(0x2, make_init_payload(1, 0, 'Cleared'))
  expect_watched_files(ws)
  ws.echo('init-3')
  local cleared = get_status()
  eq(cleared.decoded.clients, {
    { id = 1, name = 'Cleared', isEditor = true, watchedFiles = {} },
  })
  eq(cleared.decoded.clients[1].pid, nil)

  ws.send(0x2, make_init_payload(0, 0, ''))
  ws.echo('init-4')
  local emptied = get_status()
  eq(emptied.decoded.clients, {
    { id = 1, name = '', isEditor = false, watchedFiles = {} },
  })
  eq(emptied.decoded.clients[1].pid, nil)
end

T['malformed INIT returns LOG(ERROR) and preserves existing state'] = function()
  local ws = connect_ws(true)

  ws.send(0x2, make_init_payload(1, 4242, 'Stable'))
  expect_watched_files(ws)
  ws.echo('valid-init')
  local baseline = get_status().decoded.clients
  eq(baseline, {
    { id = 1, name = 'Stable', isEditor = true, pid = 4242, watchedFiles = {} },
  })

  local malformed_payloads = {
    string.char(API_INIT),
    string.char(API_INIT, 1),
    string.char(API_INIT, 1, 0, 0, 1),
    make_init_payload(2, 100, 'bad-flag'),
    make_init_payload(1, 100, string.rep('x', 257)),
    make_init_payload(1, 100, 'null\x00byte'),
    make_init_payload(1, 100, 'bad\xFFutf8'),
  }

  for i = 1, #malformed_payloads do
    ws.send(0x2, malformed_payloads[i])
    local err_frame = ws.recv_frame(2000)
    eq(err_frame ~= nil, true)
    ---@cast err_frame WtrWsFrame
    eq(err_frame.opcode, 0x2)
    eq(vim.startswith(err_frame.payload, API_LOG_ERROR), true)
    ws.echo('still-open-' .. tostring(i))
    eq(get_status().decoded.clients, baseline)
  end
end

T['monotonic ids, ascending sort, and disconnect cleanup'] = function()
  local c1 = connect_ws(true)
  local c2 = connect_ws(true)
  local c3 = connect_ws(true)

  c1.send(0x2, make_init_payload(1, 101, 'one'))
  expect_watched_files(c1)
  c1.echo('c1')
  c2.send(0x2, make_init_payload(0, 0, 'two'))
  c2.echo('c2')
  c3.send(0x2, make_init_payload(1, 103, 'three'))
  expect_watched_files(c3)
  c3.echo('c3')

  eq(get_status().decoded.clients, {
    { id = 1, name = 'one', isEditor = true, pid = 101, watchedFiles = {} },
    { id = 2, name = 'two', isEditor = false, watchedFiles = {} },
    { id = 3, name = 'three', isEditor = true, pid = 103, watchedFiles = {} },
  })

  -- Clean WebSocket close for client 2
  c2.send(0x8, string.char(0x03, 0xe8))
  local close_frame = c2.recv_frame(2000)
  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  eq(c2.wait_closed(2000), true)
  c2.close()

  -- Abrupt TCP close for client 1
  c1.close()

  wait_status(function(decoded)
    return #decoded.clients == 1 and decoded.clients[1].id == 3
  end)

  -- New client gets monotonic id 4 (never reuses 1 or 2)
  local c4 = connect_ws(true)
  c4.send(0x2, make_init_payload(0, 0, 'four'))
  c4.echo('c4')

  local res = get_status()
  eq(res.decoded.clients, {
    { id = 3, name = 'three', isEditor = true, pid = 103, watchedFiles = {} },
    { id = 4, name = 'four', isEditor = false, watchedFiles = {} },
  })
end

T['server restart resets clients and restarts ids at 1'] = function()
  local c1 = connect_ws(true)
  c1.send(0x2, make_init_payload(1, 111, 'before-restart'))
  expect_watched_files(c1)
  c1.echo('before')
  eq(get_status().decoded.clients, {
    { id = 1, name = 'before-restart', isEditor = true, pid = 111, watchedFiles = {} },
  })

  close_all_clients()
  child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
  start_child_server()

  local after_restart = get_status()
  eq(after_restart.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
  eq(after_restart.body:find('"clients":[]', 1, true) ~= nil, true)
  eq(after_restart.decoded.watchedFiles, {})
  eq(after_restart.decoded.clients, {})

  local c2 = connect_ws(true)
  c2.send(0x2, make_init_payload(0, 0, 'after-restart'))
  c2.echo('after')
  eq(get_status().decoded.clients, {
    { id = 1, name = 'after-restart', isEditor = false, watchedFiles = {} },
  })
end

T['watchedFiles shows verbatim per-client keys and normalized deduplicated root'] = function()
  local c1 = connect_ws(true)
  local c2 = connect_ws(true)

  c1.send(0x2, make_watch_file_payload('./app.js'))
  c1.send(0x2, make_watch_file_payload('src\\z.ts'))
  c1.send(0x2, make_watch_file_payload('app.js'))
  c1.echo('c1-watch')

  c2.send(0x2, make_watch_file_payload('src/z.ts'))
  c2.send(0x2, make_watch_file_payload('/a.lua'))
  c2.echo('c2-watch')

  local res = get_status()
  eq(res.decoded.watchedFiles, { 'a.lua', 'app.js', 'src/z.ts' })
  eq(res.decoded.clients, {
    { id = 1, name = '', isEditor = false, watchedFiles = { './app.js', 'app.js', 'src\\z.ts' } },
    { id = 2, name = '', isEditor = false, watchedFiles = { '/a.lua', 'src/z.ts' } },
  })
end

T['UNWATCH_FILE removes exact raw key and respects shared refcounts'] = function()
  local c1 = connect_ws(true)
  local c2 = connect_ws(true)

  c1.send(0x2, make_watch_file_payload('./app.js'))
  c1.send(0x2, make_watch_file_payload('src\\z.ts'))
  c1.send(0x2, make_watch_file_payload('app.js'))
  c1.echo('c1-watch')

  c2.send(0x2, make_watch_file_payload('src/z.ts'))
  c2.send(0x2, make_watch_file_payload('/a.lua'))
  c2.echo('c2-watch')

  c1.send(0x2, make_unwatch_file_payload('./app.js'))
  c1.echo('c1-unwatch-1')
  local step1 = get_status()
  eq(step1.decoded.watchedFiles, { 'a.lua', 'app.js', 'src/z.ts' })
  eq(step1.decoded.clients[1].watchedFiles, { 'app.js', 'src\\z.ts' })
  eq(step1.decoded.clients[2].watchedFiles, { '/a.lua', 'src/z.ts' })

  c1.send(0x2, make_unwatch_file_payload('app.js'))
  c1.echo('c1-unwatch-2')
  local step2 = get_status()
  eq(step2.decoded.watchedFiles, { 'a.lua', 'src/z.ts' })
  eq(step2.decoded.clients[1].watchedFiles, { 'src\\z.ts' })
  eq(step2.decoded.clients[2].watchedFiles, { '/a.lua', 'src/z.ts' })

  c1.send(0x2, make_unwatch_file_payload('src\\z.ts'))
  c1.echo('c1-unwatch-3')
  local step3 = get_status()
  eq(step3.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
  eq(step3.decoded.watchedFiles, { 'a.lua', 'src/z.ts' })
  eq(step3.decoded.clients[1].watchedFiles, {})
  eq(step3.decoded.clients[2].watchedFiles, { '/a.lua', 'src/z.ts' })
end

T['disconnect cleanup removes watches on clean close and abrupt TCP disconnect'] = function()
  local watcher_a = connect_ws(true)
  local watcher_b = connect_ws(true)

  watcher_a.send(0x2, make_watch_file_payload('clean.js'))
  watcher_a.send(0x2, make_watch_file_payload('shared.js'))
  watcher_a.echo('a-watch')

  watcher_b.send(0x2, make_watch_file_payload('shared.js'))
  watcher_b.send(0x2, make_watch_file_payload('abrupt.js'))
  watcher_b.echo('b-watch')

  local initial = get_status()
  eq(initial.decoded.watchedFiles, { 'abrupt.js', 'clean.js', 'shared.js' })

  -- Clean WebSocket close for Watcher A
  watcher_a.send(0x8, string.char(0x03, 0xe8))
  local close_frame = watcher_a.recv_frame(2000)
  eq(close_frame ~= nil, true)
  ---@cast close_frame WtrWsFrame
  eq(close_frame.opcode, 0x8)
  eq(watcher_a.wait_closed(2000), true)
  watcher_a.close()

  local after_clean = wait_status(function(decoded)
    return #decoded.clients == 1 and decoded.clients[1].id == 2
  end)
  eq(after_clean.decoded.watchedFiles, { 'abrupt.js', 'shared.js' })
  eq(after_clean.decoded.clients[1].watchedFiles, { 'abrupt.js', 'shared.js' })

  -- Abrupt TCP close for Watcher B
  watcher_b.close()

  local after_abrupt = wait_status(function(decoded)
    return #decoded.clients == 0
  end)
  eq(after_abrupt.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
  eq(after_abrupt.body:find('"clients":[]', 1, true) ~= nil, true)
  eq(after_abrupt.decoded.watchedFiles, {})
  eq(after_abrupt.decoded.clients, {})
end

T['server restart resets watchedFiles to empty array'] = function()
  local watcher = connect_ws(true)
  watcher.send(0x2, make_watch_file_payload('persist-check.js'))
  watcher.echo('watch')
  eq(get_status().decoded.watchedFiles, { 'persist-check.js' })

  close_all_clients()
  child.lua([[require('websocket-text-relay.websocket.server-thread').stop()]])
  start_child_server()

  local after_restart = get_status()
  eq(after_restart.body:find('"watchedFiles":[]', 1, true) ~= nil, true)
  eq(after_restart.body:find('"clients":[]', 1, true) ~= nil, true)
  eq(after_restart.decoded.watchedFiles, {})
  eq(after_restart.decoded.clients, {})
end

return T
