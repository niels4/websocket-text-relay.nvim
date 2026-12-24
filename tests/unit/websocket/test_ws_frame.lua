local bit = require('bit')
local buffer = require('string.buffer')
local MiniTest = require('mini.test')
local ws_frame = require('websocket-text-relay.websocket.ws-frame')
local ws_server = require('websocket-text-relay.websocket.ws-server')

local eq = MiniTest.expect.equality

local T = MiniTest.new_set()

---@param len integer
---@return string
local function make_bytes(len)
  ---@type string[]
  local parts = {}
  for i = 1, len do
    parts[i] = string.char((i * 37 + len) % 256)
  end
  return table.concat(parts)
end

T['ws-server re-exports all public framing helpers from ws-frame'] = function()
  eq(ws_server.encode_frame_header, ws_frame.encode_frame_header)
  eq(ws_server.encode_frame, ws_frame.encode_frame)
  eq(ws_server.build_frame_chunks, ws_frame.build_frame_chunks)
  eq(ws_server.encode_close_frame, ws_frame.encode_close_frame)
  eq(ws_server.parse_close_payload, ws_frame.parse_close_payload)
  eq(ws_server.decode_frame_buffer, ws_frame.decode_frame_buffer)
  eq(ws_server.new_message_assembler, ws_frame.new_message_assembler)
end

T['encode_masked_frame_header produces exact 6-, 8-, and 14-byte headers'] = function()
  local mask = string.char(0x12, 0x34, 0x56, 0x78)

  local h0 = ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 0, mask)
  eq(#h0, 6)
  eq(h0, string.char(0x82, 0x80) .. mask)

  local h125 = ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 125, mask)
  eq(#h125, 6)
  eq(h125, string.char(0x82, bit.bor(0x80, 125)) .. mask)

  local h126 = ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 126, mask)
  eq(#h126, 8)
  eq(h126, string.char(0x82, bit.bor(0x80, 126), 0x00, 126) .. mask)

  local h65535 = ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 65535, mask)
  eq(#h65535, 8)
  eq(h65535, string.char(0x82, bit.bor(0x80, 126), 0xff, 0xff) .. mask)

  local h65536 = ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 65536, mask)
  eq(#h65536, 14)
  eq(h65536, string.char(0x82, bit.bor(0x80, 127), 0, 0, 0, 0, 0, 1, 0, 0) .. mask)
end

T['encode_masked_frame_header rejects invalid lengths, control >125, and invalid mask keys'] = function()
  local mask = 'abcd'
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.BINARY, -1, mask), false)
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.PING, 126, mask), false)
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.CLOSE, 126, mask), false)
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.BINARY, 1, ''), false)
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.BINARY, 1, 'abc'), false)
  eq(pcall(ws_frame.encode_masked_frame_header, ws_frame.OPCODE.BINARY, 1, 'abcde'), false)
end

T['encode_masked_frame round-trips across 0, <126, 126..65535, and >=65536 bytes'] = function()
  local cases = {
    { len = 0, hdr_len = 6 },
    { len = 1, hdr_len = 6 },
    { len = 3, hdr_len = 6 },
    { len = 7, hdr_len = 6 },
    { len = 8, hdr_len = 6 },
    { len = 125, hdr_len = 6 },
    { len = 126, hdr_len = 8 },
    { len = 1024, hdr_len = 8 },
    { len = 65535, hdr_len = 8 },
    { len = 65536, hdr_len = 14 },
    { len = 70000, hdr_len = 14 },
  }
  local masks = {
    string.char(0xfe, 0xdc, 0xba, 0x98),
    string.char(0x00, 0x00, 0x00, 0x00),
  }

  for _, mask in ipairs(masks) do
    for _, case in ipairs(cases) do
      local payload = make_bytes(case.len)
      local frame, err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, payload, mask)
      eq(err, nil)
      eq(frame ~= nil, true)
      ---@cast frame string
      eq(#frame, case.hdr_len + case.len)
      eq(frame:sub(1, case.hdr_len), ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, case.len, mask))

      local rx = buffer.new(#frame + 16)
      rx:put(frame)
      local decoded, dec_err = ws_frame.decode_frame_buffer(rx, true)
      rx:free()
      eq(dec_err, nil)
      eq(decoded ~= nil, true)
      ---@cast decoded WtrWsFrame
      eq(decoded.fin, true)
      eq(decoded.opcode, ws_frame.OPCODE.BINARY)
      eq(decoded.masked, true)
      eq(decoded.payload, payload)
    end
  end
end

T['encode_masked_frame handles scatter-gather string[] payloads with empty and unaligned parts'] = function()
  local mask = string.char(0xa5, 0x5a, 0x0f, 0xf0)

  local empty_frame, empty_err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, { '', '' }, mask)
  eq(empty_err, nil)
  eq(empty_frame, ws_frame.encode_masked_frame_header(ws_frame.OPCODE.BINARY, 0, mask))

  local parts = { '', 'H', 'el', '', 'lo, ', string.rep('x', 123), '', '!' }
  local expected_payload = table.concat(parts)
  local frame, err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, parts, mask)
  eq(err, nil)
  eq(frame ~= nil, true)
  ---@cast frame string
  local single_frame, single_err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, expected_payload, mask)
  eq(single_err, nil)
  eq(frame, single_frame)

  local rx = buffer.new(#frame + 16)
  rx:put(frame)
  local decoded, dec_err = ws_frame.decode_frame_buffer(rx, true)
  rx:free()
  eq(dec_err, nil)
  eq(decoded ~= nil, true)
  ---@cast decoded WtrWsFrame
  eq(decoded.payload, expected_payload)

  -- >=65536 scatter-gather boundary
  local header = 'HDR:'
  local body = string.rep('z', 65536)
  local big_frame, big_err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, { header, '', body }, mask)
  eq(big_err, nil)
  eq(big_frame ~= nil, true)
  ---@cast big_frame string
  eq(#big_frame, 14 + #header + #body)

  local big_rx = buffer.new(#big_frame + 16)
  big_rx:put(big_frame)
  local big_decoded, big_dec_err = ws_frame.decode_frame_buffer(big_rx, true)
  big_rx:free()
  eq(big_dec_err, nil)
  eq(big_decoded ~= nil, true)
  ---@cast big_decoded WtrWsFrame
  eq(big_decoded.payload, header .. body)
end

T['encode_masked_frame uses vim.uv.random when mask_key is omitted'] = function()
  local payload = 'random mask payload'
  local frame, err = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, payload)
  eq(err, nil)
  eq(frame ~= nil, true)
  ---@cast frame string
  eq(#frame, 6 + #payload)

  local rx = buffer.new(#frame + 8)
  rx:put(frame)
  local decoded, dec_err = ws_frame.decode_frame_buffer(rx, true)
  rx:free()
  eq(dec_err, nil)
  eq(decoded ~= nil, true)
  ---@cast decoded WtrWsFrame
  eq(decoded.masked, true)
  eq(decoded.payload, payload)
end

T['encode_masked_frame rejects oversized, control >125B, and invalid mask_key before allocating'] = function()
  local mib = string.rep('a', 1024 * 1024)
  ---@type string[]
  local oversized_parts = {}
  for i = 1, 17 do
    oversized_parts[i] = mib
  end

  local f_big, e_big = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, oversized_parts, '1234')
  eq(f_big, nil)
  eq(e_big, 'frame payload exceeds MAX_FRAME_BYTES')

  local f_ctrl, e_ctrl = ws_frame.encode_masked_frame(ws_frame.OPCODE.PING, string.rep('p', 126), '1234')
  eq(f_ctrl, nil)
  eq(e_ctrl ~= nil, true)

  local f_short_mask, e_short_mask = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, 'hi', '123')
  eq(f_short_mask, nil)
  eq(e_short_mask ~= nil, true)

  local f_long_mask, e_long_mask = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, 'hi', '12345')
  eq(f_long_mask, nil)
  eq(e_long_mask ~= nil, true)

  local f_bad_type, e_bad_type = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, 'hi', 1234 --[[@as string]])
  eq(f_bad_type, nil)
  eq(e_bad_type ~= nil, true)
end

T['encode_masked_close_frame clamps reason to 123 bytes and round-trips'] = function()
  local mask = string.char(0x11, 0x22, 0x33, 0x44)

  local f_no_reason, e_no_reason = ws_frame.encode_masked_close_frame(1000, nil, mask)
  eq(e_no_reason, nil)
  eq(f_no_reason ~= nil, true)
  ---@cast f_no_reason string
  eq(#f_no_reason, 6 + 2)

  local rx1 = buffer.new(32)
  rx1:put(f_no_reason)
  local d1, de1 = ws_frame.decode_frame_buffer(rx1, true)
  rx1:free()
  eq(de1, nil)
  eq(d1 ~= nil, true)
  ---@cast d1 WtrWsFrame
  eq(d1.opcode, ws_frame.OPCODE.CLOSE)
  local c1, ce1 = ws_frame.parse_close_payload(d1.payload)
  eq(ce1, nil)
  eq(c1, 1000)

  local long_reason = string.rep('R', 200)
  local f_clamped, e_clamped = ws_frame.encode_masked_close_frame(1002, long_reason, mask)
  eq(e_clamped, nil)
  eq(f_clamped ~= nil, true)
  ---@cast f_clamped string
  eq(#f_clamped, 6 + 125)

  local rx2 = buffer.new(256)
  rx2:put(f_clamped)
  local d2, de2 = ws_frame.decode_frame_buffer(rx2, true)
  rx2:free()
  eq(de2, nil)
  eq(d2 ~= nil, true)
  ---@cast d2 WtrWsFrame
  eq(#d2.payload, 125)
  eq(d2.payload:sub(3), string.rep('R', 123))
  local c2, ce2 = ws_frame.parse_close_payload(d2.payload)
  eq(ce2, nil)
  eq(c2, 1002)
end

T['decode_frame_buffer rejects masked frames with 1002 when reject_masked is true'] = function()
  local masked = ws_frame.encode_masked_frame(ws_frame.OPCODE.BINARY, 'secret', '1234')
  eq(masked ~= nil, true)
  ---@cast masked string

  local rx_masked = buffer.new(64)
  rx_masked:put(masked)
  local f1, e1 = ws_frame.decode_frame_buffer(rx_masked, false, true)
  rx_masked:free()
  eq(f1, nil)
  eq(e1, 1002)

  -- Rejects masked header immediately even when payload bytes have not arrived yet
  local rx_partial = buffer.new(16)
  rx_partial:put(string.char(0x82, bit.bor(0x80, 100)))
  local f2, e2 = ws_frame.decode_frame_buffer(rx_partial, false, true)
  rx_partial:free()
  eq(f2, nil)
  eq(e2, 1002)

  -- Accepts unmasked server frames cleanly
  local unmasked = ws_frame.encode_frame(ws_frame.OPCODE.BINARY, 'from-server')
  local rx_ok = buffer.new(64)
  rx_ok:put(unmasked)
  local f3, e3 = ws_frame.decode_frame_buffer(rx_ok, false, true)
  rx_ok:free()
  eq(e3, nil)
  eq(f3 ~= nil, true)
  ---@cast f3 WtrWsFrame
  eq(f3.masked, false)
  eq(f3.payload, 'from-server')
end

return T
