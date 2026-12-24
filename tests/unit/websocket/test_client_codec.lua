local MiniTest = require('mini.test')
local client_codec = require('websocket-text-relay.websocket.client-codec')
local message_encoder = require('websocket-text-relay.websocket.message-encoder')
local message_parser = require('websocket-text-relay.websocket.message-parser')

local eq = MiniTest.expect.equality
local REQ = client_codec.REQUEST_API_CODES
local RES = client_codec.RESPONSE_API_CODES
local LEVELS = client_codec.LOG_LEVELS

---@param payload WsSendPayload
---@return string
local function flatten(payload)
  if type(payload) == 'string' then
    return payload
  end
  return table.concat(payload)
end

local INVALID_METADATA_STRINGS = {
  'nul\x00byte',
  'soh\x01byte',
  'tab\tchar',
  'newline\nchar',
  'us\x1Fchar',
  'del\x7Fchar',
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

local T = MiniTest.new_set()

T['constants'] = MiniTest.new_set()

T['constants']['re-exports server protocol tables'] = function()
  eq(REQ, message_parser.REQUEST_API_CODES)
  eq(RES, message_encoder.RESPONSE_API_CODES)
  eq(LEVELS, message_encoder.LOG_LEVELS)
end

T['encode_init'] = MiniTest.new_set()

T['encode_init']['encodes exact wire bytes with defaults, typical PID, and multibyte UTF-8'] = function()
  local p1, e1 = client_codec.encode_init(false)
  eq(e1, nil)
  eq(p1, '\x01\x00\x00\x00\x00\x00')

  local p2, e2 = client_codec.encode_init(true, 0x01020304, 'neovim-日本語-🚀')
  eq(e2, nil)
  eq(p2, '\x01\x01\x01\x02\x03\x04neovim-日本語-🚀')
end

T['encode_init']['encodes high-bit unsigned u32 PIDs and round-trips through message-parser'] = function()
  for _, pid in ipairs({ 0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFE, 0xFFFFFFFF }) do
    local payload, enc_err = client_codec.encode_init(true, pid, 'nvim')
    eq(enc_err, nil)
    eq(payload ~= nil, true)
    ---@cast payload string
    if pid == 0x80000000 then
      eq(payload, '\x01\x01\x80\x00\x00\x00nvim')
    elseif pid == 0xFFFFFFFF then
      eq(payload, '\x01\x01\xFF\xFF\xFF\xFFnvim')
    end
    local parsed, parse_err = message_parser.parse(payload)
    eq(parse_err, nil)
    eq(parsed, {
      api_code = REQ.INIT,
      is_editor = true,
      pid = pid > 0 and pid or nil,
      name = 'nvim',
    })
  end
end

T['encode_init']['enforces is_editor, pid, and name validation'] = function()
  local bad_bool, err_bool = client_codec.encode_init(1 --[[@as boolean]], 0, '')
  eq(bad_bool, nil)
  eq(err_bool ~= nil, true)

  ---@type any[]
  local bad_pids = { -1, 1.5, 0x100000000, 0 / 0, math.huge, -math.huge }
  for _, bad_pid in ipairs(bad_pids) do
    local p, err = client_codec.encode_init(true, bad_pid, 'nvim')
    eq(p, nil)
    eq(err ~= nil, true)
  end

  local max_name = string.rep('a', 256)
  local ok_max, err_max = client_codec.encode_init(true, 42, max_name)
  eq(err_max, nil)
  eq(ok_max, '\x01\x01\x00\x00\x00\x2A' .. max_name)

  local over_max, err_over = client_codec.encode_init(true, 42, string.rep('a', 257))
  eq(over_max, nil)
  eq(err_over ~= nil, true)

  for _, bad_name in ipairs(INVALID_METADATA_STRINGS) do
    local p, err = client_codec.encode_init(false, 0, bad_name)
    eq(p, nil)
    eq(err ~= nil, true)
  end
end

T['encode_watch_and_unwatch'] = MiniTest.new_set()

T['encode_watch_and_unwatch']['encodes exact wire bytes and enforces 1..1024 length cap'] = function()
  local w_min, w_min_err = client_codec.encode_watch_file('a')
  eq(w_min_err, nil)
  eq(w_min, '\x02a')

  local u_min, u_min_err = client_codec.encode_unwatch_file('a')
  eq(u_min_err, nil)
  eq(u_min, '\x03a')

  local max_suffix = string.rep('x', 1024)
  local w_max, w_max_err = client_codec.encode_watch_file(max_suffix)
  eq(w_max_err, nil)
  eq(w_max, '\x02' .. max_suffix)

  local u_max, u_max_err = client_codec.encode_unwatch_file(max_suffix)
  eq(u_max_err, nil)
  eq(u_max, '\x03' .. max_suffix)

  local w_empty, w_empty_err = client_codec.encode_watch_file('')
  eq(w_empty, nil)
  eq(w_empty_err ~= nil, true)

  local u_empty, u_empty_err = client_codec.encode_unwatch_file('')
  eq(u_empty, nil)
  eq(u_empty_err ~= nil, true)

  local w_over, w_over_err = client_codec.encode_watch_file(string.rep('x', 1025))
  eq(w_over, nil)
  eq(w_over_err ~= nil, true)

  local u_over, u_over_err = client_codec.encode_unwatch_file(string.rep('x', 1025))
  eq(u_over, nil)
  eq(u_over_err ~= nil, true)

  local w_parsed, w_parse_err = message_parser.parse(w_max --[[@as string]])
  eq(w_parse_err, nil)
  eq(w_parsed, { api_code = REQ.WATCH_FILE, ends_with = max_suffix })

  local u_parsed, u_parse_err = message_parser.parse(u_max --[[@as string]])
  eq(u_parse_err, nil)
  eq(u_parsed, { api_code = REQ.UNWATCH_FILE, ends_with = max_suffix })
end

T['encode_watch_and_unwatch']['accepts printable UTF-8 and rejects control bytes and invalid UTF-8'] = function()
  local utf8_suffix = 'docs/café/日本語-🚀.md'
  local w, w_err = client_codec.encode_watch_file(utf8_suffix)
  eq(w_err, nil)
  eq(w, '\x02' .. utf8_suffix)

  local u, u_err = client_codec.encode_unwatch_file(utf8_suffix)
  eq(u_err, nil)
  eq(u, '\x03' .. utf8_suffix)

  for _, bad in ipairs(INVALID_METADATA_STRINGS) do
    local p1, e1 = client_codec.encode_watch_file(bad)
    eq(p1, nil)
    eq(e1 ~= nil, true)

    local p2, e2 = client_codec.encode_unwatch_file(bad)
    eq(p2, nil)
    eq(e2 ~= nil, true)
  end
end

T['encode_relay_file'] = MiniTest.new_set()

T['encode_relay_file']['returns plain string for empty contents and scatter-gather pair for opaque binary contents'] = function()
  local empty_payload, empty_err = client_codec.encode_relay_file('a.js', '')
  eq(empty_err, nil)
  eq(type(empty_payload), 'string')
  eq(empty_payload, '\x04\x00\x04a.js')

  local opaque = '\x00\xFF\xFE\x80\xC0\xAFline1\nline2\x00'
  local bin_payload, bin_err = client_codec.encode_relay_file('/proj/café/日本語.bin', opaque)
  eq(bin_err, nil)
  eq(type(bin_payload), 'table')
  ---@cast bin_payload string[]
  eq(#bin_payload, 2)
  eq(bin_payload[1], '\x04\x00\x19/proj/café/日本語.bin')
  eq(bin_payload[2], opaque)

  local parsed, parse_err = message_parser.parse(flatten(bin_payload))
  eq(parse_err, nil)
  eq(parsed ~= nil, true)
  ---@cast parsed WsRelayFileMessage
  eq(parsed.api_code, REQ.RELAY_FILE)
  eq(parsed.file_name, '/proj/café/日本語.bin')
  eq(parsed.raw_message:sub(parsed.contents_offset), opaque)
end

T['encode_relay_file']['enforces 1..4096 file_name length cap and printable UTF-8'] = function()
  local p_empty, e_empty = client_codec.encode_relay_file('', 'body')
  eq(p_empty, nil)
  eq(e_empty ~= nil, true)

  local min_name = 'x'
  local p_min, e_min = client_codec.encode_relay_file(min_name, '')
  eq(e_min, nil)
  eq(p_min, '\x04\x00\x01x')

  local max_name = string.rep('f', 4096)
  local p_max, e_max = client_codec.encode_relay_file(max_name, '')
  eq(e_max, nil)
  eq(p_max, '\x04\x10\x00' .. max_name)

  local p_over, e_over = client_codec.encode_relay_file(string.rep('f', 4097), '')
  eq(p_over, nil)
  eq(e_over ~= nil, true)

  for _, bad_name in ipairs(INVALID_METADATA_STRINGS) do
    local p, err = client_codec.encode_relay_file(bad_name, 'ok')
    eq(p, nil)
    eq(err ~= nil, true)
  end
end

T['encode_echo_request'] = MiniTest.new_set()

T['encode_echo_request']['encodes empty as plain string and non-empty as scatter-gather pair'] = function()
  eq(client_codec.encode_echo_request(), '\xFC')
  eq(client_codec.encode_echo_request(''), '\xFC')

  local data = '\x00\x01\x7F\x80\xFE\xFFecho'
  local payload = client_codec.encode_echo_request(data)
  eq(type(payload), 'table')
  ---@cast payload string[]
  eq(#payload, 2)
  eq(payload[1], '\xFC')
  eq(payload[2], data)

  local parsed, parse_err = message_parser.parse(flatten(payload))
  eq(parse_err, nil)
  eq(parsed ~= nil, true)
  ---@cast parsed WsEchoRequestMessage
  eq(parsed.api_code, REQ.ECHO_REQUEST)
  eq(parsed.raw_message:sub(parsed.data_offset), data)
end

T['parse_server_message'] = MiniTest.new_set()

T['parse_server_message']['rejects empty, 0x00, 0x01..0x1F, and 0xFC opcodes'] = function()
  local p_empty, e_empty = client_codec.parse_server_message('')
  eq(p_empty, nil)
  eq(e_empty ~= nil, true)

  for _, code in ipairs({ 0x00, 0x01, 0x02, 0x03, 0x04, 0x10, 0x1F, 0xFC }) do
    local p, err = client_codec.parse_server_message(string.char(code) .. 'abc')
    eq(p, nil)
    eq(err, ('Invalid server api_code: 0x%02X'):format(code))
  end
end

T['parse_server_message']['returns unknown=true only for 0x24..0xFB and 0xFE..0xFF'] = function()
  for _, code in ipairs({ 0x24, 0x99, 0xFB, 0xFE, 0xFF }) do
    local parsed, err = client_codec.parse_server_message(string.char(code) .. '\x00\xFF')
    eq(err, nil)
    eq(parsed, {
      api_code = code,
      unknown = true,
    })
  end
end

T['parse_server_message']['parses FILE_UPDATE including 0-byte and opaque binary contents and rejects invalid headers'] = function()
  local encoded_empty, enc_empty_err = message_encoder.encode_file_update('café/日本語.js', '')
  eq(enc_empty_err, nil)
  local parsed_empty, err_empty = client_codec.parse_server_message(flatten(encoded_empty --[[@as WsSendPayload]]))
  eq(err_empty, nil)
  eq(parsed_empty, {
    api_code = RES.FILE_UPDATE,
    ends_with = 'café/日本語.js',
    contents = '',
  })

  local opaque = '\x00\xFF\xFE\x80\xC0\xAFbody\x00'
  local encoded_bin, enc_bin_err = message_encoder.encode_file_update('data.bin', opaque)
  eq(enc_bin_err, nil)
  local parsed_bin, err_bin = client_codec.parse_server_message(flatten(encoded_bin --[[@as WsSendPayload]]))
  eq(err_bin, nil)
  eq(parsed_bin, {
    api_code = RES.FILE_UPDATE,
    ends_with = 'data.bin',
    contents = opaque,
  })

  for _, raw in ipairs({
    '\x20',
    '\x20\x00',
    '\x20\x00\x00',
    '\x20\x00\x05abc',
  }) do
    local p, err = client_codec.parse_server_message(raw)
    eq(p, nil)
    eq(err ~= nil, true)
  end

  for _, bad in ipairs(INVALID_METADATA_STRINGS) do
    local raw = '\x20' .. string.char(0, #bad) .. bad .. 'ok'
    local p, err = client_codec.parse_server_message(raw)
    eq(p, nil)
    eq(err ~= nil, true)
  end
end

T['parse_server_message']['parses WATCHED_FILES and rejects empty entry, truncation, trailing bytes, and invalid UTF-8'] = function()
  local empty_wire, empty_enc_err = message_encoder.encode_watched_files({})
  eq(empty_enc_err, nil)
  local empty_parsed, empty_parse_err = client_codec.parse_server_message(empty_wire --[[@as string]])
  eq(empty_parse_err, nil)
  eq(empty_parsed, {
    api_code = RES.WATCHED_FILES,
    files = {},
  })

  local files = { 'index.html', 'src/café/日本語-🚀.js', string.rep('a', 300) }
  local multi_wire, multi_enc_err = message_encoder.encode_watched_files(files)
  eq(multi_enc_err, nil)
  local multi_parsed, multi_parse_err = client_codec.parse_server_message(multi_wire --[[@as string]])
  eq(multi_parse_err, nil)
  eq(multi_parsed, {
    api_code = RES.WATCHED_FILES,
    files = files,
  })

  for _, raw in ipairs({
    '\x21', -- missing count
    '\x21\x00', -- truncated count
    '\x21\x00\x01', -- missing entry length
    '\x21\x00\x01\x00', -- truncated entry length
    '\x21\x00\x01\x00\x00', -- len_i == 0
    '\x21\x00\x01\x00\x05abc', -- truncated entry
    '\x21\x00\x00\x00', -- trailing byte after count=0
    '\x21\x00\x01\x00\x03abc\x00', -- trailing byte after entry
  }) do
    local p, err = client_codec.parse_server_message(raw)
    eq(p, nil)
    eq(err ~= nil, true)
  end

  for _, bad in ipairs(INVALID_METADATA_STRINGS) do
    local raw = '\x21\x00\x01' .. string.char(0, #bad) .. bad
    local p, err = client_codec.parse_server_message(raw)
    eq(p, nil)
    eq(err ~= nil, true)
  end
end

T['parse_server_message']['parses LOG and validates level and printable UTF-8 message'] = function()
  for _, level in ipairs({ LEVELS.DEBUG, LEVELS.INFO, LEVELS.WARN, LEVELS.ERROR }) do
    local wire = message_encoder.encode_log(level, 'hello 🚀')
    local parsed, err = client_codec.parse_server_message(wire)
    eq(err, nil)
    eq(parsed, {
      api_code = RES.LOG,
      level = level,
      message = 'hello 🚀',
    })
  end

  local empty_parsed, empty_err = client_codec.parse_server_message(message_encoder.encode_log(LEVELS.INFO, ''))
  eq(empty_err, nil)
  eq(empty_parsed, {
    api_code = RES.LOG,
    level = LEVELS.INFO,
    message = '',
  })

  local p_short, e_short = client_codec.parse_server_message('\x22')
  eq(p_short, nil)
  eq(e_short ~= nil, true)

  local p_lvl, e_lvl = client_codec.parse_server_message('\x22\x04bad')
  eq(p_lvl, nil)
  eq(e_lvl ~= nil, true)

  for _, bad in ipairs(INVALID_METADATA_STRINGS) do
    local p, err = client_codec.parse_server_message('\x22\x03' .. bad)
    eq(p, nil)
    eq(err ~= nil, true)
  end
end

T['parse_server_message']['parses REQUEST_FILE and rejects empty or invalid UTF-8 ends_with'] = function()
  local wire = message_encoder.encode_request_file('docs/café/日本語.md')
  local parsed, err = client_codec.parse_server_message(wire)
  eq(err, nil)
  eq(parsed, {
    api_code = RES.REQUEST_FILE,
    ends_with = 'docs/café/日本語.md',
  })

  local p_empty, e_empty = client_codec.parse_server_message('\x23')
  eq(p_empty, nil)
  eq(e_empty ~= nil, true)

  for _, bad in ipairs(INVALID_METADATA_STRINGS) do
    local p, err_bad = client_codec.parse_server_message('\x23' .. bad)
    eq(p, nil)
    eq(err_bad ~= nil, true)
  end
end

T['parse_server_message']['parses ECHO_RESPONSE preserving empty and opaque binary payloads'] = function()
  local empty_wire = flatten(message_encoder.encode_echo_response('\xFC', 2))
  local empty_parsed, empty_err = client_codec.parse_server_message(empty_wire)
  eq(empty_err, nil)
  eq(empty_parsed, {
    api_code = RES.ECHO_RESPONSE,
    data = '',
  })

  local data = '\x00\x01\x7F\x80\xFE\xFFecho'
  local bin_wire = flatten(message_encoder.encode_echo_response('\xFC' .. data, 2))
  local bin_parsed, bin_err = client_codec.parse_server_message(bin_wire)
  eq(bin_err, nil)
  eq(bin_parsed, {
    api_code = RES.ECHO_RESPONSE,
    data = data,
  })
end

return T
