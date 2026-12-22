local MiniTest = require('mini.test')
local fake_clock = require('tests.helpers.fake-clock')
local util = require('websocket-text-relay.util')

local eq = MiniTest.expect.equality

local orig_new_timer = vim.uv.new_timer
local orig_schedule = vim.schedule
local orig_schedule_wrap = vim.schedule_wrap
local clock ---@type FakeClock

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      clock = fake_clock.create_fake_clock()
      vim.uv.new_timer = clock.new_timer
    end,
    post_case = function()
      vim.uv.new_timer = orig_new_timer
      vim.schedule = orig_schedule
      vim.schedule_wrap = orig_schedule_wrap
    end,
  },
})

T['debounce'] = MiniTest.new_set()

T['debounce']['coalesces rapid calls into one trailing call with latest arguments'] = function()
  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 40)

  debounced('first')
  debounced('second')
  debounced('third')

  clock.advance(39)
  eq(#calls, 0)

  clock.advance(1)
  eq(calls, { { 'third' } })

  -- Ensure no extra trailing calls fire later
  clock.advance(100)
  eq(calls, { { 'third' } })
end

T['debounce']['forwards multiple arguments cleanly'] = function()
  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(a, b, c)
    table.insert(calls, { a, b, c })
  end, 30)

  debounced('hello', 42, { ok = true })

  clock.advance(30)
  eq(calls, { { 'hello', 42, { ok = true } } })
end

T['debounce']['delays execution when called again before timeout elapses'] = function()
  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 120)

  debounced('first')

  clock.advance(60)
  eq(#calls, 0)

  debounced('second')

  -- Past the original 120ms deadline, but before retrigger + 120ms (t = 180)
  clock.advance(119)
  eq(#calls, 0)

  clock.advance(1)
  eq(calls, { { 'second' } })
end

T['debounce']['fires again on a new call after previous debounce completes'] = function()
  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 30)

  debounced('first')
  clock.advance(30)
  eq(calls, { { 'first' } })

  debounced('second')
  clock.advance(29)
  eq(calls, { { 'first' } })

  clock.advance(1)
  eq(calls, { { 'first' }, { 'second' } })
end

T['debounce']['preserves nil holes and trailing nil arguments'] = function()
  local received_n = 0
  local received_args = {} ---@type any[]
  local debounced = util.debounce(function(...)
    received_n = select('#', ...)
    received_args = { ... }
  end, 20)

  debounced('a', nil, 'c', nil)
  clock.advance(20)

  eq(received_n, 4)
  eq(received_args[1], 'a')
  eq(received_args[2], nil)
  eq(received_args[3], 'c')
  eq(received_args[4], nil)
end

T['debounce']['cancel stops pending call without closing timer'] = function()
  local captured_timer ---@type uv.uv_timer_t?
  vim.uv.new_timer = function()
    local timer = clock.new_timer()
    captured_timer = timer
    return timer
  end

  local calls = {} ---@type any[][]
  local debounced, _, cancel = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 50)

  assert(captured_timer, 'Expected timer to be created')
  eq(captured_timer:is_closing(), false)

  debounced('cancelled')
  clock.advance(25)
  cancel()
  clock.advance(100)
  eq(#calls, 0)
  eq(captured_timer:is_closing(), false)

  -- Reusable after cancel
  debounced('after-cancel')
  clock.advance(49)
  eq(#calls, 0)
  clock.advance(1)
  eq(calls, { { 'after-cancel' } })
end

T['debounce']['close stops pending call, closes timer idempotently, and drops queued schedule callback'] = function()
  local captured_timer ---@type uv.uv_timer_t?
  vim.uv.new_timer = function()
    local timer = clock.new_timer()
    captured_timer = timer
    return timer
  end

  local queued = {} ---@type fun()[]
  ---@param fn fun()
  vim.schedule = function(fn)
    table.insert(queued, fn)
  end

  local calls = {} ---@type any[][]
  local debounced, close = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 30)

  assert(captured_timer, 'Expected timer to be created')

  debounced('before-close')
  clock.advance(30)
  eq(#queued, 1)
  eq(#calls, 0)

  close()
  eq(captured_timer:is_closing(), true)

  -- Idempotent second close
  close()
  eq(captured_timer:is_closing(), true)

  -- Drain the already-queued vim.schedule callback
  for _, cb in ipairs(queued) do
    cb()
  end
  eq(#calls, 0)

  -- Subsequent calls are safe no-ops
  debounced('after-close')
  clock.advance(100)
  eq(#queued, 1)
  eq(#calls, 0)
end

T['debounce']['drops stale scheduled callback when retriggered before vim.schedule drains'] = function()
  local queued = {} ---@type fun()[]
  ---@param fn fun()
  vim.schedule = function(fn)
    table.insert(queued, fn)
  end

  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 40)

  debounced('first')
  clock.advance(40)
  eq(#queued, 1)
  eq(#calls, 0)

  -- Retrigger BEFORE the queued callback drains
  debounced('second')
  local stale = table.remove(queued, 1)
  stale()
  eq(#calls, 0)

  -- 'second' must still wait its full 40ms window
  clock.advance(39)
  eq(#queued, 0)
  eq(#calls, 0)

  clock.advance(1)
  eq(#queued, 1)
  local fresh = table.remove(queued, 1)
  fresh()
  eq(calls, { { 'second' } })
end

T['debounce']['calls vim.schedule_wrap only once at creation time'] = function()
  local wrap_calls = 0
  ---@param fn function
  ---@return function
  vim.schedule_wrap = function(fn)
    wrap_calls = wrap_calls + 1
    return orig_schedule_wrap(fn)
  end

  local calls = {} ---@type any[][]
  local debounced = util.debounce(function(...)
    table.insert(calls, { ... })
  end, 20)

  eq(wrap_calls, 1)

  for i = 1, 10 do
    debounced(i)
  end
  eq(wrap_calls, 1)

  clock.advance(20)
  eq(calls, { { 10 } })
  eq(wrap_calls, 1)
end

return T
