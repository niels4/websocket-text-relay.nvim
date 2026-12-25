local MiniTest = require('mini.test')
local fake_clock = require('tests.helpers.fake-clock')

local eq = MiniTest.expect.equality

local orig_new_timer = vim.uv.new_timer
local orig_now = vim.uv.now
local orig_random = vim.uv.random
local orig_schedule = vim.schedule
local orig_server_thread = package.loaded['websocket-text-relay.websocket.server-thread']
local orig_editor_relay = package.loaded['websocket-text-relay.editor.editor-relay']
local orig_relay_manager = package.loaded['websocket-text-relay.editor.relay-manager']

---@class RelayMockStartResult
---@field port? integer
---@field err? string
---@field err_code? string

---@param opts? { jitter?: integer, auto_flush_schedule?: boolean, on_schedule?: fun(fn: fun()) }
local function create_harness(opts)
  local active = package.loaded['websocket-text-relay.editor.relay-manager']
  if active ~= orig_relay_manager and type(active) == 'table' and type(active.disable) == 'function' then
    pcall(active.disable)
  end

  local cfg = opts or {}
  local clock = fake_clock.create_fake_clock()
  local jitter = cfg.jitter or 0
  local auto_flush = cfg.auto_flush_schedule ~= false
  local server_running = false
  local editor_running = false
  ---@type WtrOptions[]
  local server_starts = {}
  ---@type WtrEditorRelayStartOpts[]
  local editor_starts = {}
  ---@type string[]
  local calls = {}
  ---@type RelayMockStartResult[]
  local server_queue = {}
  ---@type RelayMockStartResult
  local default_server_result = { port = nil, err = 'busy', err_code = 'EADDRINUSE' }
  ---@type fun(opts: WtrOptions)?
  local on_server_start = nil
  ---@type fun(opts: WtrEditorRelayStartOpts)?
  local on_editor_start = nil
  ---@type (fun())[]
  local scheduled = {}
  ---@type boolean[]
  local timer_closed_on_schedule = {}

  local function flush_schedule()
    while #scheduled > 0 do
      local fn = table.remove(scheduled, 1)
      if fn ~= nil then
        fn()
      end
    end
  end

  vim.uv.new_timer = clock.new_timer
  vim.uv.now = function()
    return clock.now
  end
  vim.uv.random = function(_len)
    return string.char(0, jitter), nil, nil
  end
  vim.schedule = function(fn)
    local latest_timer = clock.timers[#clock.timers]
    if latest_timer ~= nil then
      timer_closed_on_schedule[#timer_closed_on_schedule + 1] = latest_timer.closed
    end
    if cfg.on_schedule ~= nil then
      cfg.on_schedule(fn)
    end
    scheduled[#scheduled + 1] = fn
    if auto_flush then
      flush_schedule()
    end
  end

  package.loaded['websocket-text-relay.websocket.server-thread'] = {
    start = function(start_opts)
      calls[#calls + 1] = 'server.start'
      server_starts[#server_starts + 1] = vim.deepcopy(start_opts)
      if on_server_start ~= nil then
        on_server_start(start_opts)
      end
      local res = table.remove(server_queue, 1) or default_server_result
      if res.port ~= nil then
        server_running = true
        return res.port, nil, nil
      end
      return nil, res.err, res.err_code
    end,
    stop = function()
      calls[#calls + 1] = 'server.stop'
      server_running = false
    end,
    is_running = function()
      return server_running
    end,
  }

  package.loaded['websocket-text-relay.editor.editor-relay'] = {
    start = function(start_opts)
      calls[#calls + 1] = 'editor.start'
      editor_running = true
      editor_starts[#editor_starts + 1] = start_opts
      if on_editor_start ~= nil then
        on_editor_start(start_opts)
      end
    end,
    stop = function()
      calls[#calls + 1] = 'editor.stop'
      editor_running = false
    end,
    is_running = function()
      return editor_running
    end,
  }

  package.loaded['websocket-text-relay.editor.relay-manager'] = nil
  local manager = require('websocket-text-relay.editor.relay-manager')

  return {
    clock = clock,
    manager = manager,
    server_starts = server_starts,
    editor_starts = editor_starts,
    calls = calls,
    scheduled_count = function()
      return #scheduled
    end,
    flush_schedule = flush_schedule,
    set_server_running = function(v)
      server_running = v
    end,
    set_editor_running = function(v)
      editor_running = v
    end,
    queue_server_result = function(res)
      server_queue[#server_queue + 1] = res
    end,
    set_default_server_result = function(res)
      default_server_result = res
    end,
    set_on_server_start = function(fn)
      on_server_start = fn
    end,
    set_on_editor_start = function(fn)
      on_editor_start = fn
    end,
    last_editor_opts = function()
      local last = editor_starts[#editor_starts]
      assert(last ~= nil, 'expected at least one editor_relay.start call')
      return last
    end,
    active_timer_count = function()
      local count = 0
      for i = 1, #clock.timers do
        local t = clock.timers[i]
        if t and t.active then
          count = count + 1
        end
      end
      return count
    end,
    all_timers_closed = function()
      for i = 1, #clock.timers do
        local t = clock.timers[i]
        if t and not t.closed then
          return false
        end
      end
      return true
    end,
    set_jitter = function(v)
      jitter = v
    end,
    timer_closed_before_schedule = function()
      return timer_closed_on_schedule
    end,
  }
end

---@param overrides? WtrUserOptions
---@return WtrOptions
local function make_opts(overrides)
  local o = overrides or {}
  return {
    host = o.host or '127.0.0.1',
    port = o.port ~= nil and o.port or 39123,
    updates_per_second = o.updates_per_second or 30,
    allow_network_access = o.allow_network_access == true,
    allowed_hosts = o.allowed_hosts or {},
  }
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      local active = package.loaded['websocket-text-relay.editor.relay-manager']
      if active ~= orig_relay_manager and type(active) == 'table' and type(active.disable) == 'function' then
        pcall(active.disable)
      end
      vim.uv.new_timer = orig_new_timer
      vim.uv.now = orig_now
      vim.uv.random = orig_random
      vim.schedule = orig_schedule
      package.loaded['websocket-text-relay.websocket.server-thread'] = orig_server_thread
      package.loaded['websocket-text-relay.editor.editor-relay'] = orig_editor_relay
      package.loaded['websocket-text-relay.editor.relay-manager'] = orig_relay_manager
    end,
  },
})

T['enable server win sets server role, connects editor on bound port, and is idempotent'] = function()
  local h = create_harness()
  h.queue_server_result({ port = 45678 })

  local ok, err = h.manager.enable(make_opts({ port = 0, updates_per_second = 25 }))
  eq(ok, true)
  eq(err, nil)
  eq(h.manager.is_enabled(), true)
  eq(h.manager.is_server(), true)
  eq(h.manager.get_role(), 'server')
  eq(h.manager.get_port(), 45678)
  eq(#h.server_starts, 1)
  eq(#h.editor_starts, 1)
  eq(h.last_editor_opts().host, '127.0.0.1')
  eq(h.last_editor_opts().port, 45678)
  eq(h.last_editor_opts().updates_per_second, 25)
  eq(#h.clock.timers, 0)

  -- Re-enabling while active is a no-op.
  local ok2, err2 = h.manager.enable(make_opts({ port = 49999 }))
  eq(ok2, true)
  eq(err2, nil)
  eq(#h.server_starts, 1)
  eq(#h.editor_starts, 1)
  eq(h.manager.get_port(), 45678)
end

T['enable on EADDRINUSE with positive port enters client mode'] = function()
  local h = create_harness()
  h.queue_server_result({ port = nil, err = 'EADDRINUSE: address already in use', err_code = 'EADDRINUSE' })

  local ok, err = h.manager.enable(make_opts({ port = 39200 }))
  eq(ok, true)
  eq(err, nil)
  eq(h.manager.is_enabled(), true)
  eq(h.manager.is_server(), false)
  eq(h.manager.get_role(), 'client')
  eq(h.manager.get_port(), 39200)
  eq(#h.editor_starts, 1)
  eq(h.last_editor_opts().port, 39200)
  eq(#h.clock.timers, 0)
end

T['enable fails fast on non-EADDRINUSE errors and on EADDRINUSE with port 0'] = function()
  local cases = {
    { opts = make_opts({ port = 80 }), res = { port = nil, err = 'EACCES: permission denied', err_code = 'EACCES' } },
    { opts = make_opts({ host = '192.0.2.1', port = 39201 }), res = { port = nil, err = 'EADDRNOTAVAIL', err_code = 'EADDRNOTAVAIL' } },
    { opts = make_opts({ host = 'not-an-ip', port = 39202 }), res = { port = nil, err = 'invalid host', err_code = nil } },
    { opts = make_opts({ port = 0 }), res = { port = nil, err = 'EADDRINUSE', err_code = 'EADDRINUSE' } },
  }

  for i = 1, #cases do
    local case = cases[i]
    assert(case ~= nil)
    local h = create_harness()
    h.queue_server_result(case.res)

    local ok, err = h.manager.enable(case.opts)
    eq(ok, false)
    eq(err, case.res.err)
    eq(h.manager.is_enabled(), false)
    eq(h.manager.is_server(), false)
    eq(h.manager.get_role(), 'disabled')
    eq(h.manager.get_port(), nil)
    eq(#h.editor_starts, 0)
    eq(#h.clock.timers, 0)
  end
end

T['established client disconnect elects immediately and promotes to server'] = function()
  local h = create_harness()
  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  local ok = h.manager.enable(make_opts({ port = 39300 }))
  eq(ok, true)
  eq(h.manager.get_role(), 'client')

  local first_editor = h.last_editor_opts()
  assert(first_editor.on_open ~= nil)
  assert(first_editor.on_close ~= nil)

  first_editor.on_open()
  h.clock.advance(h.manager.MIN_STABLE_OPEN_MS)

  h.queue_server_result({ port = 39300 })
  first_editor.on_close(1006, 'closed')

  eq(#h.server_starts, 2)
  eq(#h.clock.timers, 0)
  eq(h.manager.get_role(), 'server')
  eq(h.manager.is_server(), true)
  eq(h.manager.get_port(), 39300)
  eq(#h.editor_starts, 2)
  eq(h.last_editor_opts().port, 39300)
end

T['fast first disconnect retries immediately once then enters backoff at step 1'] = function()
  local h = create_harness({ jitter = 7 })
  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h.manager.enable(make_opts({ port = 39400 }))

  -- First open + short session (10 ms): allowed immediate election (0 ms).
  local ed1 = h.last_editor_opts()
  assert(ed1.on_open ~= nil and ed1.on_close ~= nil)
  ed1.on_open()
  h.clock.advance(10)

  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  ed1.on_close(1006, 'host restarted')
  eq(#h.server_starts, 2)
  eq(#h.editor_starts, 2)
  eq(h.manager.get_role(), 'reconnecting')
  eq(h.active_timer_count(), 0)

  -- Second open + short session (10 ms): flap protection engages step 1 (50 + 7 = 57 ms).
  local ed2 = h.last_editor_opts()
  assert(ed2.on_open ~= nil and ed2.on_close ~= nil)
  ed2.on_open()
  eq(h.manager.get_role(), 'client')
  h.clock.advance(10)

  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  ed2.on_close(1006, 'flapping')
  eq(h.manager.get_role(), 'reconnecting')
  eq(#h.server_starts, 2)
  eq(h.active_timer_count(), 1)

  h.clock.advance(56)
  eq(#h.server_starts, 2)

  h.clock.advance(1)
  eq(#h.server_starts, 3)
  eq(h.manager.get_role(), 'reconnecting')
  eq(h.all_timers_closed(), true)
end

T['election race keeps reconnecting until on_open and follows full backoff ladder'] = function()
  local jitter = 11
  local h = create_harness({ jitter = jitter })
  h.set_default_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })

  h.manager.enable(make_opts({ port = 39500 }))
  eq(h.manager.get_role(), 'client')

  local ed = h.last_editor_opts()
  assert(ed.on_open ~= nil and ed.on_close ~= nil)
  ed.on_open()
  h.clock.advance(1500)

  -- Immediate election loses with EADDRINUSE; stays 'reconnecting' until on_open.
  ed.on_close(1006, 'host exit')
  eq(#h.server_starts, 2)
  eq(#h.editor_starts, 2)
  eq(h.manager.get_role(), 'reconnecting')
  eq(h.manager.get_port(), 39500)

  -- Verify exact backoff ladder: 50, 100, 200, 500, 1000, 2000, 5000, then capped at 5000.
  local expected_steps = { 50, 100, 200, 500, 1000, 2000, 5000, 5000 }
  for i = 1, #expected_steps do
    local base_ms = expected_steps[i]
    assert(base_ms ~= nil)
    local expected_delay = base_ms + jitter
    local starts_before = #h.server_starts

    local failing_ed = h.last_editor_opts()
    assert(failing_ed.on_close ~= nil)
    failing_ed.on_close(1006, 'upgrade failed')

    eq(h.manager.get_role(), 'reconnecting')
    eq(h.active_timer_count(), 1)

    h.clock.advance(expected_delay - 1)
    eq(#h.server_starts, starts_before)

    h.clock.advance(1)
    eq(#h.server_starts, starts_before + 1)
    eq(h.manager.get_role(), 'reconnecting')
    eq(h.all_timers_closed(), true)
  end

  -- Timer must have been closed before vim.schedule executed.
  local closed_flags = h.timer_closed_before_schedule()
  eq(#closed_flags, #expected_steps)
  for i = 1, #closed_flags do
    eq(closed_flags[i], true)
  end

  -- on_open transitions 'reconnecting' -> 'client'.
  local reconnected_ed = h.last_editor_opts()
  assert(reconnected_ed.on_open ~= nil)
  reconnected_ed.on_open()
  eq(h.manager.get_role(), 'client')
  eq(h.manager.get_port(), 39500)

  -- Stable open resets backoff so next disconnect wins immediately and resets to server.
  h.clock.advance(h.manager.MIN_STABLE_OPEN_MS)
  assert(reconnected_ed.on_close ~= nil)
  h.queue_server_result({ port = 39500 })
  reconnected_ed.on_close(1006, 'host stopped')
  eq(h.manager.get_role(), 'server')
  eq(h.manager.is_server(), true)
  eq(h.active_timer_count(), 0)
end

T['transient non-EADDRINUSE and EADDRINUSE with port 0 during election retry with backoff starting at step 1'] = function()
  local h = create_harness({ jitter = 5 })
  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h.manager.enable(make_opts({ port = 39600 }))

  local ed = h.last_editor_opts()
  assert(ed.on_open ~= nil and ed.on_close ~= nil)
  ed.on_open()
  h.clock.advance(2000)

  -- Immediate election returns transient EACCES -> enters step 1 (50 + 5 = 55 ms).
  h.queue_server_result({ port = nil, err = 'EACCES', err_code = 'EACCES' })
  ed.on_close(1006, 'host closed')
  eq(h.manager.get_role(), 'reconnecting')
  eq(#h.server_starts, 2)
  eq(h.active_timer_count(), 1)

  -- Step 1 fires -> transient nil err_code -> schedules step 2 (100 + 5 = 105 ms).
  h.queue_server_result({ port = nil, err = 'temp failure', err_code = nil })
  h.clock.advance(54)
  eq(#h.server_starts, 2)
  h.clock.advance(1)
  eq(#h.server_starts, 3)
  eq(h.manager.get_role(), 'reconnecting')
  eq(h.active_timer_count(), 1)

  -- Step 2 fires -> succeeds and promotes to server.
  h.queue_server_result({ port = 39600 })
  h.clock.advance(104)
  eq(#h.server_starts, 3)
  h.clock.advance(1)
  eq(#h.server_starts, 4)
  eq(h.manager.get_role(), 'server')
  eq(h.manager.get_port(), 39600)
  eq(h.all_timers_closed(), true)

  -- Verify promotion reset retry_attempt: a failed connect before on_open arms step 1 (50 + 5 = 55 ms), not step 3 (205 ms).
  local promoted_ed = h.last_editor_opts()
  assert(promoted_ed.on_close ~= nil)
  local ed_starts_before = #h.editor_starts
  promoted_ed.on_close(1006, 'pre-open close')
  eq(h.manager.get_role(), 'server')
  eq(h.active_timer_count(), 1)
  h.clock.advance(54)
  eq(#h.editor_starts, ed_starts_before)
  h.clock.advance(1)
  eq(#h.editor_starts, ed_starts_before + 1)
  eq(h.all_timers_closed(), true)

  -- Also verify EADDRINUSE with port == 0 during failover retries rather than connecting to port 0.
  local h2 = create_harness({ jitter = 0 })
  h2.queue_server_result({ port = 41234 })
  h2.manager.enable(make_opts({ port = 0 }))
  local ed2 = h2.last_editor_opts()
  assert(ed2.on_open ~= nil and ed2.on_close ~= nil)
  ed2.on_open()
  h2.clock.advance(2000)

  h2.set_server_running(false)
  h2.queue_server_result({ port = nil, err = 'EADDRINUSE', err_code = 'EADDRINUSE' })
  ed2.on_close(1006, 'server crashed')
  eq(h2.manager.get_role(), 'reconnecting')
  eq(#h2.editor_starts, 1)
  eq(h2.active_timer_count(), 1)

  h2.queue_server_result({ port = 41235 })
  h2.clock.advance(50)
  eq(h2.manager.get_role(), 'server')
  eq(h2.manager.get_port(), 41235)
  eq(h2.last_editor_opts().port, 41235)
end

T['server role reconnects editor to active ephemeral port without stopping live server'] = function()
  local h = create_harness({ jitter = 0 })
  h.queue_server_result({ port = 47777 })
  h.manager.enable(make_opts({ port = 0 }))
  eq(h.manager.get_role(), 'server')
  eq(h.manager.get_port(), 47777)

  local ed1 = h.last_editor_opts()
  assert(ed1.on_open ~= nil and ed1.on_close ~= nil)
  ed1.on_open()
  h.clock.advance(1500)

  -- Unexpected local disconnect while server_thread is still running.
  ed1.on_close(1006, 'loopback blip')
  eq(h.manager.get_role(), 'server')
  eq(h.manager.get_port(), 47777)
  eq(#h.server_starts, 1)
  eq(#h.editor_starts, 2)
  eq(h.last_editor_opts().port, 47777)

  -- Ensure server.stop was never called.
  for i = 1, #h.calls do
    eq(h.calls[i] ~= 'server.stop', true)
  end

  -- Rapid second disconnect while still running uses backoff on active_port.
  local ed2 = h.last_editor_opts()
  assert(ed2.on_open ~= nil and ed2.on_close ~= nil)
  ed2.on_open()
  h.clock.advance(5)
  ed2.on_close(1006, 'blip 2')
  eq(h.manager.get_role(), 'server')
  eq(#h.editor_starts, 3)

  local ed3 = h.last_editor_opts()
  assert(ed3.on_open ~= nil and ed3.on_close ~= nil)
  ed3.on_open()
  h.clock.advance(5)
  ed3.on_close(1006, 'blip 3')
  eq(h.manager.get_role(), 'server')
  eq(#h.editor_starts, 3)
  eq(h.active_timer_count(), 1)

  h.clock.advance(50)
  eq(#h.editor_starts, 4)
  eq(h.last_editor_opts().port, 47777)
  eq(h.manager.get_role(), 'server')
end

T['disable stops editor before server, closes timers, and ignores stale callbacks'] = function()
  -- Disable from 'server' role.
  local h1 = create_harness()
  h1.queue_server_result({ port = 42001 })
  h1.manager.enable(make_opts({ port = 42001 }))
  local ed1 = h1.last_editor_opts()
  local stop_calls_start = #h1.calls
  eq(h1.manager.disable(), true)
  eq(h1.calls[stop_calls_start + 1], 'editor.stop')
  eq(h1.calls[stop_calls_start + 2], 'server.stop')
  eq(h1.manager.get_role(), 'disabled')
  eq(h1.manager.get_port(), nil)
  eq(h1.manager.disable(), false)

  -- Late stale on_close must be ignored.
  assert(ed1.on_close ~= nil)
  ed1.on_close(1006, 'late')
  eq(h1.manager.get_role(), 'disabled')
  eq(#h1.server_starts, 1)

  -- Disable from 'client' role.
  local h2 = create_harness()
  h2.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h2.manager.enable(make_opts({ port = 42002 }))
  local ed2 = h2.last_editor_opts()
  eq(h2.manager.disable(), true)
  eq(h2.manager.get_role(), 'disabled')
  eq(h2.manager.get_port(), nil)
  eq(h2.manager.disable(), false)
  assert(ed2.on_open ~= nil and ed2.on_close ~= nil)
  ed2.on_open()
  ed2.on_close(1006, 'late')
  eq(h2.manager.get_role(), 'disabled')
  eq(#h2.server_starts, 1)

  -- Disable from 'reconnecting' with active retry timer and queued schedule callback.
  local h3 = create_harness({ jitter = 0, auto_flush_schedule = false })
  h3.set_default_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h3.manager.enable(make_opts({ port = 42003 }))
  local ed3 = h3.last_editor_opts()
  assert(ed3.on_close ~= nil)
  ed3.on_close(1006, 'failed')
  eq(h3.manager.get_role(), 'reconnecting')
  eq(h3.active_timer_count(), 1)

  eq(h3.manager.disable(), true)
  eq(h3.all_timers_closed(), true)
  eq(h3.active_timer_count(), 0)
  eq(h3.manager.get_role(), 'disabled')
  eq(h3.manager.get_port(), nil)
  eq(h3.manager.disable(), false)

  h3.clock.advance(10000)
  h3.flush_schedule()
  eq(#h3.server_starts, 1)
  eq(h3.manager.get_role(), 'disabled')

  -- Stale queued schedule callback that fired right before disable is also ignored.
  local h4 = create_harness({ jitter = 0, auto_flush_schedule = false })
  h4.set_default_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h4.manager.enable(make_opts({ port = 42004 }))
  local ed4 = h4.last_editor_opts()
  assert(ed4.on_close ~= nil)
  ed4.on_close(1006, 'failed')
  h4.clock.advance(50)
  eq(h4.scheduled_count(), 1)
  eq(h4.manager.disable(), true)
  h4.flush_schedule()
  eq(#h4.server_starts, 1)
  eq(h4.manager.get_role(), 'disabled')
end

T['re-entrancy guards handle disable and enable during server_thread.start'] = function()
  local h = create_harness()
  local reentrant_disable_result = nil ---@type boolean?
  local reentrant_enable_ok = nil ---@type boolean?
  local reentrant_enable_err = nil ---@type string?

  h.set_on_server_start(function()
    -- Re-entrant enable while enabling == true returns true, nil without double-starting.
    reentrant_enable_ok, reentrant_enable_err = h.manager.enable(make_opts({ port = 43001 }))
    -- Re-entrant disable while enabling == true bumps generation and returns true.
    reentrant_disable_result = h.manager.disable()
  end)
  h.queue_server_result({ port = 43000 })

  local ok, err = h.manager.enable(make_opts({ port = 43000 }))
  eq(reentrant_enable_ok, true)
  eq(reentrant_enable_err, nil)
  eq(reentrant_disable_result, true)
  eq(ok, false)
  eq(err, 'Relay disabled during startup')
  eq(h.manager.get_role(), 'disabled')
  eq(h.manager.is_enabled(), false)
  eq(h.manager.get_port(), nil)
  eq(#h.server_starts, 1)
  eq(#h.editor_starts, 0)
  -- Newly started server must be stopped after detecting generation mismatch.
  eq(h.calls[#h.calls], 'server.stop')

  -- Also verify disable() during attempt_election's server_thread.start() stops the server.
  local h2 = create_harness()
  h2.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h2.manager.enable(make_opts({ port = 43002 }))
  local ed = h2.last_editor_opts()
  assert(ed.on_open ~= nil and ed.on_close ~= nil)
  ed.on_open()
  h2.clock.advance(2000)

  local election_disable_result = nil ---@type boolean?
  h2.set_on_server_start(function()
    election_disable_result = h2.manager.disable()
  end)
  h2.queue_server_result({ port = 43002 })
  ed.on_close(1006, 'host stopped')

  eq(election_disable_result, true)
  eq(h2.manager.get_role(), 'disabled')
  eq(h2.manager.get_port(), nil)
  eq(#h2.editor_starts, 1)
  eq(h2.calls[#h2.calls], 'server.stop')
end

T['mutating input opts after enable does not alter failover host or port'] = function()
  local h = create_harness()
  local opts = make_opts({ host = '127.0.0.1', port = 44000, updates_per_second = 20 })
  h.queue_server_result({ port = nil, err = 'busy', err_code = 'EADDRINUSE' })
  h.manager.enable(opts)

  opts.host = '192.0.2.99'
  opts.port = 55555
  opts.updates_per_second = 1

  local ed = h.last_editor_opts()
  assert(ed.on_open ~= nil and ed.on_close ~= nil)
  ed.on_open()
  h.clock.advance(2000)

  h.queue_server_result({ port = 44000 })
  ed.on_close(1006, 'host stopped')

  eq(#h.server_starts, 2)
  local second_start = h.server_starts[2]
  assert(second_start ~= nil)
  eq(second_start.host, '127.0.0.1')
  eq(second_start.port, 44000)
  eq(second_start.updates_per_second, 20)
  eq(h.last_editor_opts().host, '127.0.0.1')
  eq(h.last_editor_opts().port, 44000)
  eq(h.last_editor_opts().updates_per_second, 20)
end

return T
