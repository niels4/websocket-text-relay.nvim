local MiniTest = require('mini.test')
local fake_clock = require('tests.helpers.fake-clock')
local util = require('websocket-text-relay.util')

local eq = MiniTest.expect.equality

local orig_new_timer = vim.uv.new_timer
local clock ---@type FakeClock

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      clock = fake_clock.create_fake_clock()
      vim.uv.new_timer = clock.new_timer
    end,
    post_case = function()
      vim.uv.new_timer = orig_new_timer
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

return T
