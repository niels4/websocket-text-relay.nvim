local bit = require('bit')
local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

-- C -> S api codes
local API_INIT = 0x01
local API_WATCH_FILE = 0x02
local API_UNWATCH_FILE = 0x03
local API_RELAY_FILE = 0x04
local API_ECHO_REQUEST = 0xFC

-- S -> C api codes
local API_FILE_UPDATE = 0x20
local API_WATCHED_FILES = 0x21
local API_LOG = 0x22
local API_REQUEST_FILE = 0x23
local API_ECHO_RESPONSE = 0xFD

local LOG_LEVEL_ERROR = 0x03
local SCHEMA_PATH = 'schemas/status.schema.json'

---@type integer
local port = 0

---@type table<string, any>
local status_schema = {}

---@class FileRelayWsFrame
---@field fin boolean
---@field opcode integer
---@field masked boolean
---@field payload string

---@class FileRelayWsClient
---@field send fun(opcode: integer, payload: string, fin?: boolean)
---@field send_binary fun(payload: string)
---@field send_raw fun(bytes: string)
---@field recv_frame fun(timeout_ms?: integer): FileRelayWsFrame?
---@field echo fun(tag?: string)
---@field wait_closed fun(timeout_ms?: integer): boolean
---@field close fun()
---@field handshake_response string

---@type FileRelayWsClient[]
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

---Encode an unsigned 16-bit integer as 2 big-endian bytes.
---@param value integer
---@return string
local function u16_be(value)
  return string.char(bit.band(bit.rshift(value, 8), 0xFF), bit.band(value, 0xFF))
end

---Read an unsigned 16-bit big-endian integer from `s` at 1-based byte offset `pos`.
---@param s string
---@param pos integer
---@return integer
local function read_u16_be(s, pos)
  local hi = s:byte(pos) or 0
  local lo = s:byte(pos + 1) or 0
  return bit.bor(bit.lshift(hi, 8), lo)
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
local function make_init(is_editor, pid, name)
  return string.char(API_INIT, is_editor) .. u32_be(pid) .. (name or '')
end

---Build a binary WATCH_FILE payload.
---@param ends_with string
---@return string
local function make_watch(ends_with)
  return string.char(API_WATCH_FILE) .. ends_with
end

---Build a binary UNWATCH_FILE payload.
---@param ends_with string
---@return string
local function make_unwatch(ends_with)
  return string.char(API_UNWATCH_FILE) .. ends_with
end

---Build a binary RELAY_FILE payload.
---@param file_name string
---@param contents string
---@return string
local function make_relay(file_name, contents)
  return string.char(API_RELAY_FILE) .. u16_be(#file_name) .. file_name .. contents
end

---Decode a WATCHED_FILES binary payload into a list of suffixes.
---@param payload string
---@return string[]
local function parse_watched_files(payload)
  eq(payload:byte(1), API_WATCHED_FILES)
  eq(#payload >= 3, true)
  local count = read_u16_be(payload, 2)
  local pos = 4
  ---@type string[]
  local files = {}
  for i = 1, count do
    eq(pos + 1 <= #payload, true)
    local len = read_u16_be(payload, pos)
    pos = pos + 2
    eq(pos + len - 1 <= #payload, true)
    files[i] = payload:sub(pos, pos + len - 1)
    pos = pos + len
  end
  eq(pos, #payload + 1)
  return files
end

---Decode a FILE_UPDATE binary payload into `(ends_with, contents)`.
---@param payload string
---@return string ends_with
---@return string contents
local function parse_file_update(payload)
  eq(payload:byte(1), API_FILE_UPDATE)
  eq(#payload >= 3, true)
  local len = read_u16_be(payload, 2)
  local name_end = 3 + len
  eq(name_end <= #payload, true)
  return payload:sub(4, name_end), payload:sub(name_end + 1)
end

---Decode a REQUEST_FILE binary payload into `ends_with`.
---@param payload string
---@return string
local function parse_request_file(payload)
  eq(payload:byte(1), API_REQUEST_FILE)
  return payload:sub(2)
end

---Encode a masked client-to-server WebSocket frame (RFC 6455 requires clients to mask).
---@param opcode integer
---@param payload string
---@param fin? boolean Defaults to `true`.
---@return string
local function encode_client_frame(opcode, payload, fin)
  local m1, m2, m3, m4 = 0x37, 0xFA, 0x21, 0x3D
  local len = #payload
  local fin_bit = fin == false and 0x00 or 0x80
  local b1 = bit.bor(fin_bit, bit.band(opcode, 0x0F))

  local header
  if len < 126 then
    header = string.char(b1, bit.bor(0x80, len), m1, m2, m3, m4)
  elseif len < 65536 then
    header = string.char(b1, bit.bor(0x80, 126), bit.band(bit.rshift(len, 8), 0xFF), bit.band(len, 0xFF), m1, m2, m3, m4)
  else
    header = string.char(
      b1,
      bit.bor(0x80, 127),
      0,
      0,
      0,
      0,
      bit.band(bit.rshift(len, 24), 0xFF),
      bit.band(bit.rshift(len, 16), 0xFF),
      bit.band(bit.rshift(len, 8), 0xFF),
      bit.band(len, 0xFF),
      m1,
      m2,
      m3,
      m4
    )
  end

  local mask = { m1, m2, m3, m4 }
  ---@type string[]
  local masked = {}
  for i = 1, len do
    local b = payload:byte(i) or 0
    local m = mask[((i - 1) % 4) + 1] or 0
    masked[i] = string.char(bit.bxor(b, m))
  end

  return header .. table.concat(masked)
end

---Decode a single RFC 6455 frame from the start of `buf` (handles 2-, 4-, and 10-byte lengths).
---Returns `(frame, next_index)` when a complete frame is available, or `(nil, nil)` when more bytes are needed.
---@param buf string
---@return FileRelayWsFrame? frame
---@return integer? next_index
local function decode_frame(buf)
  local buf_len = #buf
  if buf_len < 2 then
    return nil, nil
  end

  local b1 = buf:byte(1) or 0
  local b2 = buf:byte(2) or 0
  local fin = bit.band(b1, 0x80) ~= 0
  local opcode = bit.band(b1, 0x0F)
  local masked = bit.band(b2, 0x80) ~= 0
  local payload_len = bit.band(b2, 0x7F)
  local header_len = 2

  if payload_len == 126 then
    if buf_len < 4 then
      return nil, nil
    end
    local l1 = buf:byte(3) or 0
    local l2 = buf:byte(4) or 0
    payload_len = bit.bor(bit.lshift(l1, 8), l2)
    header_len = 4
  elseif payload_len == 127 then
    if buf_len < 10 then
      return nil, nil
    end
    local hi = ((buf:byte(3) or 0) * 16777216) + ((buf:byte(4) or 0) * 65536) + ((buf:byte(5) or 0) * 256) + (buf:byte(6) or 0)
    local lo = ((buf:byte(7) or 0) * 16777216) + ((buf:byte(8) or 0) * 65536) + ((buf:byte(9) or 0) * 256) + (buf:byte(10) or 0)
    payload_len = hi * 4294967296 + lo
    header_len = 10
  end

  local mask_offset = header_len + 1
  if masked then
    header_len = header_len + 4
  end

  local frame_end = header_len + payload_len
  if buf_len < frame_end then
    return nil, nil
  end

  local payload = buf:sub(header_len + 1, frame_end)
  if masked and payload_len > 0 then
    local mask = {
      buf:byte(mask_offset) or 0,
      buf:byte(mask_offset + 1) or 0,
      buf:byte(mask_offset + 2) or 0,
      buf:byte(mask_offset + 3) or 0,
    }
    ---@type string[]
    local out = {}
    for i = 1, payload_len do
      local b = payload:byte(i) or 0
      local m = mask[((i - 1) % 4) + 1] or 0
      out[i] = string.char(bit.bxor(b, m))
    end
    payload = table.concat(out)
  end

  return {
    fin = fin,
    opcode = opcode,
    masked = masked,
    payload = payload,
  }, frame_end + 1
end

---Send a raw HTTP request to `127.0.0.1:<port>` and wait for EOF.
---@param method string
---@param target string
---@return { complete: boolean, status_line: string, body: string, raw: string, decoded: any }
local function http_request(method, target)
  local raw_req = table.concat({
    method .. ' ' .. target .. ' HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    '',
    '',
  }, '\r\n')

  local client = assert(vim.uv.new_tcp(), 'failed to create tcp handle')
  local received = ''
  local done = false

  client:connect('127.0.0.1', port, function(connect_err)
    if connect_err then
      done = true
      if not client:is_closing() then
        client:close()
      end
      return
    end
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

---Fetch `GET /status` and assert HTTP 200 and JSON Schema conformance.
---@return table<string, any>
local function get_status()
  local res = http_request('GET', '/status')
  eq(res.complete, true)
  eq(res.status_line, 'HTTP/1.1 200 OK')
  assert_valid_status(res.decoded)
  return res.decoded
end

---Poll `GET /status` until `predicate(decoded)` returns true or timeout expires.
---@param predicate fun(decoded: table<string, any>): boolean
---@param timeout_ms? integer
---@return table<string, any>
local function wait_status(predicate, timeout_ms)
  ---@type table<string, any>?
  local last = nil
  local matched = vim.wait(timeout_ms or 2000, function()
    local decoded = get_status()
    last = decoded
    return predicate(decoded)
  end, 15)
  eq(matched, true)
  if last == nil then
    error('wait_status did not fetch any status response')
  end
  return last
end

---Connect a test WebSocket client to `127.0.0.1:<port>` and track it for cleanup.
---@param opts? { origin?: string, sync_echo?: boolean }
---@return FileRelayWsClient
local function connect_ws(opts)
  local tcp = assert(vim.uv.new_tcp(), 'failed to create client tcp handle')
  local raw_buf = ''
  local upgraded = false
  local closed = false
  local handshake_response = ''

  local lines = {
    'GET / HTTP/1.1',
    'Host: 127.0.0.1:' .. tostring(port),
    'Upgrade: websocket',
    'Connection: Upgrade',
    'Sec-WebSocket-Version: 13',
    'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
  }
  if opts and opts.origin then
    lines[#lines + 1] = 'Origin: ' .. opts.origin
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = ''
  local req = table.concat(lines, '\r\n')

  tcp:connect('127.0.0.1', port, function(connect_err)
    if connect_err then
      closed = true
      if not tcp:is_closing() then
        tcp:close()
      end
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
  end, 10)
  if not ok or not upgraded then
    error('WebSocket upgrade did not complete')
  end

  local function send(opcode, payload, fin)
    tcp:write(encode_client_frame(opcode, payload, fin))
  end

  local function recv_frame(timeout_ms)
    ---@type FileRelayWsFrame?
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

  ---@type FileRelayWsClient
  local client = {
    handshake_response = handshake_response,
    send = send,
    send_binary = function(payload)
      send(0x2, payload, true)
    end,
    send_raw = function(bytes)
      tcp:write(bytes)
    end,
    recv_frame = recv_frame,
    echo = function(tag)
      local body = tag or 'sync'
      send(0x2, string.char(API_ECHO_REQUEST) .. body, true)
      local frame = recv_frame(2000)
      eq(frame ~= nil, true)
      ---@cast frame FileRelayWsFrame
      eq(frame.opcode, 0x2)
      eq(frame.payload, string.char(API_ECHO_RESPONSE) .. body)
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
  if opts and opts.sync_echo then
    client.echo('connect-sync')
  end
  return client
end

---@param client FileRelayWsClient
---@param expected string[]
local function expect_watched_files(client, expected)
  local frame = client.recv_frame(2000)
  eq(frame ~= nil, true)
  ---@cast frame FileRelayWsFrame
  eq(frame.opcode, 0x2)
  eq(parse_watched_files(frame.payload), expected)
end

---@param client FileRelayWsClient
---@param expected_suffix string
local function expect_request_file(client, expected_suffix)
  local frame = client.recv_frame(2000)
  eq(frame ~= nil, true)
  ---@cast frame FileRelayWsFrame
  eq(frame.opcode, 0x2)
  eq(parse_request_file(frame.payload), expected_suffix)
end

---@param client FileRelayWsClient
---@param expected_ends_with string
---@param expected_contents string
local function expect_file_update(client, expected_ends_with, expected_contents)
  local frame = client.recv_frame(2000)
  eq(frame ~= nil, true)
  ---@cast frame FileRelayWsFrame
  eq(frame.opcode, 0x2)
  local ends_with, contents = parse_file_update(frame.payload)
  eq(ends_with, expected_ends_with)
  eq(contents, expected_contents)
end

---@param client FileRelayWsClient
local function expect_log_error(client)
  local frame = client.recv_frame(2000)
  eq(frame ~= nil, true)
  ---@cast frame FileRelayWsFrame
  eq(frame.opcode, 0x2)
  eq(frame.payload:byte(1), API_LOG)
  eq(frame.payload:byte(2), LOG_LEVEL_ERROR)
  eq(#frame.payload >= 3, true)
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
  if type(bound) ~= 'number' or bound <= 0 then
    error('child ws-server failed to bind ephemeral port')
  end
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

-- Scenario 1
T['optional INIT, editor snapshot, and verbatim raw_ends_with echo'] = function()
  local watcher = connect_ws({ sync_echo = true })
  local raw_suffix = './src\\app.js'
  watcher.send_binary(make_watch(raw_suffix))
  watcher.echo('watched-before-init')

  local editor = connect_ws({ sync_echo = true })
  editor.send_binary(make_init(1, 1001, 'nvim-editor'))
  expect_watched_files(editor, { 'src/app.js' })

  editor.send_binary(make_relay('/repo/src/app.js', 'hello'))
  expect_file_update(watcher, raw_suffix, 'hello')
  editor.echo('after-relay')
  watcher.echo('after-update')
end

-- Scenario 2
T['second watcher on already-watched norm_suffix sends REQUEST_FILE without duplicate WATCHED_FILES'] = function()
  local watcher1 = connect_ws({ sync_echo = true })
  local raw1 = './src\\app.js'
  watcher1.send_binary(make_watch(raw1))
  watcher1.echo('w1-watched')

  local editor = connect_ws({ sync_echo = true })
  editor.send_binary(make_init(1, 1002, 'editor'))
  expect_watched_files(editor, { 'src/app.js' })

  local watcher2 = connect_ws({ sync_echo = true })
  local raw2 = 'src/app.js'
  watcher2.send_binary(make_watch(raw2))
  watcher2.echo('w2-watched')

  -- Editor must receive REQUEST_FILE only (no duplicate WATCHED_FILES)
  expect_request_file(editor, 'src/app.js')
  editor.echo('no-dup-watched-files')

  editor.send_binary(make_relay('/repo/src/app.js', 'fanout-payload'))
  expect_file_update(watcher1, raw1, 'fanout-payload')
  expect_file_update(watcher2, raw2, 'fanout-payload')
  watcher1.echo('w1-done')
  watcher2.echo('w2-done')
end

-- Scenario 3
T['brand-new suffix while editor connected sends WATCHED_FILES before REQUEST_FILE'] = function()
  local editor = connect_ws({ sync_echo = true })
  editor.send_binary(make_init(1, 1003, 'editor'))
  expect_watched_files(editor, {})

  local watcher = connect_ws({ sync_echo = true })
  watcher.send_binary(make_watch('./lib\\util.lua'))
  watcher.echo('w-synced')

  expect_watched_files(editor, { 'lib/util.lua' })
  expect_request_file(editor, 'lib/util.lua')
  editor.echo('order-verified')
end

-- Scenario 4
T['overlapping watches, segment boundaries, and case sensitivity'] = function()
  local c1 = connect_ws({ sync_echo = true })
  local c2 = connect_ws({ sync_echo = true })
  local editor = connect_ws({ sync_echo = true })

  c1.send_binary(make_watch('app.js'))
  c1.send_binary(make_watch('src/app.js'))
  c2.send_binary(make_watch('myapp.js'))
  c2.send_binary(make_watch('App.js'))
  c1.echo('c1-ready')
  c2.echo('c2-ready')

  editor.send_binary(make_init(1, 1004, 'editor'))
  expect_watched_files(editor, { 'App.js', 'app.js', 'myapp.js', 'src/app.js' })

  -- /work/src/app.js matches both 'app.js' and 'src/app.js' on c1, nothing on c2
  editor.send_binary(make_relay('/work/src/app.js', 'v1'))
  expect_file_update(c1, 'app.js', 'v1')
  expect_file_update(c1, 'src/app.js', 'v1')
  c1.echo('c1-got-two')
  c2.echo('c2-got-none')

  -- /work/myapp.js matches 'myapp.js' on c2, must NOT match 'app.js' on c1
  editor.send_binary(make_relay('/work/myapp.js', 'v2'))
  expect_file_update(c2, 'myapp.js', 'v2')
  c1.echo('c1-no-myapp')
  c2.echo('c2-got-myapp')

  -- /work/xsrc/app.js matches 'app.js' on c1, must NOT match 'src/app.js' on c1
  editor.send_binary(make_relay('/work/xsrc/app.js', 'v3'))
  expect_file_update(c1, 'app.js', 'v3')
  c1.echo('c1-no-xsrc')
  c2.echo('c2-no-xsrc')
end

-- Scenario 5
T['self-echo suppression excludes sender from REQUEST_FILE and FILE_UPDATE'] = function()
  local editor1 = connect_ws({ sync_echo = true })
  local editor2 = connect_ws({ sync_echo = true })
  local watcher1 = connect_ws({ sync_echo = true })

  editor1.send_binary(make_init(1, 1005, 'editor1'))
  expect_watched_files(editor1, {})
  editor2.send_binary(make_init(1, 1006, 'editor2'))
  expect_watched_files(editor2, {})

  watcher1.send_binary(make_watch('app.js'))
  watcher1.echo('w1-watch')
  expect_watched_files(editor1, { 'app.js' })
  expect_request_file(editor1, 'app.js')
  expect_watched_files(editor2, { 'app.js' })
  expect_request_file(editor2, 'app.js')

  -- Editor 1 also watches 'app.js': must NOT receive REQUEST_FILE for its own WATCH_FILE, while Editor 2 DOES
  editor1.send_binary(make_watch('app.js'))
  editor1.echo('e1-no-self-request')
  expect_request_file(editor2, 'app.js')
  editor2.echo('e2-got-request')

  -- Editor 1 relays '/repo/app.js': Watcher 1 receives FILE_UPDATE, Editor 1 does NOT
  editor1.send_binary(make_relay('/repo/app.js', 'data'))
  expect_file_update(watcher1, 'app.js', 'data')
  editor1.echo('e1-no-self-update')
  watcher1.echo('w1-got-update')
end

-- Scenario 6
T['browser editor with Origin http://localhost:5173 can INIT and RELAY_FILE'] = function()
  local watcher = connect_ws({ sync_echo = true })
  watcher.send_binary(make_watch('index.ts'))
  watcher.echo('w-ready')

  local browser_editor = connect_ws({ origin = 'http://localhost:5173', sync_echo = true })
  browser_editor.send_binary(make_init(1, 0, 'browser-editor'))
  expect_watched_files(browser_editor, { 'index.ts' })

  browser_editor.send_binary(make_relay('/project/index.ts', 'export const ok = true;\n'))
  expect_file_update(watcher, 'index.ts', 'export const ok = true;\n')
  browser_editor.echo('browser-after-relay')
end

-- Scenario 7
T['0-byte, opaque non-UTF-8 binary, and >64 KiB large payloads fan out identically'] = function()
  local w1 = connect_ws({ sync_echo = true })
  local w2 = connect_ws({ sync_echo = true })
  local editor = connect_ws({ sync_echo = true })

  w1.send_binary(make_watch('empty.bin'))
  w1.send_binary(make_watch('opaque.bin'))
  w1.send_binary(make_watch('large.bin'))
  w2.send_binary(make_watch('large.bin'))
  w1.echo('w1-ready')
  w2.echo('w2-ready')

  editor.send_binary(make_init(1, 1007, 'editor'))
  expect_watched_files(editor, { 'empty.bin', 'large.bin', 'opaque.bin' })

  -- 0-byte payload
  editor.send_binary(make_relay('/repo/empty.bin', ''))
  expect_file_update(w1, 'empty.bin', '')

  -- Opaque binary non-UTF-8 payload
  local opaque = '\x00\x01\x02\x7F\x80\xC0\xFE\xFF\x00hello\xFF\xFE'
  editor.send_binary(make_relay('/repo/opaque.bin', opaque))
  expect_file_update(w1, 'opaque.bin', opaque)

  -- >64 KiB payload (80 KiB mixed binary/ASCII) fanned out to 2 watchers
  local unit = '0123456789ABCDEF\x00\x01\x80\xFE\xFF\n'
  local large = string.rep(unit, math.floor((80 * 1024) / #unit)) .. 'TAIL'
  eq(#large > 65536, true)

  editor.send_binary(make_relay('/repo/large.bin', large))
  local f1 = w1.recv_frame(4000)
  local f2 = w2.recv_frame(4000)
  eq(f1 ~= nil, true)
  eq(f2 ~= nil, true)
  ---@cast f1 FileRelayWsFrame
  ---@cast f2 FileRelayWsFrame
  eq(f1.opcode, 0x2)
  eq(f2.opcode, 0x2)
  local ew1, c1 = parse_file_update(f1.payload)
  local ew2, c2 = parse_file_update(f2.payload)
  eq(ew1, 'large.bin')
  eq(ew2, 'large.bin')
  eq(#c1, #large)
  eq(#c2, #large)
  eq(c1, large)
  eq(c2, large)
end

-- Scenario 8
T['duplicate WATCH_FILE and UNWATCH_FILE exact-key, idempotency, and refcount transitions'] = function()
  local editor = connect_ws({ sync_echo = true })
  local w1 = connect_ws({ sync_echo = true })
  local w2 = connect_ws({ sync_echo = true })

  editor.send_binary(make_init(1, 1008, 'editor'))
  expect_watched_files(editor, {})

  -- Initial watch on w1
  w1.send_binary(make_watch('./app.js'))
  w1.echo('w1-add')
  expect_watched_files(editor, { 'app.js' })
  expect_request_file(editor, 'app.js')

  -- Duplicate WATCH_FILE on same (client, raw_ends_with): silent no-op
  w1.send_binary(make_watch('./app.js'))
  w1.echo('w1-dup')
  editor.echo('editor-no-dup')

  -- UNWATCH_FILE with different raw key 'app.js' does NOT remove './app.js'
  w1.send_binary(make_unwatch('app.js'))
  w1.echo('w1-wrong-key')
  editor.echo('editor-still-watched')

  -- Add second watcher sharing norm_suffix 'app.js' (refcount 1 -> 2)
  w2.send_binary(make_watch('app.js'))
  w2.echo('w2-add')
  expect_request_file(editor, 'app.js')

  -- First unwatch (refcount 2 -> 1): NO WATCHED_FILES broadcast
  w1.send_binary(make_unwatch('./app.js'))
  w1.echo('w1-unwatch-1')
  editor.echo('editor-no-broadcast-2to1')

  -- Repeated UNWATCH_FILE on same key: silent no-op
  w1.send_binary(make_unwatch('./app.js'))
  w1.echo('w1-unwatch-dup')
  editor.echo('editor-no-broadcast-dup')

  -- Second unwatch (refcount 1 -> 0): broadcasts empty WATCHED_FILES
  w2.send_binary(make_unwatch('app.js'))
  w2.echo('w2-unwatch-2')
  expect_watched_files(editor, {})

  -- Subsequent RELAY_FILE is not delivered to unwatched clients
  editor.send_binary(make_relay('/repo/app.js', 'after-unwatch'))
  w1.echo('w1-no-update')
  w2.echo('w2-no-update')
end

-- Scenario 9
T['clean WS Close and abrupt TCP disconnect clean up refcounts'] = function()
  local editor = connect_ws({ sync_echo = true })
  local w1 = connect_ws({ sync_echo = true })
  local w2 = connect_ws({ sync_echo = true })

  editor.send_binary(make_init(1, 1009, 'editor'))
  expect_watched_files(editor, {})

  w1.send_binary(make_watch('shared.js'))
  w1.echo('w1-add')
  expect_watched_files(editor, { 'shared.js' })
  expect_request_file(editor, 'shared.js')

  w2.send_binary(make_watch('./shared.js'))
  w2.echo('w2-add')
  expect_request_file(editor, 'shared.js')

  -- Watcher 1 sends clean WS Close (0x8): refcount 2 -> 1, NO WATCHED_FILES broadcast
  w1.send(0x8, string.char(0x03, 0xE8), true)
  local close_frame = w1.recv_frame(2000)
  eq(close_frame ~= nil, true)
  ---@cast close_frame FileRelayWsFrame
  eq(close_frame.opcode, 0x8)
  eq(w1.wait_closed(2000), true)
  wait_status(function(decoded)
    return #decoded.clients == 2
  end)
  editor.echo('no-broadcast-after-w1-close')

  -- Watcher 2 closes TCP abruptly (no WS Close frame): refcount 1 -> 0, broadcasts WATCHED_FILES([])
  w2.close()
  expect_watched_files(editor, {})
  wait_status(function(decoded)
    return #decoded.clients == 1 and #decoded.watchedFiles == 0
  end)
end

-- Scenario 10
T['repeat INIT transitions update editor subscription status'] = function()
  local client = connect_ws({ sync_echo = true })
  local watcher = connect_ws({ sync_echo = true })

  client.send_binary(make_init(1, 2001, 'initial'))
  expect_watched_files(client, {})

  client.send_binary(make_init(1, 2001, 'renamed'))
  expect_watched_files(client, {})

  client.send_binary(make_init(0, 2001, 'demoted'))
  client.echo('no-watched-files-after-demote')

  watcher.send_binary(make_watch('notes.md'))
  watcher.echo('w-added')
  client.echo('no-events-after-demote')
end

-- Scenario 11
T['malformed paths and malformed binary frames emit LOG(ERROR) without disconnect or state mutation'] = function()
  local watcher = connect_ws({ sync_echo = true })
  local editor = connect_ws({ sync_echo = true })

  watcher.send_binary(make_watch('valid.js'))
  watcher.echo('baseline-watch')
  editor.send_binary(make_init(1, 1011, 'editor'))
  expect_watched_files(editor, { 'valid.js' })

  local bad_paths = {
    '',
    '/',
    '///',
    './',
    '.',
    './.',
    'dir/.',
    'dir\\.',
    'dir/',
    '..',
    '../x',
    'a/../b',
    'a/..',
  }

  for i = 1, #bad_paths do
    local p = bad_paths[i]

    watcher.send_binary(make_watch(p))
    expect_log_error(watcher)

    watcher.send_binary(make_unwatch(p))
    expect_log_error(watcher)

    editor.send_binary(make_relay(p, 'ignored'))
    expect_log_error(editor)
  end

  local bad_frames = {
    '', -- 0-byte binary frame
    string.char(0x00), -- unassigned opcode 0x00
    string.char(0x99) .. 'unknown', -- unknown opcode 0x99
    string.char(API_RELAY_FILE) .. u16_be(5) .. 'abc', -- truncated RELAY_FILE (msg_len < 3 + name_len)
    string.char(API_RELAY_FILE) .. u16_be(0), -- RELAY_FILE with name_len == 0
  }

  for i = 1, #bad_frames do
    editor.send_binary(bad_frames[i])
    expect_log_error(editor)
  end

  -- Connections stay alive and existing watch state is unchanged
  watcher.echo('watcher-alive')
  editor.echo('editor-alive')
  editor.send_binary(make_relay('/repo/valid.js', 'still-works'))
  expect_file_update(watcher, 'valid.js', 'still-works')

  local status = get_status()
  eq(status.watchedFiles, { 'valid.js' })
end

-- Scenario 12
T['non-matching RELAY_FILE succeeds silently with connection remaining open'] = function()
  local editor = connect_ws({ sync_echo = true })
  editor.send_binary(make_init(1, 1012, 'editor'))
  expect_watched_files(editor, {})

  editor.send_binary(make_relay('/repo/unwatched.txt', 'nothing listens'))
  editor.echo('silent-success')
end

-- Scenario 13
T['/status JSON Schema conformance throughout relay lifecycle'] = function()
  -- 1. Initial empty state
  local s0 = get_status()
  eq(s0.watchedFiles, {})
  eq(s0.clients, {})

  -- 2. Watchers subscribe with raw aliases
  local w1 = connect_ws({ sync_echo = true })
  local w2 = connect_ws({ sync_echo = true })
  w1.send_binary(make_watch('./src\\b.js'))
  w1.send_binary(make_watch('a.js'))
  w2.send_binary(make_watch('src/b.js'))
  w1.echo('w1-sync')
  w2.echo('w2-sync')

  local s1 = wait_status(function(decoded)
    return #decoded.watchedFiles == 2 and #decoded.clients == 2
  end)
  eq(s1.watchedFiles, { 'a.js', 'src/b.js' })
  eq(s1.clients[1].watchedFiles, { './src\\b.js', 'a.js' })
  eq(s1.clients[2].watchedFiles, { 'src/b.js' })

  -- 3. Editor INIT
  local editor = connect_ws({ sync_echo = true })
  editor.send_binary(make_init(1, 4321, 'nvim'))
  expect_watched_files(editor, { 'a.js', 'src/b.js' })
  editor.echo('editor-sync')

  local s2 = get_status()
  eq(s2.watchedFiles, { 'a.js', 'src/b.js' })
  eq(#s2.clients, 3)
  eq(s2.clients[3].isEditor, true)
  eq(s2.clients[3].pid, 4321)
  eq(s2.clients[3].name, 'nvim')

  -- 4. UNWATCH_FILE
  w1.send_binary(make_unwatch('a.js'))
  w1.echo('w1-unwatch')
  expect_watched_files(editor, { 'src/b.js' })

  local s3 = get_status()
  eq(s3.watchedFiles, { 'src/b.js' })
  eq(s3.clients[1].watchedFiles, { './src\\b.js' })

  -- 5. Disconnect cleans up remaining watchers
  w1.close()
  w2.close()
  expect_watched_files(editor, {})

  local s4 = wait_status(function(decoded)
    return #decoded.clients == 1 and #decoded.watchedFiles == 0
  end)
  eq(s4.watchedFiles, {})
  eq(#s4.clients, 1)
  eq(s4.clients[1].isEditor, true)
end

return T
