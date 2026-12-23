local bit = require('bit')
local MiniTest = require('mini.test')
local message_parser = require('websocket-text-relay.websocket.message-parser')

local eq = MiniTest.expect.equality
local CODES = message_parser.REQUEST_API_CODES

---@param n integer
---@return string
local function u16_be(n)
  return string.char(bit.band(bit.rshift(n, 8), 0xff), bit.band(n, 0xff))
end

---@param n integer
---@return string
local function u32_be(n)
  local b1 = math.floor(n / 0x1000000) % 0x100
  local b2 = math.floor(n / 0x10000) % 0x100
  local b3 = math.floor(n / 0x100) % 0x100
  local b4 = n % 0x100
  return string.char(b1, b2, b3, b4)
end

---@param is_editor integer
---@param pid integer
---@param name? string
---@return string
local function encode_init(is_editor, pid, name)
  return string.char(CODES.INIT, is_editor) .. u32_be(pid) .. (name or '')
end

local T = MiniTest.new_set()

T['dispatch'] = MiniTest.new_set()

T['dispatch']['rejects empty binary message'] = function()
  local parsed, err = message_parser.parse('')
  eq(parsed, nil)
  eq(err, 'Empty binary message')
end

T['dispatch']['rejects 0x00 and unknown api_code values'] = function()
  for _, code in ipairs({ 0x00, 0x05, 0x20, 0x99, 0xFE, 0xFF }) do
    local parsed, err = message_parser.parse(string.char(code) .. 'payload')
    eq(parsed, nil)
    eq(err, ('Unsupported api_code: 0x%02X'):format(code))
  end
end

T['INIT'] = MiniTest.new_set()

T['INIT']['parses watcher and editor with pid=0 as absent pid'] = function()
  local cases = {
    { is_editor = 0, expected = false, name = '' },
    { is_editor = 0, expected = false, name = 'watcher' },
    { is_editor = 1, expected = true, name = '' },
    { is_editor = 1, expected = true, name = 'nvim' },
  }

  for _, case in ipairs(cases) do
    local parsed, err = message_parser.parse(encode_init(case.is_editor, 0, case.name))
    eq(err, nil)
    eq(parsed, {
      api_code = CODES.INIT,
      is_editor = case.expected,
      name = case.name,
    })
    eq(parsed ~= nil and parsed.pid, nil)
  end
end

T['INIT']['parses typical positive PIDs and ASCII/multibyte UTF-8 name'] = function()
  local name = 'neovim-日本語-🚀'
  for _, pid in ipairs({ 1, 12345, 65536 }) do
    local parsed, err = message_parser.parse(encode_init(1, pid, name))
    eq(err, nil)
    eq(parsed, {
      api_code = CODES.INIT,
      is_editor = true,
      pid = pid,
      name = name,
    })
  end
end

T['INIT']['parses high-bit unsigned u32 PIDs without signed overflow'] = function()
  for _, pid in ipairs({ 0x80000000, 0xFFFFFFFF }) do
    local parsed, err = message_parser.parse(encode_init(1, pid, 'high-pid'))
    eq(err, nil)
    eq(parsed, {
      api_code = CODES.INIT,
      is_editor = true,
      pid = pid,
      name = 'high-pid',
    })
  end
end

T['INIT']['accepts exact 256-byte name and rejects 257-byte name'] = function()
  local max_name = string.rep('a', 256)
  local ok_parsed, ok_err = message_parser.parse(encode_init(1, 42, max_name))
  eq(ok_err, nil)
  eq(ok_parsed ~= nil, true)
  ---@cast ok_parsed WsInitMessage
  eq(ok_parsed.pid, 42)
  eq(ok_parsed.name, max_name)

  local too_long = string.rep('a', 257)
  local bad_parsed, bad_err = message_parser.parse(encode_init(1, 42, too_long))
  eq(bad_parsed, nil)
  eq(bad_err, 'Malformed INIT: name exceeds 256 bytes')
end

T['INIT']['rejects missing is_editor byte and invalid is_editor bytes before pid length check'] = function()
  local p1, e1 = message_parser.parse(string.char(CODES.INIT))
  eq(p1, nil)
  eq(e1, 'Malformed INIT: missing is_editor byte')

  for _, bad_flag in ipairs({ 2, 0x7f, 0xff }) do
    local p_short, e_short = message_parser.parse(string.char(CODES.INIT, bad_flag))
    eq(p_short, nil)
    eq(e_short, 'Malformed INIT: is_editor must be 0 or 1')

    local p_full, e_full = message_parser.parse(encode_init(bad_flag, 123, 'nvim'))
    eq(p_full, nil)
    eq(e_full, 'Malformed INIT: is_editor must be 0 or 1')
  end
end

T['INIT']['rejects truncated pid headers of lengths 2 through 5'] = function()
  local truncated = {
    string.char(CODES.INIT, 0),
    string.char(CODES.INIT, 1, 0x01),
    string.char(CODES.INIT, 0, 0x01, 0x02),
    string.char(CODES.INIT, 1, 0x01, 0x02, 0x03),
  }

  for _, msg in ipairs(truncated) do
    local parsed, err = message_parser.parse(msg)
    eq(parsed, nil)
    eq(err, 'Malformed INIT: missing pid')
  end
end

T['INIT']['rejects control bytes and malformed UTF-8 in name'] = function()
  local invalid_names = {
    'nul\x00byte',
    'tab\tchar',
    'newline\nchar',
    'del\x7fchar',
    '\x80', -- lone continuation
    '\xC0\xAF', -- overlong 2-byte
    '\xC2', -- truncated 2-byte
    '\xE0\x80\xAF', -- overlong 3-byte
    '\xED\xA0\x80', -- UTF-16 surrogate
    '\xE2\x82', -- truncated 3-byte
    '\xF0\x80\x80\xAF', -- overlong 4-byte
    '\xF4\x90\x80\x80', -- above U+10FFFF
    '\xF0\x9F\x9A', -- truncated 4-byte
  }

  for _, bad_name in ipairs(invalid_names) do
    local parsed, err = message_parser.parse(encode_init(0, 0, bad_name))
    eq(parsed, nil)
    eq(err, 'Malformed INIT: name must be valid printable UTF-8')
  end
end

T['WATCH_FILE'] = MiniTest.new_set()

T['WATCH_FILE']['parses valid ends_with including exact 1024-byte cap'] = function()
  local parsed, err = message_parser.parse(string.char(CODES.WATCH_FILE) .. 'src/app.js')
  eq(err, nil)
  eq(parsed, {
    api_code = CODES.WATCH_FILE,
    ends_with = 'src/app.js',
  })

  local max_suffix = string.rep('x', 1024)
  local max_parsed, max_err = message_parser.parse(string.char(CODES.WATCH_FILE) .. max_suffix)
  eq(max_err, nil)
  eq(max_parsed ~= nil, true)
  ---@cast max_parsed WsWatchFileMessage
  eq(max_parsed.ends_with, max_suffix)
end

T['WATCH_FILE']['rejects empty, oversized, control-byte, and invalid UTF-8 ends_with'] = function()
  local p1, e1 = message_parser.parse(string.char(CODES.WATCH_FILE))
  eq(p1, nil)
  eq(e1, 'Malformed WATCH_FILE: ends_with must be non-empty')

  local p2, e2 = message_parser.parse(string.char(CODES.WATCH_FILE) .. string.rep('x', 1025))
  eq(p2, nil)
  eq(e2, 'Malformed WATCH_FILE: ends_with exceeds 1024 bytes')

  local p3, e3 = message_parser.parse(string.char(CODES.WATCH_FILE) .. 'bad\x00path.js')
  eq(p3, nil)
  eq(e3, 'Malformed WATCH_FILE: ends_with must be valid printable UTF-8')

  local p4, e4 = message_parser.parse(string.char(CODES.WATCH_FILE) .. '\xED\xA0\x80.js')
  eq(p4, nil)
  eq(e4, 'Malformed WATCH_FILE: ends_with must be valid printable UTF-8')
end

T['UNWATCH_FILE'] = MiniTest.new_set()

T['UNWATCH_FILE']['parses valid ends_with and enforces bounds and UTF-8'] = function()
  local parsed, err = message_parser.parse(string.char(CODES.UNWATCH_FILE) .. 'styles/main.css')
  eq(err, nil)
  eq(parsed, {
    api_code = CODES.UNWATCH_FILE,
    ends_with = 'styles/main.css',
  })

  local p1, e1 = message_parser.parse(string.char(CODES.UNWATCH_FILE))
  eq(p1, nil)
  eq(e1, 'Malformed UNWATCH_FILE: ends_with must be non-empty')

  local p2, e2 = message_parser.parse(string.char(CODES.UNWATCH_FILE) .. string.rep('y', 1025))
  eq(p2, nil)
  eq(e2, 'Malformed UNWATCH_FILE: ends_with exceeds 1024 bytes')

  local p3, e3 = message_parser.parse(string.char(CODES.UNWATCH_FILE) .. 'bad\npath.css')
  eq(p3, nil)
  eq(e3, 'Malformed UNWATCH_FILE: ends_with must be valid printable UTF-8')
end

T['RELAY_FILE'] = MiniTest.new_set()

T['RELAY_FILE']['parses file_name and keeps opaque contents zero-copy via raw_message and contents_offset'] = function()
  local file_name = '/proj/src/index.html'
  local contents = '\x00\xff\xfe\x80<h1>hi</h1>\n'
  local raw = string.char(CODES.RELAY_FILE) .. u16_be(#file_name) .. file_name .. contents

  local parsed, err = message_parser.parse(raw)
  eq(err, nil)
  eq(parsed ~= nil, true)
  ---@cast parsed WsRelayFileMessage
  eq(parsed.api_code, CODES.RELAY_FILE)
  eq(parsed.file_name, file_name)
  eq(parsed.raw_message, raw)
  eq(parsed.contents_offset, 4 + #file_name)
  eq(parsed.raw_message:sub(parsed.contents_offset), contents)
end

T['RELAY_FILE']['accepts 0-byte contents and big-endian file_name_len up to 4096 bytes'] = function()
  local file_name = string.rep('a', 300)
  local raw_empty = string.char(CODES.RELAY_FILE) .. u16_be(#file_name) .. file_name
  local parsed_empty, err_empty = message_parser.parse(raw_empty)
  eq(err_empty, nil)
  eq(parsed_empty ~= nil, true)
  ---@cast parsed_empty WsRelayFileMessage
  eq(parsed_empty.file_name, file_name)
  eq(parsed_empty.contents_offset, 4 + #file_name)
  eq(parsed_empty.raw_message:sub(parsed_empty.contents_offset), '')

  local max_name = string.rep('b', 4096)
  local raw_max = string.char(CODES.RELAY_FILE) .. u16_be(#max_name) .. max_name .. 'ok'
  local parsed_max, err_max = message_parser.parse(raw_max)
  eq(err_max, nil)
  eq(parsed_max ~= nil, true)
  ---@cast parsed_max WsRelayFileMessage
  eq(parsed_max.file_name, max_name)
  eq(parsed_max.raw_message:sub(parsed_max.contents_offset), 'ok')
end

T['RELAY_FILE']['rejects missing length, zero length, oversized length, truncation, and invalid UTF-8 file_name'] = function()
  local p1, e1 = message_parser.parse(string.char(CODES.RELAY_FILE))
  eq(p1, nil)
  eq(e1, 'Malformed RELAY_FILE: missing file_name_len')

  local p2, e2 = message_parser.parse(string.char(CODES.RELAY_FILE, 0x00))
  eq(p2, nil)
  eq(e2, 'Malformed RELAY_FILE: missing file_name_len')

  local p3, e3 = message_parser.parse(string.char(CODES.RELAY_FILE) .. u16_be(0) .. 'contents')
  eq(p3, nil)
  eq(e3, 'Malformed RELAY_FILE: file_name must be non-empty')

  local p4, e4 = message_parser.parse(string.char(CODES.RELAY_FILE) .. u16_be(4097) .. string.rep('c', 4097))
  eq(p4, nil)
  eq(e4, 'Malformed RELAY_FILE: file_name exceeds 4096 bytes')

  local p5, e5 = message_parser.parse(string.char(CODES.RELAY_FILE) .. u16_be(10) .. 'short')
  eq(p5, nil)
  eq(e5, 'Malformed RELAY_FILE: truncated file_name')

  local p6, e6 = message_parser.parse(string.char(CODES.RELAY_FILE) .. u16_be(5) .. 'a\x00b.c' .. 'body')
  eq(p6, nil)
  eq(e6, 'Malformed RELAY_FILE: file_name must be valid printable UTF-8')

  local p7, e7 = message_parser.parse(string.char(CODES.RELAY_FILE) .. u16_be(2) .. '\xC0\xAF' .. 'body')
  eq(p7, nil)
  eq(e7, 'Malformed RELAY_FILE: file_name must be valid printable UTF-8')
end

T['ECHO_REQUEST'] = MiniTest.new_set()

T['ECHO_REQUEST']['parses empty and opaque binary payloads via raw_message and data_offset'] = function()
  local raw_empty = string.char(CODES.ECHO_REQUEST)
  local parsed_empty, err_empty = message_parser.parse(raw_empty)
  eq(err_empty, nil)
  eq(parsed_empty, {
    api_code = CODES.ECHO_REQUEST,
    raw_message = raw_empty,
    data_offset = 2,
  })
  ---@cast parsed_empty WsEchoRequestMessage
  eq(parsed_empty.raw_message:sub(parsed_empty.data_offset), '')

  local body = '\x00\x01\x7f\x80\xfe\xffhello'
  local raw = string.char(CODES.ECHO_REQUEST) .. body
  local parsed, err = message_parser.parse(raw)
  eq(err, nil)
  eq(parsed ~= nil, true)
  ---@cast parsed WsEchoRequestMessage
  eq(parsed.api_code, CODES.ECHO_REQUEST)
  eq(parsed.raw_message, raw)
  eq(parsed.data_offset, 2)
  eq(parsed.raw_message:sub(parsed.data_offset), body)
end

return T
