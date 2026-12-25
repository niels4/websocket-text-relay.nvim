local M = {}

---@param fn function The function to debounce
---@param ms integer Timeout in milliseconds
---@return function debounced The debounced version of the function
---@return fun() close Stops any pending call and closes the underlying timer handle
---@return fun() cancel Cancels any pending call without closing the timer handle
M.debounce = function(fn, ms)
  local timer = vim.uv.new_timer()
  assert(timer, 'Timer failed to create')

  local argv ---@type any[]?
  local argc = 0
  local gen = 0
  local closed = false

  local scheduled_cb = vim.schedule_wrap(function(fired_gen)
    if closed or not argv or fired_gen ~= gen then
      return
    end
    local args = argv
    local n = argc
    argv = nil
    argc = 0
    fn(unpack(args, 1, n))
  end)

  local function on_timeout()
    if closed then
      return
    end
    scheduled_cb(gen)
  end

  local function debounced(...)
    if closed then
      return
    end
    gen = gen + 1
    argv = { ... }
    argc = select('#', ...)
    timer:stop()
    timer:start(ms, 0, on_timeout)
  end

  local function close()
    gen = gen + 1
    closed = true
    argv = nil
    argc = 0
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end

  local function cancel()
    gen = gen + 1
    argv = nil
    argc = 0
    if not closed then
      timer:stop()
    end
  end

  return debounced, close, cancel
end

---@param fn function The function to throttle (leading + trailing)
---@param ms integer Cooldown interval in milliseconds
---@return function throttled The throttled version of the function
---@return fun() close Stops any pending call and closes the underlying timer handle
---@return fun() cancel Cancels any pending trailing call and resets cooldown without closing the timer handle
M.throttle = function(fn, ms)
  local timer = vim.uv.new_timer()
  assert(timer, 'Timer failed to create')

  local in_cooldown = false
  local pending = false
  local argv ---@type any[]?
  local argc = 0
  local gen = 0
  local closed = false

  local scheduled_cb = vim.schedule_wrap(function(fired_gen, args, n)
    if closed or fired_gen ~= gen then
      return
    end
    fn(unpack(args, 1, n))
  end)

  local function on_cooldown_end()
    if closed then
      return
    end
    if pending then
      local args = argv
      local n = argc
      pending = false
      argv = nil
      argc = 0
      timer:start(ms, 0, on_cooldown_end)
      if args then
        scheduled_cb(gen, args, n)
      end
    else
      in_cooldown = false
    end
  end

  local function throttled(...)
    if closed then
      return
    end
    if not in_cooldown then
      in_cooldown = true
      pending = false
      argv = nil
      argc = 0
      timer:start(ms, 0, on_cooldown_end)
      local in_fast_event = vim.in_fast_event ---@type fun(): boolean
      if in_fast_event() then
        scheduled_cb(gen, { ... }, select('#', ...))
      else
        fn(...)
      end
      return
    end
    pending = true
    argv = { ... }
    argc = select('#', ...)
  end

  local function close()
    gen = gen + 1
    closed = true
    in_cooldown = false
    pending = false
    argv = nil
    argc = 0
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
  end

  local function cancel()
    gen = gen + 1
    in_cooldown = false
    pending = false
    argv = nil
    argc = 0
    if not closed then
      timer:stop()
    end
  end

  return throttled, close, cancel
end

return M
