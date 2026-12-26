local http_api = require('websocket-text-relay.websocket.api.http-api')
local ws_hashing = require('websocket-text-relay.websocket.ws-hashing')

local MAX_HTTP_HEADER_BYTES = 8192
local DEFAULT_MAX_CONNECTIONS = 64
local DEFAULT_HANDSHAKE_TIMEOUT_MS = 5000
local DEFAULT_CLOSE_TIMEOUT_MS = 1000
local MAX_CLOSE_WRITE_QUEUE_BYTES = 8 * 1024 * 1024
local WS_SUBPROTOCOL = 'wtr.v2'

---@type table<integer, string?>
local HTTP_STATUS_TEXT = {
  [200] = 'OK',
  [400] = 'Bad Request',
  [403] = 'Forbidden',
  [404] = 'Not Found',
  [405] = 'Method Not Allowed',
  [500] = 'Internal Server Error',
  [501] = 'Not Implemented',
  [503] = 'Service Unavailable',
}

---@class HttpServerOpts
---@field host string
---@field port integer
---@field allow_network_access? boolean
---@field allowed_hosts? string[]
---@field max_connections? integer Defaults to 64.
---@field handshake_timeout_ms? integer Defaults to 5000.
---@field close_timeout_ms? integer Defaults to 1000.
---@field on_upgrade fun(client: uv.uv_tcp_t, req: WtrHttpRequest, leftover: string)

---@class WtrHttpValidationPolicy
---@field host? string Bind host (defaults to '127.0.0.1').
---@field port? integer Bound TCP port (when > 0, Host header port if present must match).
---@field allow_network_access? boolean When true, allows any syntactically valid Host hostname (port still checked if present).
---@field allowed_hosts? string[] Browser Origin allowlist entries (exact 'http(s)://host[:port]', 'host:port', or bare 'host').

---@class WtrCompiledHttpPolicy
---@field allow_network_access boolean
---@field port? integer
---@field allowed_host_names table<string, true>?
---@field has_allowed_hosts boolean
---@field exact_origins table<string, true>
---@field host_ports table<string, true>
---@field bare_hosts table<string, true>

---@class WtrClientState
---@field handshake_timer? uv.uv_timer_t
---@field close_timer? uv.uv_timer_t
---@field closing_write? boolean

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

---@type table<uv.uv_tcp_t, WtrClientState>
local clients = {}

local client_count = 0

M.compute_accept_key = ws_hashing.compute_accept_key

---@param timer uv.uv_timer_t?
local function stop_and_close_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

---@param handle uv.uv_tcp_t
local function clear_handshake_timer(handle)
  ---@type WtrClientState?
  local state = clients[handle]
  if not state then
    return
  end
  local timer = state.handshake_timer
  state.handshake_timer = nil
  stop_and_close_timer(timer)
end

---@param handle uv.uv_tcp_t
M.close_client = function(handle)
  ---@type WtrClientState?
  local state = clients[handle]
  if state then
    clients[handle] = nil
    client_count = client_count - 1
    local hs_timer = state.handshake_timer
    local cl_timer = state.close_timer
    state.handshake_timer = nil
    state.close_timer = nil
    stop_and_close_timer(hs_timer)
    stop_and_close_timer(cl_timer)
  end
  if not handle:is_closing() then
    handle:read_stop()
    handle:close()
  end
end

---Write final bytes on a client handle and close it once the write completes or the deadline expires.
---Idempotent while a close write is already in flight on a tracked handle.
---@param handle uv.uv_tcp_t
---@param data string|string[]
---@param timeout_ms? integer
M.write_and_close = function(handle, data, timeout_ms)
  ---@type WtrClientState?
  local state = clients[handle]
  if state then
    if state.closing_write then
      return
    end
    state.closing_write = true
    local prev_timer = state.close_timer
    state.close_timer = nil
    stop_and_close_timer(prev_timer)
  end

  if not handle:is_closing() then
    handle:read_stop()
  end
  clear_handshake_timer(handle)

  if handle:is_closing() or handle:get_write_queue_size() > MAX_CLOSE_WRITE_QUEUE_BYTES then
    M.close_client(handle)
    return
  end

  local close_timer = vim.uv.new_timer()
  if state and close_timer then
    state.close_timer = close_timer
  end

  local finished = false
  local function finish()
    if finished then
      return
    end
    finished = true
    local timer = close_timer
    close_timer = nil
    if state and state.close_timer == timer then
      state.close_timer = nil
    end
    stop_and_close_timer(timer)
    M.close_client(handle)
  end

  if close_timer then
    close_timer:start(timeout_ms or DEFAULT_CLOSE_TIMEOUT_MS, 0, finish)
  end

  local write_req = handle:write(data, finish)
  if not write_req then
    finish()
  end
end

---@param handle uv.uv_tcp_t
---@param status string
---@param content_type string
---@param body string
---@param extra_headers? string[]
---@param close_timeout_ms? integer
local function send_http_response(handle, status, content_type, body, extra_headers, close_timeout_ms)
  local lines = {
    'HTTP/1.1 ' .. status,
    'Content-Type: ' .. content_type,
    'Content-Length: ' .. tostring(#body),
    'Connection: close',
  }
  if extra_headers then
    for _, h in ipairs(extra_headers) do
      table.insert(lines, h)
    end
  end
  local response = table.concat(lines, '\r\n') .. '\r\n\r\n' .. body
  M.write_and_close(handle, response, close_timeout_ms)
end

---@param handle uv.uv_tcp_t
---@param status string
---@param body string
---@param extra_headers? string[]
---@param close_timeout_ms? integer
local function send_http_error(handle, status, body, extra_headers, close_timeout_ms)
  send_http_response(handle, status, 'text/plain; charset=utf-8', body, extra_headers, close_timeout_ms)
end

---Parse raw HTTP/1.1 request head (up to `\r\n\r\n`) into method, target, version, and lowercased headers.
---Ignores any trailing pipelined bytes after the first `\r\n\r\n`.
---@param raw string
---@return WtrHttpRequest?
M.parse_http_request = function(raw)
  local head_end = raw:find('\r\n\r\n', 1, true)
  if not head_end then
    return nil
  end

  local head = raw:sub(1, head_end - 1)
  if head:find('\0', 1, true) then
    return nil
  end

  local first_crlf = head:find('\r\n', 1, true)
  local request_line = first_crlf and head:sub(1, first_crlf - 1) or head
  if request_line:find('[\r\n]') then
    return nil
  end

  local method, target, version = request_line:match("^([!#$%%&'*+%-%.^_`|~0-9A-Za-z]+) ([^ \t\r\n]+) (HTTP/%d+%.%d+)$")
  if not method or not target or not version then
    return nil
  end
  if target:find('[%z\1-\31\127]') then
    return nil
  end

  ---@type table<string, string>
  local headers = {}
  if first_crlf then
    local pos = first_crlf + 2
    local head_len = #head
    while pos <= head_len do
      local next_crlf = head:find('\r\n', pos, true)
      local line = next_crlf and head:sub(pos, next_crlf - 1) or head:sub(pos)
      if #line == 0 or line:find('[\r\n]') then
        return nil
      end

      local colon = line:find(':', 1, true)
      if not colon or colon <= 1 then
        return nil
      end

      local raw_name = line:sub(1, colon - 1)
      if not raw_name:match("^[!#$%%&'*+%-%.^_`|~0-9A-Za-z]+$") then
        return nil
      end

      local raw_value = line:sub(colon + 1)
      local value = raw_value:match('^[ \t]*(.-)[ \t]*$')
      if not value or value:find('[%z\1-\8\10-\31\127]') then
        return nil
      end

      local key = raw_name:lower()
      ---@type string?
      local existing = headers[key]
      if existing then
        headers[key] = existing .. ', ' .. value
      else
        headers[key] = value
      end

      if not next_crlf then
        break
      end
      pos = next_crlf + 2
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

---@param authority? string
---@return string? host
---@return integer? port
local function parse_host_and_port(authority)
  if not authority or authority == '' or authority:find('[%s,@/?#%z\1-\31\127]') then
    return nil, nil
  end

  local s = authority:lower()
  if s:sub(1, 1) == '[' then
    local bracket, rest = s:match('^(%[[0-9a-f:]+%])(.*)$')
    if not bracket or not rest then
      return nil, nil
    end
    if not bracket:find(':', 1, true) or bracket:find(':::', 1, true) then
      return nil, nil
    end
    if rest == '' then
      return bracket, nil
    end
    local port_str = rest:match('^:([1-9]%d*)$')
    if not port_str then
      return nil, nil
    end
    local p = tonumber(port_str)
    if not p or p > 65535 then
      return nil, nil
    end
    return bracket, math.floor(p)
  end

  if s:find(':', 1, true) then
    local host, port_str = s:match('^([a-z0-9%.%-]+):([1-9]%d*)$')
    if not host or not port_str then
      return nil, nil
    end
    local p = tonumber(port_str)
    if not p or p > 65535 then
      return nil, nil
    end
    return host, math.floor(p)
  end

  if not s:match('^[a-z0-9%.%-]+$') then
    return nil, nil
  end
  return s, nil
end

---@param policy WtrHttpValidationPolicy
---@return WtrCompiledHttpPolicy
local function compile_policy(policy)
  local bind_host = (policy.host or '127.0.0.1'):lower()
  if bind_host:find(':', 1, true) and bind_host:sub(1, 1) ~= '[' then
    bind_host = '[' .. bind_host .. ']'
  end

  local allow_network_access = policy.allow_network_access == true
  ---@type table<string, true>?
  local allowed_host_names = nil
  if not allow_network_access then
    if bind_host == '127.0.0.1' or bind_host == 'localhost' or bind_host == '[::1]' or bind_host == '0.0.0.0' or bind_host == '[::]' then
      allowed_host_names = {
        ['127.0.0.1'] = true,
        ['localhost'] = true,
        ['[::1]'] = true,
      }
    else
      allowed_host_names = { [bind_host] = true }
    end
  end

  ---@type table<string, true>
  local exact_origins = {}
  ---@type table<string, true>
  local host_ports = {}
  ---@type table<string, true>
  local bare_hosts = {}

  local raw_allowed_hosts = policy.allowed_hosts
  local has_allowed_hosts = raw_allowed_hosts ~= nil and #raw_allowed_hosts > 0
  if raw_allowed_hosts then
    for _, raw_entry in ipairs(raw_allowed_hosts) do
      local trimmed = raw_entry:match('^%s*(.-)%s*$') or ''
      local e = trimmed:lower():gsub('/+$', '')
      if e ~= '' then
        if e:find('://', 1, true) then
          local scheme, authority = e:match('^(https?)://([^/%?#]+)$')
          if scheme and authority then
            local eh, ep = parse_host_and_port(authority)
            if eh then
              if (scheme == 'http' and ep == 80) or (scheme == 'https' and ep == 443) then
                ep = nil
              end
              local canon = scheme .. '://' .. eh .. (ep and (':' .. tostring(ep)) or '')
              exact_origins[canon] = true
            end
          end
        else
          local _, colon_count = e:gsub(':', '')
          if e:sub(1, 1) ~= '[' and colon_count >= 2 then
            e = '[' .. e .. ']'
          end
          local eh, ep = parse_host_and_port(e)
          if eh then
            if ep ~= nil then
              host_ports[eh .. ':' .. tostring(ep)] = true
            else
              bare_hosts[eh] = true
            end
          end
        end
      end
    end
  end

  return {
    allow_network_access = allow_network_access,
    port = policy.port,
    allowed_host_names = allowed_host_names,
    has_allowed_hosts = has_allowed_hosts,
    exact_origins = exact_origins,
    host_ports = host_ports,
    bare_hosts = bare_hosts,
  }
end

---@param req WtrHttpRequest
---@param compiled? WtrCompiledHttpPolicy
---@return WtrHttpRejection?
local function validate_http_policy(req, compiled)
  if req.method ~= 'GET' then
    return {
      status = '405 Method Not Allowed',
      body = 'Only GET is allowed\n',
      headers = { 'Allow: GET' },
    }
  end

  if req.version ~= 'HTTP/1.1' then
    return {
      status = '505 HTTP Version Not Supported',
      body = 'HTTP/1.1 is required\n',
    }
  end

  local host_name, host_port = parse_host_and_port(req.headers['host'])
  if not host_name then
    return {
      status = '400 Bad Request',
      body = 'Missing or invalid Host header\n',
    }
  end

  if compiled then
    if not compiled.allow_network_access then
      if not compiled.allowed_host_names or not compiled.allowed_host_names[host_name] then
        return {
          status = '403 Forbidden',
          body = 'Host not allowed\n',
        }
      end
    end
    if compiled.port and compiled.port > 0 and host_port ~= nil and host_port ~= compiled.port then
      return {
        status = '403 Forbidden',
        body = 'Host port not allowed\n',
      }
    end

    local origin = req.headers['origin']
    if origin ~= nil then
      local scheme, authority = origin:lower():match('^(https?)://([^/%?#]+)$')
      if not scheme or not authority then
        return {
          status = '403 Forbidden',
          body = 'Origin not allowed\n',
        }
      end
      local oh, op = parse_host_and_port(authority)
      if not oh then
        return {
          status = '403 Forbidden',
          body = 'Origin not allowed\n',
        }
      end

      local effective_port = op or (scheme == 'https' and 443 or 80)
      local norm_port = op
      if (scheme == 'http' and op == 80) or (scheme == 'https' and op == 443) then
        norm_port = nil
      end
      local canon_origin = scheme .. '://' .. oh .. (norm_port and (':' .. tostring(norm_port)) or '')

      local allowed
      if not compiled.has_allowed_hosts then
        allowed = oh == 'localhost' or oh == '127.0.0.1' or oh == '[::1]'
      else
        allowed = compiled.exact_origins[canon_origin] == true
          or compiled.host_ports[oh .. ':' .. tostring(effective_port)] == true
          or compiled.bare_hosts[oh] == true
      end

      if not allowed then
        return {
          status = '403 Forbidden',
          body = 'Origin not allowed\n',
        }
      end
    end
  end

  return nil
end

---@param req WtrHttpRequest
---@return WtrHttpRejection?
local function validate_websocket_headers(req)
  if not ws_hashing.has_header_token(req.headers['upgrade'], 'websocket') or not ws_hashing.has_header_token(req.headers['connection'], 'upgrade') then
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

---@param header_value? string
---@param expected string
---@return boolean
local function has_exact_header_token(header_value, expected)
  if not header_value then
    return false
  end
  for part in header_value:gmatch('[^,]+') do
    local trimmed = part:match('^[ \t]*(.-)[ \t]*$')
    if trimmed == expected then
      return true
    end
  end
  return false
end

---@param req WtrHttpRequest
---@param compiled? WtrCompiledHttpPolicy
---@return WtrHttpRejection?
local function validate_with_compiled(req, compiled)
  return validate_http_policy(req, compiled) or validate_websocket_headers(req)
end

---Validate an HTTP request as an RFC 6455 WebSocket upgrade handshake.
---Returns nil when valid, or an HTTP rejection descriptor.
---@param req WtrHttpRequest
---@param policy? WtrHttpValidationPolicy
---@return WtrHttpRejection?
M.validate_upgrade_request = function(req, policy)
  return validate_with_compiled(req, policy and compile_policy(policy) or nil)
end

---Check whether an HTTP request is a valid RFC 6455 WebSocket upgrade request.
---@param req WtrHttpRequest
---@param policy? WtrHttpValidationPolicy
---@return boolean
M.is_upgrade_request = function(req, policy)
  return M.validate_upgrade_request(req, policy) == nil
end

---@param client uv.uv_tcp_t
---@param opts HttpServerOpts
---@param policy WtrCompiledHttpPolicy
local function handle_client(client, opts, policy)
  local close_timeout_ms = opts.close_timeout_ms or DEFAULT_CLOSE_TIMEOUT_MS
  local handshake_timeout_ms = opts.handshake_timeout_ms or DEFAULT_HANDSHAKE_TIMEOUT_MS
  ---@type string[]
  local chunks = {}
  local total_bytes = 0
  local prev_tail = ''
  local handled = false

  ---@type WtrClientState?
  local state = clients[client]
  if state then
    local hs_timer = vim.uv.new_timer()
    if hs_timer then
      state.handshake_timer = hs_timer
      hs_timer:start(handshake_timeout_ms, 0, function()
        M.close_client(client)
      end)
    end
  end

  local read_ok = client:read_start(function(read_err, chunk)
    if handled then
      return
    end

    if read_err or not chunk then
      M.close_client(client)
      return
    end

    local search_str = prev_tail .. chunk
    local found = search_str:find('\r\n\r\n', 1, true)
    local new_total = total_bytes + #chunk

    if not found then
      if new_total > MAX_HTTP_HEADER_BYTES then
        handled = true
        send_http_error(client, '431 Request Header Fields Too Large', 'Headers too large\n', nil, close_timeout_ms)
        return
      end
      chunks[#chunks + 1] = chunk
      total_bytes = new_total
      prev_tail = search_str:sub(-3)
      return
    end

    local head_end = (total_bytes - #prev_tail) + found
    handled = true
    if head_end - 1 > MAX_HTTP_HEADER_BYTES then
      send_http_error(client, '431 Request Header Fields Too Large', 'Headers too large\n', nil, close_timeout_ms)
      return
    end

    client:read_stop()
    chunks[#chunks + 1] = chunk
    local raw = table.concat(chunks)
    local head_raw = raw:sub(1, head_end + 3)
    local leftover = raw:sub(head_end + 4)

    local req = M.parse_http_request(head_raw)
    if not req then
      send_http_error(client, '400 Bad Request', 'Malformed HTTP request\n', nil, close_timeout_ms)
      return
    end

    local policy_rejection = validate_http_policy(req, policy)
    if policy_rejection then
      send_http_error(client, policy_rejection.status, policy_rejection.body, policy_rejection.headers, close_timeout_ms)
      return
    end

    if not req.headers['upgrade'] then
      local url = req.target:match('^([^?]+)') or req.target
      if #url > 1 then
        url = url:gsub('/+$', '')
        if url == '' then
          url = '/'
        end
      end
      local responded = false

      ---@param status string
      ---@param data table
      local function send_json(status, data)
        if responded then
          return
        end
        responded = true
        send_http_response(client, status, 'application/json; charset=utf-8', vim.json.encode(data), { 'Cache-Control: no-store' }, close_timeout_ms)
      end

      ---@param data table
      local function send(data)
        send_json('200 OK', data)
      end

      ---@param code integer
      ---@param data table
      local function send_error(code, data)
        local reason = HTTP_STATUS_TEXT[code] or ''
        send_json(tostring(code) .. ' ' .. reason, data)
      end

      http_api.on_request(url, send, send_error)
      if responded then
        return
      end
    end

    local ws_rejection = validate_websocket_headers(req)
    if ws_rejection then
      send_http_error(client, ws_rejection.status, ws_rejection.body, ws_rejection.headers, close_timeout_ms)
      return
    end

    local accept = M.compute_accept_key(req.headers['sec-websocket-key'])
    local response_lines = {
      'HTTP/1.1 101 Switching Protocols',
      'Upgrade: websocket',
      'Connection: Upgrade',
      'Sec-WebSocket-Accept: ' .. accept,
    }
    if has_exact_header_token(req.headers['sec-websocket-protocol'], WS_SUBPROTOCOL) then
      table.insert(response_lines, 'Sec-WebSocket-Protocol: ' .. WS_SUBPROTOCOL)
    end
    table.insert(response_lines, '')
    table.insert(response_lines, '')
    local response = table.concat(response_lines, '\r\n')

    local write_req = client:write(response, function(write_err)
      if write_err or client:is_closing() or not clients[client] then
        M.close_client(client)
        return
      end
      clear_handshake_timer(client)
      opts.on_upgrade(client, req, leftover)
    end)
    if not write_req then
      M.close_client(client)
    end
  end)

  if not read_ok then
    M.close_client(client)
  end
end

---@return integer?
M.get_port = function()
  if not server then
    return nil
  end
  local info = server:getsockname()
  return info and info.port or nil
end

---@return boolean
M.is_running = function()
  return server ~= nil
end

---@return integer
M.get_client_count = function()
  return client_count
end

---@param opts HttpServerOpts
---@return integer? port
---@return string? err
---@return string? err_code
M.start = function(opts)
  if server then
    return M.get_port(), nil, nil
  end

  local max_connections = opts.max_connections or DEFAULT_MAX_CONNECTIONS

  local tcp, tcp_err, tcp_err_code = vim.uv.new_tcp()
  if not tcp then
    return nil, tostring(tcp_err), type(tcp_err_code) == 'string' and tcp_err_code or nil
  end

  local pcall_ok, bind_ok, bind_err, bind_err_code = pcall(function()
    return tcp:bind(opts.host, opts.port)
  end)
  if not pcall_ok or not bind_ok then
    tcp:close()
    local err_msg = tostring(not pcall_ok and bind_ok or bind_err)
    local err_code = (pcall_ok and type(bind_err_code) == 'string') and bind_err_code or nil
    return nil, err_msg, err_code
  end

  local sockname = tcp:getsockname()
  local bound_port = sockname and sockname.port or opts.port
  local policy = compile_policy({
    host = opts.host,
    port = bound_port,
    allow_network_access = opts.allow_network_access,
    allowed_hosts = opts.allowed_hosts,
  })

  local listen_ok, listen_err, listen_err_code = tcp:listen(128, function(conn_err)
    if conn_err then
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

    if client_count >= max_connections then
      client:close()
      return
    end

    clients[client] = {}
    client_count = client_count + 1
    handle_client(client, opts, policy)
  end)

  if not listen_ok then
    tcp:close()
    return nil, tostring(listen_err), type(listen_err_code) == 'string' and listen_err_code or nil
  end

  server = tcp
  return bound_port, nil, nil
end

M.stop = function()
  if server then
    local handle = server
    server = nil
    if not handle:is_closing() then
      handle:close()
    end
  end

  for client in pairs(clients) do
    M.close_client(client)
  end
end

return M
