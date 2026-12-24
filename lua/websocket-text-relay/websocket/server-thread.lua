---Worker thread entrypoint. Declared before all module-level locals so `lua_dump()`
---cannot capture upvalues and `emmylua_check` cannot emit `redefined-local`.
---@param cfg_json string
---@param pkg_path string
---@param ready_w integer
---@param stop_r integer
local function worker_main(cfg_json, pkg_path, ready_w, stop_r)
  local w_uv = vim.uv

  ---@type integer?
  local ready_fd = ready_w
  ---@type integer?
  local stop_fd = stop_r
  ---@type uv.uv_pipe_t?
  local ready_pipe_w = nil
  ---@type uv.uv_pipe_t?
  local stop_pipe = nil
  ---@type { start: (fun(opts: WtrOptions): integer?, string?, string?), stop: fun() }?
  local ws_server = nil
  local stopping = false
  local ready_sent = false

  ---@param handle uv.uv_handle_t?
  local function close_handle(handle)
    if handle ~= nil and not handle:is_closing() then
      handle:close()
    end
  end

  local function close_raw_ready_fd()
    if ready_fd ~= nil then
      local fd = ready_fd
      ready_fd = nil
      w_uv.fs_close(fd)
    end
  end

  local function close_raw_stop_fd()
    if stop_fd ~= nil then
      local fd = stop_fd
      stop_fd = nil
      w_uv.fs_close(fd)
    end
  end

  local function shutdown()
    if stopping then
      return
    end
    stopping = true

    if stop_pipe ~= nil then
      local sp = stop_pipe
      stop_pipe = nil
      if not sp:is_closing() then
        sp:read_stop()
        sp:close()
      end
    end

    if ws_server ~= nil then
      ws_server.stop()
    end

    if ready_pipe_w ~= nil then
      local rp = ready_pipe_w
      ready_pipe_w = nil
      close_handle(rp)
    end
  end

  ---@param payload { ok: boolean, port?: integer, err?: string, err_code?: string }
  local function send_ready(payload)
    if ready_sent then
      return
    end
    ready_sent = true

    if payload.err ~= nil then
      payload.err = tostring(payload.err):sub(1, 512)
    end
    if type(payload.err_code) == 'string' then
      payload.err_code = payload.err_code:sub(1, 64)
    else
      payload.err_code = nil
    end

    local ok_enc, encoded = pcall(vim.json.encode, payload)
    local data = (ok_enc and type(encoded) == 'string') and encoded or '{"ok":false,"err":"failed to encode ready payload"}'

    if ready_fd ~= nil then
      local pipe = w_uv.new_pipe(false)
      if pipe ~= nil then
        local open_ok = pipe:open(ready_fd)
        if open_ok then
          ready_fd = nil
          ready_pipe_w = pipe
          local write_ok = pipe:write(data, function()
            ready_pipe_w = nil
            close_handle(pipe)
          end)
          if write_ok == nil then
            ready_pipe_w = nil
            close_handle(pipe)
          end
          return
        end
        close_handle(pipe)
      end

      local fd = ready_fd
      ready_fd = nil
      w_uv.fs_write(fd, data, -1)
      w_uv.fs_close(fd)
    end
  end

  local run_ok, run_err = xpcall(function()
    if pkg_path ~= '' and package.path ~= pkg_path then
      package.path = pkg_path
    end

    local cfg_ok, cfg = pcall(vim.json.decode, cfg_json)
    if not cfg_ok or type(cfg) ~= 'table' then
      error('invalid worker config JSON: ' .. tostring(cfg))
    end

    local sp = w_uv.new_pipe(false)
    if sp == nil then
      error('failed to create stop pipe')
    end
    if stop_fd == nil then
      close_handle(sp)
      error('missing stop pipe fd')
    end
    local sp_open_ok, sp_open_err = sp:open(stop_fd)
    if not sp_open_ok then
      close_handle(sp)
      error('stop_pipe:open failed: ' .. tostring(sp_open_err))
    end
    stop_fd = nil
    stop_pipe = sp

    ws_server = require('websocket-text-relay.websocket.ws-server')

    ---@cast cfg WtrOptions
    local port, start_err, start_err_code = ws_server.start(cfg)
    if port == nil then
      shutdown()
      send_ready({
        ok = false,
        err = start_err or 'Failed to start WebSocket server',
        err_code = type(start_err_code) == 'string' and start_err_code or nil,
      })
      w_uv.run()
      return
    end

    local function on_stop(r_err, chunk)
      if r_err or not chunk or #chunk > 0 then
        shutdown()
      end
    end

    local read_ok, read_err = sp:read_start(on_stop)
    if not read_ok then
      shutdown()
      send_ready({ ok = false, err = read_err or 'Failed to read stop pipe' })
      w_uv.run()
      return
    end

    send_ready({ ok = true, port = port })
    w_uv.run()
  end, debug.traceback)

  if not run_ok then
    shutdown()
    close_raw_stop_fd()
    send_ready({ ok = false, err = tostring(run_err):sub(1, 512) })
    pcall(w_uv.run)
  end

  close_raw_ready_fd()
  close_raw_stop_fd()
end

local DEFAULT_START_TIMEOUT_MS = 5000

---@type uv.luv_thread_t?
local worker_thread = nil

---@type integer?
local stop_write_fd = nil

---@type integer?
local bound_port = nil

local starting = false

---@param fd integer
local function signal_and_close_stop_fd(fd)
  vim.uv.fs_write(fd, 'S', -1)
  vim.uv.fs_close(fd)
end

local M = {}

---@return boolean
M.is_running = function()
  return worker_thread ~= nil
end

---@return integer?
M.get_port = function()
  return bound_port
end

---Start the WebSocket + HTTP server in a dedicated `vim.uv.new_thread` worker and wait
---synchronously up to `start_timeout_ms` (default 5000 ms) for startup readiness or failure.
---Idempotent: when already running, returns `(current_port, nil)` without spawning a second thread.
---@param opts WtrOptions
---@param start_timeout_ms? integer
---@return integer? port
---@return string? err
---@return string? err_code
M.start = function(opts, start_timeout_ms)
  if worker_thread ~= nil then
    return bound_port, nil, nil
  end
  if starting then
    return nil, 'WebSocket server start already in progress', nil
  end
  local in_fast_event = vim.in_fast_event ---@type fun(): boolean
  if in_fast_event() then
    return nil, 'Cannot start WebSocket server from a fast event context', nil
  end

  ---@type number
  local timeout_ms = DEFAULT_START_TIMEOUT_MS
  if start_timeout_ms ~= nil then
    timeout_ms = start_timeout_ms
  end
  if type(timeout_ms) ~= 'number' or timeout_ms ~= timeout_ms or timeout_ms == math.huge or timeout_ms < 0 then
    return nil, 'start_timeout_ms must be a non-negative number', nil
  end

  if type(opts) ~= 'table' then
    return nil, 'opts must be a table', nil
  end

  local enc_ok, cfg_json = pcall(vim.json.encode, opts)
  if not enc_ok or type(cfg_json) ~= 'string' then
    return nil, 'Failed to encode server options: ' .. tostring(cfg_json), nil
  end

  starting = true

  ---@type integer?
  local ready_r_fd = nil
  ---@type integer?
  local ready_w_fd = nil
  ---@type integer?
  local stop_r_fd = nil
  ---@type integer?
  local stop_w_fd = nil
  ---@type uv.uv_pipe_t?
  local ready_pipe = nil

  local function close_ready_pipe()
    if ready_pipe ~= nil then
      local rp = ready_pipe
      ready_pipe = nil
      if not rp:is_closing() then
        rp:read_stop()
        rp:close()
      end
    end
  end

  local function cleanup_pre_spawn()
    close_ready_pipe()
    if ready_r_fd ~= nil then
      local fd = ready_r_fd
      ready_r_fd = nil
      vim.uv.fs_close(fd)
    end
    if ready_w_fd ~= nil then
      local fd = ready_w_fd
      ready_w_fd = nil
      vim.uv.fs_close(fd)
    end
    if stop_r_fd ~= nil then
      local fd = stop_r_fd
      stop_r_fd = nil
      vim.uv.fs_close(fd)
    end
    if stop_w_fd ~= nil then
      local fd = stop_w_fd
      stop_w_fd = nil
      vim.uv.fs_close(fd)
    end
  end

  ---@param err_msg string
  ---@return nil, string, nil
  local function fail_pre_spawn(err_msg)
    cleanup_pre_spawn()
    starting = false
    return nil, err_msg, nil
  end

  local ready_fds, ready_pipe_err = vim.uv.pipe({ nonblock = true }, { nonblock = true })
  if ready_fds == nil then
    return fail_pre_spawn('Failed to create ready pipe: ' .. tostring(ready_pipe_err))
  end
  ready_r_fd = ready_fds.read
  ready_w_fd = ready_fds.write

  local stop_fds, stop_pipe_err = vim.uv.pipe({ nonblock = true }, nil)
  if stop_fds == nil then
    return fail_pre_spawn('Failed to create stop pipe: ' .. tostring(stop_pipe_err))
  end
  stop_r_fd = stop_fds.read
  stop_w_fd = stop_fds.write

  local rp, new_pipe_err = vim.uv.new_pipe(false)
  if rp == nil then
    return fail_pre_spawn('Failed to allocate ready pipe handle: ' .. tostring(new_pipe_err))
  end
  ready_pipe = rp

  local open_ok, open_err = rp:open(ready_r_fd)
  if not open_ok then
    return fail_pre_spawn('Failed to open ready pipe: ' .. tostring(open_err))
  end
  ready_r_fd = nil

  local ready_done = false
  ---@type string[]
  local ready_chunks = {}
  ---@type string?
  local ready_read_err = nil

  local read_ok, read_err = rp:read_start(function(cb_err, chunk)
    if cb_err ~= nil then
      ready_read_err = cb_err
      ready_done = true
      close_ready_pipe()
      return
    end
    if chunk == nil then
      ready_done = true
      close_ready_pipe()
      return
    end
    if #chunk > 0 then
      ready_chunks[#ready_chunks + 1] = chunk
    end
  end)
  if not read_ok then
    return fail_pre_spawn('Failed to read ready pipe: ' .. tostring(read_err))
  end

  local thread, thread_err = vim.uv.new_thread(worker_main, cfg_json, package.path, ready_w_fd, stop_r_fd)
  if thread == nil then
    return fail_pre_spawn('Failed to spawn server thread: ' .. tostring(thread_err))
  end
  ready_w_fd = nil
  stop_r_fd = nil

  local wait_ok, waited_or_err = pcall(vim.wait, timeout_ms, function()
    return ready_done
  end, 5, true)

  close_ready_pipe()

  ---@param err_msg string
  ---@param err_code? string
  ---@return nil, string, string?
  local function abort_post_spawn(err_msg, err_code)
    if stop_w_fd ~= nil then
      local fd = stop_w_fd
      stop_w_fd = nil
      signal_and_close_stop_fd(fd)
    end
    thread:join()
    starting = false
    return nil, err_msg, err_code
  end

  if not wait_ok then
    return abort_post_spawn('Failed waiting for WebSocket server worker: ' .. tostring(waited_or_err))
  end

  if not ready_done then
    return abort_post_spawn('Timed out waiting for WebSocket server thread to start')
  end

  if ready_read_err ~= nil then
    return abort_post_spawn('Failed reading WebSocket server startup status: ' .. tostring(ready_read_err))
  end

  local raw_ready = table.concat(ready_chunks)
  if raw_ready == '' then
    return abort_post_spawn('WebSocket server thread exited without reporting startup status')
  end

  local dec_ok, decoded = pcall(vim.json.decode, raw_ready)
  if not dec_ok or type(decoded) ~= 'table' then
    return abort_post_spawn('Malformed WebSocket server startup status')
  end

  if decoded.ok ~= true then
    local err_msg = type(decoded.err) == 'string' and decoded.err ~= '' and decoded.err or 'Failed to start WebSocket server'
    local err_code = (type(decoded.err_code) == 'string' and decoded.err_code ~= '') and decoded.err_code or nil
    return abort_post_spawn(err_msg, err_code)
  end

  if type(decoded.port) ~= 'number' or decoded.port ~= decoded.port or decoded.port <= 0 or decoded.port > 65535 then
    return abort_post_spawn('WebSocket server reported an invalid port')
  end

  local port = math.floor(decoded.port)
  worker_thread = thread
  stop_write_fd = stop_w_fd
  stop_w_fd = nil
  bound_port = port
  starting = false
  return port, nil, nil
end

---Synchronously signal the worker thread to shut down, join it (`thread:join()`),
---and clear controller state. Idempotent when not running.
M.stop = function()
  local thread = worker_thread
  if thread == nil then
    return
  end

  local stop_fd = stop_write_fd
  worker_thread = nil
  stop_write_fd = nil
  bound_port = nil

  if stop_fd ~= nil then
    signal_and_close_stop_fd(stop_fd)
  end
  thread:join()
end

return M
