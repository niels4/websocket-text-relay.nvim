local M = {}

---@class FakeTimer
---@field active boolean
---@field closed boolean
---@field due integer
---@field callback? fun()

---@class FakeClock
---@field now integer
---@field timers FakeTimer[]
---@field advance fun(ms: integer)
---@field new_timer fun(): uv.uv_timer_t

---@return FakeClock
function M.create_fake_clock()
  local clock = {
    now = 0,
    timers = {}, ---@type FakeTimer[]
  }

  ---@return uv.uv_timer_t
  function clock.new_timer()
    ---@type FakeTimer
    local state = {
      active = false,
      closed = false,
      due = 0,
      callback = nil,
    }
    table.insert(clock.timers, state)

    local timer = {}

    function timer.stop()
      state.active = false
      state.callback = nil
    end

    ---@param _ any
    ---@param timeout integer
    ---@param _repeat integer
    ---@param callback fun()
    function timer.start(_, timeout, _repeat, callback)
      state.active = true
      state.due = clock.now + timeout
      state.callback = callback
    end

    function timer.close()
      state.active = false
      state.closed = true
      state.callback = nil
    end

    ---@return boolean
    function timer.is_closing()
      return state.closed
    end

    ---@cast timer uv.uv_timer_t
    return timer
  end

  ---@param ms integer
  function clock.advance(ms)
    clock.now = clock.now + ms

    while true do
      local next_timer ---@type FakeTimer?
      for _, t in ipairs(clock.timers) do
        if t.active and t.due <= clock.now then
          if not next_timer or t.due < next_timer.due then
            next_timer = t
          end
        end
      end

      if not next_timer then
        break
      end

      local cb = next_timer.callback
      next_timer.active = false
      next_timer.callback = nil
      if cb then
        cb()
        vim.wait(0)
      end
    end
  end

  return clock
end

return M
