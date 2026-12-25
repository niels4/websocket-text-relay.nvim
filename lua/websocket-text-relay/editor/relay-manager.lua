local editor_relay = require('websocket-text-relay.editor.editor-relay')
local server_thread = require('websocket-text-relay.websocket.server-thread')

---@alias WtrRelayRole 'disabled'|'server'|'client'|'reconnecting'

local M = {}

local BACKOFF_STEPS_MS = { 50, 100, 200, 500, 1000, 2000, 5000 }
local JITTER_MAX_MS = 30
local MIN_STABLE_OPEN_MS = 1000

M.BACKOFF_STEPS_MS = BACKOFF_STEPS_MS
M.JITTER_MAX_MS = JITTER_MAX_MS
M.MIN_STABLE_OPEN_MS = MIN_STABLE_OPEN_MS

---@type WtrRelayRole
local role = 'disabled'
local enabling = false
local generation = 0
---@type integer?
local active_port = nil
---@type WtrOptions?
local active_opts = nil
---@type uv.uv_timer_t?
local retry_timer = nil
---@type integer?
local opened_at_ms = nil
local retry_attempt = 0
local consecutive_fast_closes = 0

---Generate an integer in `[min, max]` using the OS CSPRNG without mutating global `math.random`.
---@param min integer
---@param max integer
---@return integer
local function random_int(min, max)
  if min >= max then
    return min
  end
  local span = max - min + 1
  local bytes = vim.uv.random(2)
  if type(bytes) == 'string' and #bytes >= 2 then
    local b1 = bytes:byte(1) or 0
    local b2 = bytes:byte(2) or 0
    return min + ((b1 * 256 + b2) % span)
  end
  local hr = vim.uv.hrtime()
  return min + (math.floor(hr) % span)
end

local function clear_retry_timer()
  local timer = retry_timer
  retry_timer = nil
  if timer ~= nil then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
  end
end

---@param attempt integer
---@return integer
local function compute_backoff_ms(attempt)
  local idx = math.max(1, math.min(attempt, #BACKOFF_STEPS_MS))
  local base = BACKOFF_STEPS_MS[idx] or 5000
  local jitter = random_int(0, JITTER_MAX_MS)
  return base + jitter
end

---@param delay_ms integer
---@param my_gen integer
---@param fn fun()
local function schedule_retry(delay_ms, my_gen, fn)
  clear_retry_timer()
  local timer = vim.uv.new_timer()
  if timer == nil then
    vim.schedule(function()
      if generation ~= my_gen or role == 'disabled' then
        return
      end
      fn()
    end)
    return
  end
  retry_timer = timer
  timer:start(delay_ms, 0, function()
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    if retry_timer == timer then
      retry_timer = nil
    end
    vim.schedule(function()
      if generation ~= my_gen or role == 'disabled' then
        return
      end
      fn()
    end)
  end)
end

---@type fun(port: integer, my_gen: integer)
local connect_editor
---@type fun(my_gen: integer)
local attempt_election

---@param my_gen integer
attempt_election = function(my_gen)
  if generation ~= my_gen or role == 'disabled' or active_opts == nil then
    return
  end

  local opts_snapshot = active_opts
  local port, _err, err_code = server_thread.start(opts_snapshot)
  if generation ~= my_gen or role == 'disabled' then
    if port ~= nil then
      server_thread.stop()
    end
    return
  end

  if port ~= nil then
    role = 'server'
    active_port = port
    retry_attempt = 0
    consecutive_fast_closes = 0
    connect_editor(port, my_gen)
  elseif err_code == 'EADDRINUSE' and opts_snapshot.port > 0 then
    -- Stay in 'reconnecting' until editor_relay's on_open confirms the host WS upgrade.
    active_port = opts_snapshot.port
    connect_editor(opts_snapshot.port, my_gen)
  else
    retry_attempt = math.min(retry_attempt + 1, #BACKOFF_STEPS_MS)
    schedule_retry(compute_backoff_ms(retry_attempt), my_gen, function()
      attempt_election(my_gen)
    end)
  end
end

---@param port integer
---@param my_gen integer
connect_editor = function(port, my_gen)
  local opts_snapshot = active_opts
  if generation ~= my_gen or role == 'disabled' or opts_snapshot == nil then
    return
  end

  editor_relay.start({
    host = opts_snapshot.host,
    port = port,
    updates_per_second = opts_snapshot.updates_per_second,
    on_open = function()
      if generation ~= my_gen or role == 'disabled' then
        return
      end
      if role == 'reconnecting' then
        role = 'client'
      end
      opened_at_ms = vim.uv.now()
    end,
    on_close = function()
      if generation ~= my_gen or role == 'disabled' then
        return
      end

      local was_open = opened_at_ms ~= nil
      local open_duration_ms = 0
      if opened_at_ms ~= nil then
        open_duration_ms = vim.uv.now() - opened_at_ms
      end
      opened_at_ms = nil

      local immediate = false
      if was_open and open_duration_ms >= MIN_STABLE_OPEN_MS then
        consecutive_fast_closes = 0
        retry_attempt = 0
        immediate = true
      elseif was_open and consecutive_fast_closes == 0 then
        consecutive_fast_closes = 1
        retry_attempt = 0
        immediate = true
      else
        consecutive_fast_closes = consecutive_fast_closes + 1
        retry_attempt = math.min(retry_attempt + 1, #BACKOFF_STEPS_MS)
        immediate = false
      end

      if role == 'server' then
        if server_thread.is_running() then
          local reconnect_port = active_port or opts_snapshot.port
          if immediate then
            connect_editor(reconnect_port, my_gen)
          else
            schedule_retry(compute_backoff_ms(retry_attempt), my_gen, function()
              connect_editor(reconnect_port, my_gen)
            end)
          end
          return
        end
      end

      role = 'reconnecting'
      if immediate then
        attempt_election(my_gen)
      else
        schedule_retry(compute_backoff_ms(retry_attempt), my_gen, function()
          attempt_election(my_gen)
        end)
      end
    end,
  })
end

---@param opts WtrOptions
---@return boolean, string?
M.enable = function(opts)
  if role ~= 'disabled' or enabling then
    return true, nil
  end

  local opts_copy = vim.deepcopy(opts)
  generation = generation + 1
  local my_gen = generation
  enabling = true
  clear_retry_timer()
  retry_attempt = 0
  opened_at_ms = nil
  consecutive_fast_closes = 0

  local port, err, err_code = server_thread.start(opts_copy)
  enabling = false

  if generation ~= my_gen then
    if port ~= nil then
      server_thread.stop()
    end
    return false, 'Relay disabled during startup'
  end

  if port ~= nil then
    role = 'server'
    active_port = port
    active_opts = opts_copy
    connect_editor(port, my_gen)
    if generation ~= my_gen then
      return false, 'Relay disabled during startup'
    end
    return true, nil
  end

  if err_code == 'EADDRINUSE' and opts_copy.port > 0 then
    role = 'client'
    active_port = opts_copy.port
    active_opts = opts_copy
    connect_editor(opts_copy.port, my_gen)
    if generation ~= my_gen then
      return false, 'Relay disabled during startup'
    end
    return true, nil
  end

  active_port = nil
  active_opts = nil
  return false, err or 'Failed to start WebSocket server'
end

---@return boolean
M.disable = function()
  if role == 'disabled' and not enabling and not server_thread.is_running() and not editor_relay.is_running() and retry_timer == nil then
    return false
  end

  enabling = false
  role = 'disabled'
  generation = generation + 1
  clear_retry_timer()
  active_port = nil
  active_opts = nil
  opened_at_ms = nil
  retry_attempt = 0
  consecutive_fast_closes = 0

  editor_relay.stop()
  server_thread.stop()
  return true
end

---@return boolean
M.is_enabled = function()
  return role ~= 'disabled'
end

---@return boolean
M.is_server = function()
  return role == 'server'
end

---@return WtrRelayRole
M.get_role = function()
  return role
end

---@return integer?
M.get_port = function()
  return active_port
end

return M
