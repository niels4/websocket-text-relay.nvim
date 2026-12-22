local bit = require('bit')

local MAX_HTTP_HEADER_BYTES = 8192
local WS_ACCEPT_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

---@class HttpServerOpts
---@field host string
---@field port integer
---@field on_upgrade fun(client: uv.uv_tcp_t, req: WtrHttpRequest, leftover: string)

---@class WtrHttpRequest
---@field method string
---@field target string
---@field version string
---@field headers table<string, string>
---@field raw string

---@class WtrHttpRejection
---@field status string
---@field body string
---@field headers? string[]

local M = {}

---@type uv.uv_tcp_t?
local server = nil

---@type table<uv.uv_tcp_t, true>
local clients = {}

local B64_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

---@param data string
---@return string
local function base64_encode(data)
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
local function sha1_binary(msg)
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
  return base64_encode(sha1_binary(sec_websocket_key .. WS_ACCEPT_GUID))
end

---@param handle uv.uv_tcp_t
M.close_client = function(handle)
  clients[handle] = nil
  if not handle:is_closing() then
    handle:read_stop()
    handle:close()
  end
end

---@param handle uv.uv_tcp_t
---@param status string
---@param body string
---@param extra_headers? string[]
local function send_http_error(handle, status, body, extra_headers)
  local lines = {
    'HTTP/1.1 ' .. status,
    'Content-Type: text/plain; charset=utf-8',
    'Content-Length: ' .. tostring(#body),
    'Connection: close',
  }
  if extra_headers then
    for _, h in ipairs(extra_headers) do
      table.insert(lines, h)
    end
  end
  local response = table.concat(lines, '\r\n') .. '\r\n\r\n' .. body
  handle:write(response, function()
    M.close_client(handle)
  end)
end

---Parse raw HTTP/1.1 request head (up to `\r\n\r\n`) into method, target, version, and lowercased headers.
---@param raw string
---@return WtrHttpRequest?
M.parse_http_request = function(raw)
  local head_end = raw:find('\r\n\r\n', 1, true)
  if not head_end then
    return nil
  end

  local head = raw:sub(1, head_end - 1)
  local first_crlf = head:find('\r\n', 1, true)
  local request_line = first_crlf and head:sub(1, first_crlf - 1) or head

  local method, target, version = request_line:match('^(%S+)%s+(%S+)%s+(%S+)$')
  if not method or not target or not version then
    return nil
  end

  ---@type table<string, string>
  local headers = {}
  if first_crlf then
    local rest = head:sub(first_crlf + 2)
    for line in (rest .. '\r\n'):gmatch('(.-)\r\n') do
      local name, value = line:match('^([^:]+):%s*(.-)%s*$')
      if name and value then
        local key = name:lower()
        ---@type string?
        local existing = headers[key]
        if existing then
          headers[key] = existing .. ', ' .. value
        else
          headers[key] = value
        end
      end
    end
  end

  return {
    method = method,
    target = target,
    version = version,
    headers = headers,
    raw = head,
  }
end

---@param header_value? string
---@param expected string Lowercase token to match.
---@return boolean
local function has_header_token(header_value, expected)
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

---Validate an HTTP request as an RFC 6455 WebSocket upgrade handshake.
---Returns nil when valid, or an HTTP rejection descriptor.
---@param req WtrHttpRequest
---@return WtrHttpRejection?
M.validate_upgrade_request = function(req)
  if req.method ~= 'GET' then
    return {
      status = '405 Method Not Allowed',
      body = 'Only GET is allowed for WebSocket upgrade\n',
      headers = { 'Allow: GET' },
    }
  end

  if req.version ~= 'HTTP/1.1' then
    return {
      status = '505 HTTP Version Not Supported',
      body = 'HTTP/1.1 is required for WebSocket upgrade\n',
    }
  end

  local host = req.headers['host']
  if not host or host == '' or host:find('[%s,]') then
    return {
      status = '400 Bad Request',
      body = 'Missing or invalid Host header\n',
    }
  end

  if not has_header_token(req.headers['upgrade'], 'websocket') or not has_header_token(req.headers['connection'], 'upgrade') then
    return {
      status = '426 Upgrade Required',
      body = 'Expected WebSocket upgrade request\n',
      headers = { 'Upgrade: websocket' },
    }
  end

  if req.headers['sec-websocket-version'] ~= '13' then
    return {
      status = '426 Upgrade Required',
      body = 'Unsupported or missing Sec-WebSocket-Version\n',
      headers = { 'Sec-WebSocket-Version: 13' },
    }
  end

  local key = req.headers['sec-websocket-key']
  if not key or #key ~= 24 or not key:match('^[A-Za-z0-9+/]+[AQgw]==$') then
    return {
      status = '400 Bad Request',
      body = 'Missing or invalid Sec-WebSocket-Key\n',
    }
  end

  return nil
end

---Check whether an HTTP request is a valid RFC 6455 WebSocket upgrade request.
---@param req WtrHttpRequest
---@return boolean
M.is_upgrade_request = function(req)
  return M.validate_upgrade_request(req) == nil
end

---@param client uv.uv_tcp_t
---@param opts HttpServerOpts
local function handle_client(client, opts)
  ---@type string[]
  local chunks = {}
  local total_bytes = 0
  local handled = false

  client:read_start(function(read_err, chunk)
    if handled then
      return
    end

    if read_err or not chunk then
      M.close_client(client)
      return
    end

    total_bytes = total_bytes + #chunk
    if total_bytes > MAX_HTTP_HEADER_BYTES then
      handled = true
      client:read_stop()
      send_http_error(client, '431 Request Header Fields Too Large', 'Headers too large\n')
      return
    end

    table.insert(chunks, chunk)
    local raw = table.concat(chunks)
    local head_end = raw:find('\r\n\r\n', 1, true)
    if not head_end then
      return
    end

    handled = true
    client:read_stop()

    local req = M.parse_http_request(raw)
    if not req then
      send_http_error(client, '400 Bad Request', 'Malformed HTTP request\n')
      return
    end

    local rejection = M.validate_upgrade_request(req)
    if rejection then
      send_http_error(client, rejection.status, rejection.body, rejection.headers)
      return
    end

    local leftover = raw:sub(head_end + 4)
    local accept = M.compute_accept_key(req.headers['sec-websocket-key'])
    local response = table.concat({
      'HTTP/1.1 101 Switching Protocols',
      'Upgrade: websocket',
      'Connection: Upgrade',
      'Sec-WebSocket-Accept: ' .. accept,
      '',
      '',
    }, '\r\n')

    client:write(response, function(write_err)
      if write_err then
        M.close_client(client)
        return
      end
      opts.on_upgrade(client, req, leftover)
    end)
  end)
end

---@return integer?
M.get_port = function()
  if not server then
    return nil
  end
  local info = server:getsockname()
  return info and info.port or nil
end

---@param opts HttpServerOpts
---@return integer? port
---@return string? err
M.start = function(opts)
  if server then
    local info = server:getsockname()
    return info and info.port or nil, nil
  end

  local tcp, tcp_err = vim.uv.new_tcp()
  if not tcp then
    vim.notify('Failed to create TCP handle: ' .. tostring(tcp_err), vim.log.levels.ERROR)
    return nil, tostring(tcp_err)
  end

  local bind_ok, bind_err = tcp:bind(opts.host, opts.port)
  if not bind_ok then
    tcp:close()
    vim.notify(('Failed to bind %s:%d: %s'):format(opts.host, opts.port, tostring(bind_err)), vim.log.levels.ERROR)
    return nil, tostring(bind_err)
  end

  local listen_ok, listen_err = tcp:listen(128, function(conn_err)
    if conn_err then
      vim.schedule(function()
        vim.notify('TCP listen error: ' .. tostring(conn_err), vim.log.levels.ERROR)
      end)
      return
    end

    local client = vim.uv.new_tcp()
    if not client then
      return
    end

    local accept_ok = tcp:accept(client)
    if not accept_ok then
      client:close()
      return
    end

    clients[client] = true
    handle_client(client, opts)
  end)

  if not listen_ok then
    tcp:close()
    vim.notify(('Failed to listen on %s:%d: %s'):format(opts.host, opts.port, tostring(listen_err)), vim.log.levels.ERROR)
    return nil, tostring(listen_err)
  end

  server = tcp
  local sockname = tcp:getsockname()
  local bound_port = sockname and sockname.port or opts.port
  return bound_port, nil
end

M.stop = function()
  for client in pairs(clients) do
    M.close_client(client)
  end

  if server then
    local handle = server
    server = nil
    if not handle:is_closing() then
      handle:close()
    end
  end
end

return M
