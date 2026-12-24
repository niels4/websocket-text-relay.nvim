local bit = require('bit')

local M = {}

M.WS_ACCEPT_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

local B64_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

---@param data string
---@return string
M.base64_encode = function(data)
  local len = #data
  ---@type string[]
  local out = {}
  local idx = 1
  while idx <= len do
    local a = data:byte(idx) or 0
    local b = data:byte(idx + 1)
    local c = data:byte(idx + 2)
    local v = bit.bor(bit.lshift(a, 16), bit.lshift(b or 0, 8), c or 0)
    local i1 = bit.band(bit.rshift(v, 18), 63) + 1
    local i2 = bit.band(bit.rshift(v, 12), 63) + 1
    local i3 = bit.band(bit.rshift(v, 6), 63) + 1
    local i4 = bit.band(v, 63) + 1
    table.insert(out, B64_ALPHABET:sub(i1, i1))
    table.insert(out, B64_ALPHABET:sub(i2, i2))
    table.insert(out, b and B64_ALPHABET:sub(i3, i3) or '=')
    table.insert(out, c and B64_ALPHABET:sub(i4, i4) or '=')
    idx = idx + 3
  end
  return table.concat(out)
end

---@param v integer
---@return string
local function u32be(v)
  return string.char(bit.band(bit.rshift(v, 24), 0xff), bit.band(bit.rshift(v, 16), 0xff), bit.band(bit.rshift(v, 8), 0xff), bit.band(v, 0xff))
end

---@param msg string
---@return string
M.sha1_binary = function(msg)
  local len = #msg
  local bit_len_hi = math.floor(len / 0x20000000)
  local bit_len_lo = bit.lshift(len, 3)

  local pad_len = 64 - ((len + 9) % 64)
  if pad_len == 64 then
    pad_len = 0
  end

  local padded = msg .. '\128' .. string.rep('\0', pad_len) .. u32be(bit_len_hi) .. u32be(bit_len_lo)

  local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
  ---@type integer[]
  local w = {}

  for chunk = 1, #padded, 64 do
    for i = 0, 15 do
      local o = chunk + i * 4
      local b1 = padded:byte(o) or 0
      local b2 = padded:byte(o + 1) or 0
      local b3 = padded:byte(o + 2) or 0
      local b4 = padded:byte(o + 3) or 0
      w[i] = bit.bor(bit.lshift(b1, 24), bit.lshift(b2, 16), bit.lshift(b3, 8), b4)
    end
    for i = 16, 79 do
      w[i] = bit.rol(bit.bxor(w[i - 3] or 0, w[i - 8] or 0, w[i - 14] or 0, w[i - 16] or 0), 1)
    end

    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 0, 79 do
      local f, k
      if i < 20 then
        f = bit.bor(bit.band(b, c), bit.band(bit.bnot(b), d))
        k = 0x5A827999
      elseif i < 40 then
        f = bit.bxor(b, c, d)
        k = 0x6ED9EBA1
      elseif i < 60 then
        f = bit.bor(bit.band(b, c), bit.band(b, d), bit.band(c, d))
        k = 0x8F1BBCDC
      else
        f = bit.bxor(b, c, d)
        k = 0xCA62C1D6
      end
      local temp = (bit.rol(a, 5) + f + e + k + (w[i] or 0)) % 0x100000000
      e, d, c, b, a = d, c, bit.rol(b, 30), a, temp
    end

    h0 = (h0 + a) % 0x100000000
    h1 = (h1 + b) % 0x100000000
    h2 = (h2 + c) % 0x100000000
    h3 = (h3 + d) % 0x100000000
    h4 = (h4 + e) % 0x100000000
  end

  return u32be(h0) .. u32be(h1) .. u32be(h2) .. u32be(h3) .. u32be(h4)
end

---Compute the RFC 6455 Sec-WebSocket-Accept value for a client Sec-WebSocket-Key.
---@param sec_websocket_key string
---@return string
M.compute_accept_key = function(sec_websocket_key)
  return M.base64_encode(M.sha1_binary(sec_websocket_key .. M.WS_ACCEPT_GUID))
end

---@param header_value? string
---@param expected string Lowercase token to match.
---@return boolean
M.has_header_token = function(header_value, expected)
  if not header_value then
    return false
  end
  for token in header_value:lower():gmatch('[^,]+') do
    if token:match('^%s*(.-)%s*$') == expected then
      return true
    end
  end
  return false
end

---Generate a random 16-byte base64-encoded RFC 6455 Sec-WebSocket-Key using `vim.uv.random(16)`.
---@return string? key
---@return string? err
M.generate_websocket_key = function()
  local bytes, rand_err = vim.uv.random(16)
  if not bytes then
    return nil, tostring(rand_err)
  end
  return M.base64_encode(bytes), nil
end

return M
