local MiniTest = require('mini.test')
local message_encoder = require('websocket-text-relay.websocket.message-encoder')

local eq = MiniTest.expect.equality
local CODES = message_encoder.RESPONSE_API_CODES
local LEVELS = message_encoder.LOG_LEVELS

local T = MiniTest.new_set()

T['constants'] = MiniTest.new_set()

T['constants']['defines v2 response api codes and log levels'] = function()
  eq(CODES.FILE_UPDATE, 0x20)
  eq(CODES.WATCHED_FILES, 0x21)
  eq(CODES.LOG, 0x22)
  eq(CODES.REQUEST_FILE, 0x23)
  eq(CODES.ECHO_RESPONSE, 0xFD)

  eq(LEVELS.DEBUG, 0x00)
  eq(LEVELS.INFO, 0x01)
  eq(LEVELS.WARN, 0x02)
  eq(LEVELS.ERROR, 0x03)
end

T['LOG'] = MiniTest.new_set()

T['LOG']['encodes all four severity levels'] = function()
  local cases = {
    { level = LEVELS.DEBUG, msg = 'trace' },
    { level = LEVELS.INFO, msg = 'connected' },
    { level = LEVELS.WARN, msg = 'retrying' },
    { level = LEVELS.ERROR, msg = 'bad frame' },
  }

  for _, case in ipairs(cases) do
    local encoded = message_encoder.encode_log(case.level, case.msg)
    eq(encoded, string.char(0x22, case.level) .. case.msg)
  end
end

T['LOG']['encodes empty and UTF-8 messages'] = function()
  eq(message_encoder.encode_log(LEVELS.INFO, ''), '\x22\x01')
  local utf8_msg = 'エラー: ファイルが見つかりません 🚀'
  eq(message_encoder.encode_log(LEVELS.ERROR, utf8_msg), '\x22\x03' .. utf8_msg)
end

T['ECHO_RESPONSE'] = MiniTest.new_set()

T['ECHO_RESPONSE']['returns 1-byte string when data_offset is past end'] = function()
  local encoded = message_encoder.encode_echo_response('\xFC', 2)
  eq(type(encoded), 'string')
  eq(encoded, '\xFD')

  local encoded_far = message_encoder.encode_echo_response('\xFC', 10)
  eq(type(encoded_far), 'string')
  eq(encoded_far, '\xFD')
end

T['ECHO_RESPONSE']['returns scatter-gather pair for non-empty opaque binary payload'] = function()
  local data = '\x00\x01\x7F\x80\xFE\xFFhello'
  local raw = '\xFC' .. data
  local encoded = message_encoder.encode_echo_response(raw, 2)
  eq(type(encoded), 'table')
  ---@cast encoded string[]
  eq(#encoded, 2)
  eq(encoded[1], '\xFD')
  eq(encoded[2], data)
end

T['WATCHED_FILES'] = MiniTest.new_set()

T['WATCHED_FILES']['encodes empty list'] = function()
  local payload, err = message_encoder.encode_watched_files({})
  eq(err, nil)
  eq(payload, '\x21\x00\x00')
end

T['WATCHED_FILES']['encodes single suffix and multiple suffixes including >255-byte entry'] = function()
  local single, single_err = message_encoder.encode_watched_files({ 'src/app.js' })
  eq(single_err, nil)
  eq(single, '\x21\x00\x01\x00\x0Asrc/app.js')

  local long_suffix = string.rep('a', 300)
  local multi, multi_err = message_encoder.encode_watched_files({ 'index.html', long_suffix, 'css/main.css' })
  eq(multi_err, nil)
  eq(multi, '\x21\x00\x03' .. '\x00\x0Aindex.html' .. '\x01\x2C' .. long_suffix .. '\x00\x0Ccss/main.css')
end

T['WATCHED_FILES']['rejects >65535 suffixes and >65535-byte suffix'] = function()
  ---@type string[]
  local too_many = {}
  for i = 1, 65536 do
    too_many[i] = ''
  end
  local p1, e1 = message_encoder.encode_watched_files(too_many)
  eq(p1, nil)
  eq(e1, 'too many watched files')

  local p2, e2 = message_encoder.encode_watched_files({ string.rep('x', 65536) })
  eq(p2, nil)
  eq(e2, 'watched suffix exceeds 65535 bytes')
end

T['REQUEST_FILE'] = MiniTest.new_set()

T['REQUEST_FILE']['encodes opcode prefix and UTF-8 suffix'] = function()
  eq(message_encoder.encode_request_file('src/index.ts'), '\x23src/index.ts')
  local utf8_suffix = 'docs/日本語/notes.md'
  eq(message_encoder.encode_request_file(utf8_suffix), '\x23' .. utf8_suffix)
end

T['FILE_UPDATE'] = MiniTest.new_set()

T['FILE_UPDATE']['encodes header with big-endian u16 length including >255-byte ends_with'] = function()
  local short_hdr, short_err = message_encoder.encode_file_update_header('app.js')
  eq(short_err, nil)
  eq(short_hdr, '\x20\x00\x06app.js')

  local long_ends_with = string.rep('p', 300)
  local long_hdr, long_err = message_encoder.encode_file_update_header(long_ends_with)
  eq(long_err, nil)
  eq(long_hdr, '\x20\x01\x2C' .. long_ends_with)
end

T['FILE_UPDATE']['returns plain header string for 0-byte contents'] = function()
  local payload, err = message_encoder.encode_file_update('styles/main.css', '')
  eq(err, nil)
  eq(type(payload), 'string')
  eq(payload, '\x20\x00\x0Fstyles/main.css')
end

T['FILE_UPDATE']['returns scatter-gather pair preserving exact opaque binary contents'] = function()
  local contents = '\x00\xFF\xFE\x80\xC0\xAFbinary\nbody\x00'
  local payload, err = message_encoder.encode_file_update('data.bin', contents)
  eq(err, nil)
  eq(type(payload), 'table')
  ---@cast payload string[]
  eq(#payload, 2)
  eq(payload[1], '\x20\x00\x08data.bin')
  eq(payload[2], contents)
end

T['FILE_UPDATE']['rejects >65535-byte raw_ends_with in header and full encode'] = function()
  local too_long = string.rep('z', 65536)

  local h, herr = message_encoder.encode_file_update_header(too_long)
  eq(h, nil)
  eq(herr, 'ends_with exceeds 65535 bytes')

  local p, perr = message_encoder.encode_file_update(too_long, 'body')
  eq(p, nil)
  eq(perr, 'ends_with exceeds 65535 bytes')
end

return T
