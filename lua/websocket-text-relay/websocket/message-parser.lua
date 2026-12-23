local bit = require('bit')

local M = {}

---@enum WsRequestApiCode
M.REQUEST_API_CODES = {
  INIT = 0x01,
  WATCH_FILE = 0x02,
  UNWATCH_FILE = 0x03,
  RELAY_FILE = 0x04,
  ECHO_REQUEST = 0xFC,
}

local REQUEST_API_CODES = M.REQUEST_API_CODES

local MAX_INIT_NAME_BYTES = 256
local MAX_ENDS_WITH_BYTES = 1024
local MAX_FILE_NAME_BYTES = 4096

---@class WsInitMessage
---@field api_code 1
---@field is_editor boolean
---@field pid? integer
---@field name string

---@class WsWatchFileMessage
---@field api_code 2
---@field ends_with string

---@class WsUnwatchFileMessage
---@field api_code 3
---@field ends_with string

---@class WsRelayFileMessage
---@field api_code 4
---@field file_name string
---@field raw_message string
---@field contents_offset integer

---@class WsEchoRequestMessage
---@field api_code 252
---@field raw_message string
---@field data_offset integer

---@alias WsRequestMessage
---| WsInitMessage
---| WsWatchFileMessage
---| WsUnwatchFileMessage
---| WsRelayFileMessage
---| WsEchoRequestMessage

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

---@param message string
---@param label string
---@return string? ends_with
---@return string? err
local function parse_ends_with(message, label)
  local ends_with = message:sub(2)
  if #ends_with == 0 then
    return nil, ('Malformed %s: ends_with must be non-empty'):format(label)
  end
  if #ends_with > MAX_ENDS_WITH_BYTES then
    return nil, ('Malformed %s: ends_with exceeds %d bytes'):format(label, MAX_ENDS_WITH_BYTES)
  end
  if not is_valid_metadata_string(ends_with) then
    return nil, ('Malformed %s: ends_with must be valid printable UTF-8'):format(label)
  end
  return ends_with, nil
end

---@param message string
---@return WsInitMessage? parsed
---@return string? err
local function parse_init(message)
  if #message < 2 then
    return nil, 'Malformed INIT: missing is_editor byte'
  end
  local is_editor_byte = message:byte(2)
  if is_editor_byte ~= 0 and is_editor_byte ~= 1 then
    return nil, 'Malformed INIT: is_editor must be 0 or 1'
  end
  if #message < 6 then
    return nil, 'Malformed INIT: missing pid'
  end
  local b1, b2, b3, b4 = message:byte(3, 6)
  if not b1 or not b2 or not b3 or not b4 then
    return nil, 'Malformed INIT: missing pid'
  end
  local pid_raw = math.floor(b1 * 0x1000000 + b2 * 0x10000 + b3 * 0x100 + b4)
  ---@type integer?
  local pid = pid_raw > 0 and pid_raw or nil
  local name = message:sub(7)
  if #name > MAX_INIT_NAME_BYTES then
    return nil, ('Malformed INIT: name exceeds %d bytes'):format(MAX_INIT_NAME_BYTES)
  end
  if not is_valid_metadata_string(name) then
    return nil, 'Malformed INIT: name must be valid printable UTF-8'
  end
  return {
    api_code = REQUEST_API_CODES.INIT,
    is_editor = is_editor_byte == 1,
    pid = pid,
    name = name,
  }, nil
end

---@param message string
---@return WsWatchFileMessage? parsed
---@return string? err
local function parse_watch_file(message)
  local ends_with, err = parse_ends_with(message, 'WATCH_FILE')
  if not ends_with then
    return nil, err
  end
  return {
    api_code = REQUEST_API_CODES.WATCH_FILE,
    ends_with = ends_with,
  }, nil
end

---@param message string
---@return WsUnwatchFileMessage? parsed
---@return string? err
local function parse_unwatch_file(message)
  local ends_with, err = parse_ends_with(message, 'UNWATCH_FILE')
  if not ends_with then
    return nil, err
  end
  return {
    api_code = REQUEST_API_CODES.UNWATCH_FILE,
    ends_with = ends_with,
  }, nil
end

---@param message string
---@return WsRelayFileMessage? parsed
---@return string? err
local function parse_relay_file(message)
  if #message < 3 then
    return nil, 'Malformed RELAY_FILE: missing file_name_len'
  end
  local hi, lo = message:byte(2, 3)
  if not hi or not lo then
    return nil, 'Malformed RELAY_FILE: missing file_name_len'
  end
  local file_name_len = bit.bor(bit.lshift(hi, 8), lo)
  if file_name_len == 0 then
    return nil, 'Malformed RELAY_FILE: file_name must be non-empty'
  end
  if file_name_len > MAX_FILE_NAME_BYTES then
    return nil, ('Malformed RELAY_FILE: file_name exceeds %d bytes'):format(MAX_FILE_NAME_BYTES)
  end
  if #message < 3 + file_name_len then
    return nil, 'Malformed RELAY_FILE: truncated file_name'
  end
  local file_name = message:sub(4, 3 + file_name_len)
  if not is_valid_metadata_string(file_name) then
    return nil, 'Malformed RELAY_FILE: file_name must be valid printable UTF-8'
  end
  return {
    api_code = REQUEST_API_CODES.RELAY_FILE,
    file_name = file_name,
    raw_message = message,
    contents_offset = 4 + file_name_len,
  }, nil
end

---@param message string
---@return WsEchoRequestMessage? parsed
---@return string? err
local function parse_echo_request(message)
  return {
    api_code = REQUEST_API_CODES.ECHO_REQUEST,
    raw_message = message,
    data_offset = 2,
  }, nil
end

---@type table<integer, fun(message: string): WsRequestMessage?, string?>
local parsers = {
  [REQUEST_API_CODES.INIT] = parse_init,
  [REQUEST_API_CODES.WATCH_FILE] = parse_watch_file,
  [REQUEST_API_CODES.UNWATCH_FILE] = parse_unwatch_file,
  [REQUEST_API_CODES.RELAY_FILE] = parse_relay_file,
  [REQUEST_API_CODES.ECHO_REQUEST] = parse_echo_request,
}

---Parse a raw client binary message into a typed `WsRequestMessage` tagged by `api_code`.
---@param message string
---@return WsRequestMessage? parsed
---@return string? err
M.parse = function(message)
  local api_code = message:byte(1)
  if not api_code then
    return nil, 'Empty binary message'
  end

  local parser = parsers[api_code]
  if not parser then
    return nil, ('Unsupported api_code: 0x%02X'):format(api_code)
  end

  return parser(message)
end

return M
