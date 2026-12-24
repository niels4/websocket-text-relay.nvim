local bit = require('bit')

---@alias WsSendPayload string|string[]
---@alias WsSendFn fun(payload: WsSendPayload)

local M = {}

---@enum WsResponseApiCode
M.RESPONSE_API_CODES = {
  FILE_UPDATE = 0x20,
  WATCHED_FILES = 0x21,
  LOG = 0x22,
  REQUEST_FILE = 0x23,
  ECHO_RESPONSE = 0xFD,
}

---@enum WsLogLevel
M.LOG_LEVELS = {
  DEBUG = 0x00,
  INFO = 0x01,
  WARN = 0x02,
  ERROR = 0x03,
}

local RESPONSE_API_CODES = M.RESPONSE_API_CODES
local ECHO_RESPONSE_PREFIX = string.char(RESPONSE_API_CODES.ECHO_RESPONSE)
local MAX_U16 = 65535

---@param n integer
---@return string
local function u16_be(n)
  return string.char(bit.band(bit.rshift(n, 8), 0xFF), bit.band(n, 0xFF))
end

---Encode `LOG` (`0x22`): `[0x22 (u8)] [level (u8)] [message (rem bytes)]`.
---@param level integer
---@param message string
---@return string
M.encode_log = function(level, message)
  return string.char(RESPONSE_API_CODES.LOG, bit.band(level, 0xFF)) .. message
end

---Encode `ECHO_RESPONSE` (`0xFD`): `[0xFD (u8)] [data (rem bytes)]` via scatter-gather when non-empty.
---@param raw_message string
---@param data_offset integer
---@return WsSendPayload
M.encode_echo_response = function(raw_message, data_offset)
  if data_offset > #raw_message then
    return ECHO_RESPONSE_PREFIX
  end
  local data = raw_message:sub(data_offset)
  return { ECHO_RESPONSE_PREFIX, data }
end

---Encode `WATCHED_FILES` (`0x21`): `[0x21 (u8)] [count (u16 BE)] ([len_i (u16 BE)] [suffix_i]) ...`.
---Returns `(nil, err)` if `#suffixes > 65535` or any `#suffix > 65535`.
---@param suffixes string[]
---@return string? payload
---@return string? err
M.encode_watched_files = function(suffixes)
  local count = #suffixes
  if count > MAX_U16 then
    return nil, 'too many watched files'
  end
  ---@type string[]
  local parts = { string.char(RESPONSE_API_CODES.WATCHED_FILES) .. u16_be(count) }
  for _, suffix in ipairs(suffixes) do
    local len = #suffix
    if len > MAX_U16 then
      return nil, 'watched suffix exceeds 65535 bytes'
    end
    parts[#parts + 1] = u16_be(len)
    parts[#parts + 1] = suffix
  end
  return table.concat(parts), nil
end

---Encode `REQUEST_FILE` (`0x23`): `[0x23 (u8)] [norm_suffix (rem bytes)]`.
---@param norm_suffix string
---@return string
M.encode_request_file = function(norm_suffix)
  return string.char(RESPONSE_API_CODES.REQUEST_FILE) .. norm_suffix
end

---Encode `FILE_UPDATE` (`0x20`) header: `[0x20 (u8)] [ends_with_len (u16 BE)] [raw_ends_with]`.
---Returns `(nil, err)` if `#raw_ends_with > 65535`.
---@param raw_ends_with string
---@return string? header
---@return string? err
M.encode_file_update_header = function(raw_ends_with)
  local len = #raw_ends_with
  if len > MAX_U16 then
    return nil, 'ends_with exceeds 65535 bytes'
  end
  return string.char(RESPONSE_API_CODES.FILE_UPDATE) .. u16_be(len) .. raw_ends_with, nil
end

---Encode `FILE_UPDATE` (`0x20`): returns `header` when `#contents == 0`, or `{ header, contents }` when `#contents > 0`.
---Returns `(nil, err)` if `#raw_ends_with > 65535`.
---@param raw_ends_with string
---@param contents string
---@return WsSendPayload? payload
---@return string? err
M.encode_file_update = function(raw_ends_with, contents)
  local header, err = M.encode_file_update_header(raw_ends_with)
  if not header then
    return nil, err
  end
  if #contents == 0 then
    return header, nil
  end
  return { header, contents }, nil
end

return M
