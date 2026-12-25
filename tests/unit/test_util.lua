local MiniTest = require('mini.test')
local fake_clock = require('tests.helpers.fake-clock')
local util = require('websocket-text-relay.editor.util')

local eq = MiniTest.expect.equality

local orig_new_timer = vim.uv.new_timer
local orig_schedule = vim.schedule
local orig_schedule_wrap = vim.schedule_wrap
local orig_in_fast_event = vim.in_fast_event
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
      vim.in_fast_event = orig_in_fast_event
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

T['throttle'] = MiniTest.new_set()

T['throttle']['fires leading edge immediately with exact arguments outside cooldown'] = function()
  local calls = {} ---@type any[][]
  local throttled = util.throttle(function(a, b, c)
    table.insert(calls, { a, b, c })
  end, 50)

  throttled('hello', 42, { ok = true })
  eq(calls, { { 'hello', 42, { ok = true } } })

  -- Quiet cooldown produces no extra trailing call
  clock.advance(50)
  eq(calls, { { 'hello', 42, { ok = true } } })
end

T['throttle']['coalesces rapid burst during cooldown into one trailing call with latest arguments'] = function()
  local calls = {} ---@type any[][]
  local throttled = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 40)

  throttled('first')
  throttled('second')
  throttled('third')
  throttled('fourth')

  eq(calls, { { 'first' } })

  clock.advance(39)
  eq(calls, { { 'first' } })

  clock.advance(1)
  eq(calls, { { 'first' }, { 'fourth' } })

  -- No extra calls after quiet cooldown
  clock.advance(100)
  eq(calls, { { 'first' }, { 'fourth' } })
end

T['throttle']['streams continuously across multiple cooldown windows and delivers final state'] = function()
  local events = {} ---@type { t: integer, val: string }[]
  local throttled = util.throttle(function(val)
    table.insert(events, { t = clock.now, val = val })
  end, 50)

  throttled('v1')
  throttled('v2')
  eq(events, { { t = 0, val = 'v1' } })

  clock.advance(25)
  throttled('v3')
  eq(events, { { t = 0, val = 'v1' } })

  -- Window 1 expires at t = 50 -> emits 'v3' and starts window 2 (due t = 100)
  clock.advance(25)
  eq(events, {
    { t = 0, val = 'v1' },
    { t = 50, val = 'v3' },
  })

  clock.advance(10)
  throttled('v4')
  clock.advance(10)
  throttled('v5')
  eq(#events, 2)

  -- Window 2 expires at t = 100 -> emits 'v5' and starts window 3 (due t = 150)
  clock.advance(30)
  eq(events, {
    { t = 0, val = 'v1' },
    { t = 50, val = 'v3' },
    { t = 100, val = 'v5' },
  })

  clock.advance(20)
  throttled('final')
  clock.advance(30)
  eq(events, {
    { t = 0, val = 'v1' },
    { t = 50, val = 'v3' },
    { t = 100, val = 'v5' },
    { t = 150, val = 'final' },
  })

  -- Quiet window resets to idle without extra emissions
  clock.advance(100)
  eq(#events, 4)
end

T['throttle']['resets to idle after quiet cooldown so next call fires immediately'] = function()
  local calls = {} ---@type any[][]
  local throttled = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 30)

  throttled('first')
  eq(calls, { { 'first' } })

  clock.advance(30)
  eq(calls, { { 'first' } })

  throttled('second')
  eq(calls, { { 'first' }, { 'second' } })
end

T['throttle']['preserves nil holes and trailing nil arguments on leading and trailing calls'] = function()
  local records = {} ---@type { n: integer, args: any[] }[]
  local throttled = util.throttle(function(...)
    table.insert(records, { n = select('#', ...), args = { ... } })
  end, 25)

  throttled('a', nil, 'c', nil)
  throttled(nil, 'b', nil, 'd', nil)

  eq(#records, 1)
  local first = records[1]
  assert(first, 'expected first record')
  eq(first.n, 4)
  eq(first.args[1], 'a')
  eq(first.args[2], nil)
  eq(first.args[3], 'c')
  eq(first.args[4], nil)

  clock.advance(25)
  eq(#records, 2)
  local second = records[2]
  assert(second, 'expected second record')
  eq(second.n, 5)
  eq(second.args[1], nil)
  eq(second.args[2], 'b')
  eq(second.args[3], nil)
  eq(second.args[4], 'd')
  eq(second.args[5], nil)
end

T['throttle']['cancel stops cooldown, drops pending and queued callbacks without closing timer, and stays reusable'] = function()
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
  local throttled, _, cancel = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 50)
  vim.uv.new_timer = clock.new_timer

  assert(captured_timer, 'Expected timer to be created')
  eq(captured_timer:is_closing(), false)

  throttled('lead')
  throttled('trailing-queued')
  eq(calls, { { 'lead' } })

  clock.advance(50)
  eq(#queued, 1)

  cancel()
  eq(captured_timer:is_closing(), false)

  -- Already-queued trailing callback must be dropped
  local stale = table.remove(queued, 1)
  stale()
  eq(calls, { { 'lead' } })

  -- Pending trailing during cooldown must also be dropped
  throttled('lead-2')
  throttled('dropped')
  eq(calls, { { 'lead' }, { 'lead-2' } })
  cancel()
  clock.advance(100)
  eq(#queued, 0)
  eq(calls, { { 'lead' }, { 'lead-2' } })
  eq(captured_timer:is_closing(), false)

  -- Reusable: fires immediately on leading edge after cancel
  throttled('after-cancel')
  eq(calls, { { 'lead' }, { 'lead-2' }, { 'after-cancel' } })
end

T['throttle']['close is idempotent, drops pending and queued callbacks, closes timer, and ignores subsequent calls'] = function()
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
  local throttled, close = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 30)
  vim.uv.new_timer = clock.new_timer

  assert(captured_timer, 'Expected timer to be created')

  throttled('lead')
  throttled('queued')
  eq(calls, { { 'lead' } })

  clock.advance(30)
  eq(#queued, 1)

  close()
  eq(captured_timer:is_closing(), true)

  -- Idempotent second close
  close()
  eq(captured_timer:is_closing(), true)

  -- Drain already-queued callback
  for _, cb in ipairs(queued) do
    cb()
  end
  eq(calls, { { 'lead' } })

  -- Subsequent calls are safe no-ops
  throttled('after-close')
  clock.advance(100)
  eq(#queued, 1)
  eq(calls, { { 'lead' } })
end

T['throttle']['handles re-entrant cancel inside leading callback cleanly'] = function()
  local captured_timer ---@type uv.uv_timer_t?
  vim.uv.new_timer = function()
    local timer = clock.new_timer()
    captured_timer = timer
    return timer
  end

  local calls = {} ---@type any[][]
  local cancel_fn ---@type fun()?
  local throttled, _, cancel = util.throttle(function(val)
    table.insert(calls, { val })
    if val == 'first' and cancel_fn then
      cancel_fn()
    end
  end, 50)
  vim.uv.new_timer = clock.new_timer
  cancel_fn = cancel

  assert(captured_timer, 'Expected timer to be created')

  throttled('first')
  eq(calls, { { 'first' } })
  eq(captured_timer:is_closing(), false)

  -- Because cancel() reset cooldown, next call fires immediately on leading edge
  throttled('second')
  eq(calls, { { 'first' }, { 'second' } })
end

T['throttle']['handles re-entrant close inside leading callback cleanly'] = function()
  local captured_timer ---@type uv.uv_timer_t?
  vim.uv.new_timer = function()
    local timer = clock.new_timer()
    captured_timer = timer
    return timer
  end

  local calls = {} ---@type any[][]
  local close_fn ---@type fun()?
  local throttled, close = util.throttle(function(val)
    table.insert(calls, { val })
    if close_fn then
      close_fn()
    end
  end, 50)
  vim.uv.new_timer = clock.new_timer
  close_fn = close

  assert(captured_timer, 'Expected timer to be created')

  throttled('only')
  eq(calls, { { 'only' } })
  eq(captured_timer:is_closing(), true)

  throttled('ignored')
  clock.advance(100)
  eq(calls, { { 'only' } })
end

T['throttle']['schedules leading edge via vim.schedule_wrap when vim.in_fast_event is true'] = function()
  local queued = {} ---@type fun()[]
  ---@param fn fun()
  vim.schedule = function(fn)
    table.insert(queued, fn)
  end

  vim.in_fast_event = function()
    return true
  end

  local calls = {} ---@type any[][]
  local throttled = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 40)

  throttled('fast-lead')
  eq(#calls, 0)
  eq(#queued, 1)

  -- Draining the scheduled callback invokes fn with leading args
  local cb = table.remove(queued, 1)
  cb()
  eq(calls, { { 'fast-lead' } })
end

T['throttle']['calls vim.schedule_wrap only once at creation time'] = function()
  local wrap_calls = 0
  ---@param fn function
  ---@return function
  vim.schedule_wrap = function(fn)
    wrap_calls = wrap_calls + 1
    return orig_schedule_wrap(fn)
  end

  local calls = {} ---@type any[][]
  local throttled = util.throttle(function(...)
    table.insert(calls, { ... })
  end, 20)

  eq(wrap_calls, 1)

  for i = 1, 10 do
    throttled(i)
  end
  eq(wrap_calls, 1)

  clock.advance(20)
  eq(calls, { { 1 }, { 10 } })
  eq(wrap_calls, 1)
end

return T
