local bit = require('bit')
local message_encoder = require('websocket-text-relay.websocket.message-encoder')
local message_parser = require('websocket-text-relay.websocket.message-parser')

local M = {}

---@class WsFileUpdateServerMessage
---@field api_code 32
---@field ends_with string
---@field contents string

---@class WsWatchedFilesServerMessage
---@field api_code 33
---@field files string[]

---@class WsLogServerMessage
---@field api_code 34
---@field level integer
---@field message string

---@class WsRequestFileServerMessage
---@field api_code 35
---@field ends_with string

---@class WsEchoResponseServerMessage
---@field api_code 253
---@field data string

---@class WsUnknownServerMessage
---@field api_code integer
---@field unknown true

---@alias WsServerMessage
---| WsFileUpdateServerMessage
---| WsWatchedFilesServerMessage
---| WsLogServerMessage
---| WsRequestFileServerMessage
---| WsEchoResponseServerMessage
---| WsUnknownServerMessage

M.REQUEST_API_CODES = message_parser.REQUEST_API_CODES
M.RESPONSE_API_CODES = message_encoder.RESPONSE_API_CODES
M.LOG_LEVELS = message_encoder.LOG_LEVELS

local REQUEST_API_CODES = M.REQUEST_API_CODES
local RESPONSE_API_CODES = M.RESPONSE_API_CODES
local LOG_LEVELS = M.LOG_LEVELS

local ECHO_REQUEST_PREFIX = string.char(REQUEST_API_CODES.ECHO_REQUEST)
local MAX_U32 = 0xFFFFFFFF
local MAX_INIT_NAME_BYTES = 256
local MAX_ENDS_WITH_BYTES = 1024
local MAX_FILE_NAME_BYTES = 4096

---@param n integer
---@return string
local function u16_be(n)
  return string.char(bit.band(bit.rshift(n, 8), 0xFF), bit.band(n, 0xFF))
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

---@param s string
---@param offset integer
---@return integer?
local function read_u16_be(s, offset)
  local hi, lo = s:byte(offset, offset + 1)
  if not hi or not lo then
    return nil
  end
  return bit.bor(bit.lshift(hi, 8), lo)
end

---Validate that a metadata string is well-formed UTF-8 with no NUL or ASCII control bytes (0x00..0x1F, 0x7F).
---@param s string
---@return boolean
local function is_valid_metadata_string(s)
  local i = 1
  local len = #s
  while i <= len do
    local b1 = s:byte(i)
    if not b1 then
      return false
    end
    if b1 < 0x80 then
      if b1 < 0x20 or b1 == 0x7F then
        return false
      end
      i = i + 1
    elseif b1 >= 0xC2 and b1 <= 0xDF then
      local b2 = s:byte(i + 1)
      if not b2 or b2 < 0x80 or b2 > 0xBF then
        return false
      end
      i = i + 2
    elseif b1 >= 0xE0 and b1 <= 0xEF then
      local b2, b3 = s:byte(i + 1, i + 2)
      if not b2 or not b3 or b3 < 0x80 or b3 > 0xBF then
        return false
      end
      if b1 == 0xE0 then
        if b2 < 0xA0 or b2 > 0xBF then
          return false
        end
      elseif b1 == 0xED then
        if b2 < 0x80 or b2 > 0x9F then
          return false
        end
      elseif b2 < 0x80 or b2 > 0xBF then
        return false
      end
      i = i + 3
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
      local b2, b3, b4 = s:byte(i + 1, i + 3)
      if not b2 or not b3 or not b4 or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then
        return false
      end
      if b1 == 0xF0 then
        if b2 < 0x90 or b2 > 0xBF then
          return false
        end
      elseif b1 == 0xF4 then
        if b2 < 0x80 or b2 > 0x8F then
          return false
        end
      elseif b2 < 0x80 or b2 > 0xBF then
        return false
      end
      i = i + 4
    else
      return false
    end
  end
  return true
end

---@param api_code integer
---@param ends_with string
---@return string? payload
---@return string? err
local function encode_ends_with(api_code, ends_with)
  if type(ends_with) ~= 'string' then
    return nil, 'ends_with must be a string'
  end
  if #ends_with == 0 then
    return nil, 'ends_with must be non-empty'
  end
  if #ends_with > MAX_ENDS_WITH_BYTES then
    return nil, ('ends_with exceeds %d bytes'):format(MAX_ENDS_WITH_BYTES)
  end
  if not is_valid_metadata_string(ends_with) then
    return nil, 'ends_with must be valid printable UTF-8'
  end
  return string.char(api_code) .. ends_with, nil
end

---@param is_editor boolean
---@param pid? integer Unsigned 32-bit integer (`0 <= pid <= 0xFFFFFFFF`, finite integer; defaults to 0).
---@param name? string Printable UTF-8 display name (<= 256 bytes, no 0x00..0x1F or 0x7F; defaults to '').
---@return string? payload
---@return string? err
M.encode_init = function(is_editor, pid, name)
  if type(is_editor) ~= 'boolean' then
    return nil, 'is_editor must be a boolean'
  end
  local pid_val = pid == nil and 0 or pid
  if type(pid_val) ~= 'number' or pid_val ~= pid_val or pid_val < 0 or pid_val > MAX_U32 or math.floor(pid_val) ~= pid_val then
    return nil, 'pid must be an unsigned 32-bit integer'
  end
  local name_val = name == nil and '' or name
  if type(name_val) ~= 'string' then
    return nil, 'name must be a string'
  end
  if #name_val > MAX_INIT_NAME_BYTES then
    return nil, ('name exceeds %d bytes'):format(MAX_INIT_NAME_BYTES)
  end
  if not is_valid_metadata_string(name_val) then
    return nil, 'name must be valid printable UTF-8'
  end
  return string.char(REQUEST_API_CODES.INIT, is_editor and 1 or 0) .. u32_be(pid_val) .. name_val, nil
end

---@param ends_with string Printable UTF-8 (1..1024 bytes, no 0x00..0x1F or 0x7F).
---@return string? payload
---@return string? err
M.encode_watch_file = function(ends_with)
  return encode_ends_with(REQUEST_API_CODES.WATCH_FILE, ends_with)
end

---@param ends_with string Printable UTF-8 (1..1024 bytes, no 0x00..0x1F or 0x7F).
---@return string? payload
---@return string? err
M.encode_unwatch_file = function(ends_with)
  return encode_ends_with(REQUEST_API_CODES.UNWATCH_FILE, ends_with)
end

---@param file_name string Printable UTF-8 plain filesystem path (1..4096 bytes, no 0x00..0x1F or 0x7F).
---@param contents string Raw opaque file contents (0 bytes allowed).
---@return WsSendPayload? payload Plain string when `#contents == 0`, else `{ header, contents }`.
---@return string? err
M.encode_relay_file = function(file_name, contents)
  if type(file_name) ~= 'string' then
    return nil, 'file_name must be a string'
  end
  if #file_name == 0 then
    return nil, 'file_name must be non-empty'
  end
  if #file_name > MAX_FILE_NAME_BYTES then
    return nil, ('file_name exceeds %d bytes'):format(MAX_FILE_NAME_BYTES)
  end
  if not is_valid_metadata_string(file_name) then
    return nil, 'file_name must be valid printable UTF-8'
  end
  if type(contents) ~= 'string' then
    return nil, 'contents must be a string'
  end
  local header = string.char(REQUEST_API_CODES.RELAY_FILE) .. u16_be(#file_name) .. file_name
  if #contents == 0 then
    return header, nil
  end
  return { header, contents }, nil
end

---@param data? string
---@return WsSendPayload
M.encode_echo_request = function(data)
  if data == nil or #data == 0 then
    return ECHO_REQUEST_PREFIX
  end
  return { ECHO_REQUEST_PREFIX, data }
end

---@param message string
---@return WsFileUpdateServerMessage? parsed
---@return string? err
local function parse_file_update(message)
  if #message < 3 then
    return nil, 'Malformed FILE_UPDATE: missing ends_with_len'
  end
  local ends_with_len = read_u16_be(message, 2)
  if not ends_with_len then
    return nil, 'Malformed FILE_UPDATE: missing ends_with_len'
  end
  if ends_with_len == 0 then
    return nil, 'Malformed FILE_UPDATE: ends_with must be non-empty'
  end
  if #message < 3 + ends_with_len then
    return nil, 'Malformed FILE_UPDATE: truncated ends_with'
  end
  local ends_with = message:sub(4, 3 + ends_with_len)
  if not is_valid_metadata_string(ends_with) then
    return nil, 'Malformed FILE_UPDATE: ends_with must be valid printable UTF-8'
  end
  return {
    api_code = RESPONSE_API_CODES.FILE_UPDATE,
    ends_with = ends_with,
    contents = message:sub(4 + ends_with_len),
  }, nil
end

---@param message string
---@return WsWatchedFilesServerMessage? parsed
---@return string? err
local function parse_watched_files(message)
  local msg_len = #message
  if msg_len < 3 then
    return nil, 'Malformed WATCHED_FILES: missing count'
  end
  local count = read_u16_be(message, 2)
  if not count then
    return nil, 'Malformed WATCHED_FILES: missing count'
  end
  ---@type string[]
  local files = {}
  local pos = 4
  for i = 1, count do
    if pos + 1 > msg_len then
      return nil, 'Malformed WATCHED_FILES: truncated entry length'
    end
    local entry_len = read_u16_be(message, pos)
    if not entry_len then
      return nil, 'Malformed WATCHED_FILES: truncated entry length'
    end
    pos = pos + 2
    if entry_len == 0 then
      return nil, 'Malformed WATCHED_FILES: entry must be non-empty'
    end
    if pos + entry_len - 1 > msg_len then
      return nil, 'Malformed WATCHED_FILES: truncated entry'
    end
    local suffix = message:sub(pos, pos + entry_len - 1)
    if not is_valid_metadata_string(suffix) then
      return nil, 'Malformed WATCHED_FILES: entry must be valid printable UTF-8'
    end
    files[i] = suffix
    pos = pos + entry_len
  end
  if pos ~= msg_len + 1 then
    return nil, 'Malformed WATCHED_FILES: trailing bytes'
  end
  return {
    api_code = RESPONSE_API_CODES.WATCHED_FILES,
    files = files,
  }, nil
end

---@param message string
---@return WsLogServerMessage? parsed
---@return string? err
local function parse_log(message)
  if #message < 2 then
    return nil, 'Malformed LOG: missing level byte'
  end
  local level = message:byte(2)
  if not level then
    return nil, 'Malformed LOG: missing level byte'
  end
  if level > LOG_LEVELS.ERROR then
    return nil, 'Malformed LOG: invalid level'
  end
  local log_message = message:sub(3)
  if not is_valid_metadata_string(log_message) then
    return nil, 'Malformed LOG: message must be valid printable UTF-8'
  end
  return {
    api_code = RESPONSE_API_CODES.LOG,
    level = level,
    message = log_message,
  }, nil
end

---@param message string
---@return WsRequestFileServerMessage? parsed
---@return string? err
local function parse_request_file(message)
  local ends_with = message:sub(2)
  if #ends_with == 0 then
    return nil, 'Malformed REQUEST_FILE: ends_with must be non-empty'
  end
  if not is_valid_metadata_string(ends_with) then
    return nil, 'Malformed REQUEST_FILE: ends_with must be valid printable UTF-8'
  end
  return {
    api_code = RESPONSE_API_CODES.REQUEST_FILE,
    ends_with = ends_with,
  }, nil
end

---@param message string
---@return WsEchoResponseServerMessage
local function parse_echo_response(message)
  return {
    api_code = RESPONSE_API_CODES.ECHO_RESPONSE,
    data = message:sub(2),
  }
end

---@type table<integer, (fun(message: string): WsServerMessage?, string?)?>
local parsers = {
  [RESPONSE_API_CODES.FILE_UPDATE] = parse_file_update,
  [RESPONSE_API_CODES.WATCHED_FILES] = parse_watched_files,
  [RESPONSE_API_CODES.LOG] = parse_log,
  [RESPONSE_API_CODES.REQUEST_FILE] = parse_request_file,
  [RESPONSE_API_CODES.ECHO_RESPONSE] = parse_echo_response,
}

---Parse an S -> C binary payload.
---Validation rules:
---- Rejects empty message, `0x00`, `0x01..0x1F`, and `0xFC` with `(nil, err)`.
---- Returns `{ api_code = code, unknown = true }, nil` ONLY for `0x24..0xFB` and `0xFE..0xFF`.
---- Validates printable UTF-8 (no `0x00..0x1F`, `0x7F`) on metadata strings (`FILE_UPDATE.ends_with`,
---  `WATCHED_FILES.suffix_i`, `REQUEST_FILE.ends_with`, `LOG.message`).
---- `WATCHED_FILES` rejects `len_i == 0`, truncated entries, and trailing bytes (`pos ~= #message + 1`).
---- `FILE_UPDATE` rejects `ends_with_len == 0` or truncated `ends_with`; allows 0-byte opaque `contents`.
---- `REQUEST_FILE` rejects empty `ends_with`.
---@param message string
---@return WsServerMessage? parsed
---@return string? err
M.parse_server_message = function(message)
  if type(message) ~= 'string' then
    return nil, 'Server message must be a string'
  end
  local api_code = message:byte(1)
  if not api_code then
    return nil, 'Empty binary message'
  end

  local parser = parsers[api_code]
  if parser then
    return parser(message)
  end

  if api_code == 0x00 or api_code <= 0x1F or api_code == REQUEST_API_CODES.ECHO_REQUEST then
    return nil, ('Invalid server api_code: 0x%02X'):format(api_code)
  end

  return {
    api_code = api_code,
    unknown = true,
  }, nil
end

return M
