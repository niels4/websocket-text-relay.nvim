local MiniTest = require('mini.test')

local eq = MiniTest.expect.equality
local child = MiniTest.new_child_neovim()

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child.restart({ '-u', 'tests/helpers/integration-scaffold.lua' })
      child.lua([[
        _G._test_notifications = {}
        vim.notify = function(msg)
          table.insert(_G._test_notifications, msg)
        end
        require('websocket-text-relay').setup({ port = 0 })
      ]])
    end,
    post_once = child.stop,
  },
})

T['WtrEnable starts server on ephemeral port and notifies'] = function()
  child.cmd('WtrEnable')
  local port = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  eq(type(port) == 'number' and port > 0, true)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })
end

T['WtrEnable and WtrDisable are idempotent'] = function()
  -- Disable when not running is a no-op
  child.cmd('WtrDisable')
  eq(child.lua_get('_G._test_notifications'), {})
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)

  -- First enable starts server and notifies
  child.cmd('WtrEnable')
  local port = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  eq(type(port) == 'number' and port > 0, true)
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

  -- Second enable is a no-op
  child.cmd('WtrEnable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), port)
  eq(child.lua_get('#_G._test_notifications'), 1)

  -- First disable stops server and notifies once
  child.cmd('WtrDisable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get('_G._test_notifications[2]'), 'WTR disabled')
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelay', event = 'VimLeavePre' })]]), 1)
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelayEditor' })]]), 0)

  -- Second disable is a no-op
  child.cmd('WtrDisable')
  eq(child.lua_get('#_G._test_notifications'), 2)
end

T['failed startup does not mark enabled or notify WTR Enabled'] = function()
  child.lua([[
    require('websocket-text-relay').setup({ host = 'not-an-ip-address', port = 0 })
  ]])

  child.cmd('WtrEnable')

  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_server()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_role()]]), 'disabled')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)

  local saw_enabled_msg = child.lua_get([[
    (function()
      for _, msg in ipairs(_G._test_notifications) do
        if msg == 'WTR Enabled' then
          return true
        end
      end
      return false
    end)()
  ]])
  eq(saw_enabled_msg, false)
end

T['WtrEnable enters client-only mode on busy port, guards WtrToggle, and disables cleanly'] = function()
  child.lua([[
    _G._test_now = 0
    vim.uv.now = function()
      return _G._test_now
    end
    local tcp = assert(vim.uv.new_tcp())
    assert(tcp:bind('127.0.0.1', 0))
    assert(tcp:listen(128, function() end))
    _G._busy_tcp = tcp
    _G._busy_port = tcp:getsockname().port
    require('websocket-text-relay').setup({ host = '127.0.0.1', port = _G._busy_port })
  ]])

  local ok, err = pcall(function()
    local busy_port = child.lua_get('_G._busy_port')

    child.cmd('WtrEnable')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_server()]]), false)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_role()]]), 'client')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), busy_port)
    eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

    -- At 0ms and 1000ms elapsed, WtrToggle guard blocks disable in client mode.
    child.cmd('WtrToggle')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_role()]]), 'client')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), busy_port)
    eq(child.lua_get('#_G._test_notifications'), 1)

    child.lua('_G._test_now = 1000')
    child.cmd('WtrToggle')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_role()]]), 'client')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), busy_port)
    eq(child.lua_get('#_G._test_notifications'), 1)

    child.cmd('WtrDisable')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_role()]]), 'disabled')
    eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
    eq(child.lua_get('_G._test_notifications[2]'), 'WTR disabled')
  end)

  pcall(function()
    child.lua([[
      if _G._busy_tcp and not _G._busy_tcp:is_closing() then
        _G._busy_tcp:close()
      end
      _G._busy_tcp = nil
    ]])
  end)

  if not ok then
    error(err, 0)
  end
end

T['WtrToggle enables, respects 1000ms monotonic guard, disables after guard, and re-enables'] = function()
  child.lua([[
    _G._test_now = 0
    vim.uv.now = function()
      return _G._test_now
    end
  ]])

  -- Immediately enables when disabled even at now = 0
  child.cmd('WtrToggle')
  local port1 = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  eq(type(port1) == 'number' and port1 > 0, true)
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

  -- Immediately after enabling (0ms elapsed), guard blocks disable
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), port1)
  eq(child.lua_get('#_G._test_notifications'), 1)

  -- At 1000ms elapsed (<= 1000ms guard boundary), guard still blocks disable
  child.lua('_G._test_now = 1000')
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), port1)
  eq(child.lua_get('#_G._test_notifications'), 1)

  -- After guard window elapses (> 1000ms), toggle disables and stops server
  child.lua('_G._test_now = 1001')
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  eq(child.lua_get('_G._test_notifications[2]'), 'WTR disabled')

  -- Toggling again immediately re-enables on a fresh ephemeral port
  child.cmd('WtrToggle')
  local port2 = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  eq(type(port2) == 'number' and port2 > 0, true)
  eq(child.lua_get('_G._test_notifications[3]'), 'WTR Enabled')
end

T['WtrReload unloads modules, re-registers commands, and notifies'] = function()
  child.lua([[
    _G._test_now = 1000
    vim.uv.now = function()
      return _G._test_now
    end
    require('websocket-text-relay.wtr-commands')._marker = true
    require('websocket-text-relay.editor.relay-manager')._marker = true
    require('websocket-text-relay.editor.editor-relay')._marker = true
    require('websocket-text-relay.editor.handle-message')._marker = true
    require('websocket-text-relay.editor.setup-autocmds')._marker = true
    require('websocket-text-relay.editor.state')._marker = true
    require('websocket-text-relay.websocket.http-server')._marker = true
    require('websocket-text-relay.websocket.server-thread')._marker = true
    require('websocket-text-relay.editor.ws-client')._marker = true
  ]])

  child.cmd('WtrToggle')
  child.cmd('WtrReload')

  eq(child.lua_get([[require('websocket-text-relay.wtr-commands')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.editor-relay')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.handle-message')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.setup-autocmds')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.state')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.websocket.http-server')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.websocket.server-thread')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.editor.ws-client')._marker == nil]]), true)
  eq(child.lua_get([[package.loaded['websocket-text-relay'] ~= nil]]), true)
  eq(child.lua_get('_G._test_notifications[#_G._test_notifications]'), 'WTR reloaded')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)
  local port_after_reload = child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]])
  eq(type(port_after_reload) == 'number' and port_after_reload > 0, true)

  -- Re-registered WtrToggle uses fresh module state and disables after guard elapses
  child.lua([[
    _G._test_notifications = {}
    _G._test_now = 2001
  ]])
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get('_G._test_notifications'), { 'WTR disabled' })
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelayEditor' })]]), 0)
end

T['WtrReload keeps server stopped when was_running is false'] = function()
  child.lua([[
    require('websocket-text-relay').setup({ enabled = true, port = 0 })
  ]])
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)

  child.cmd('WtrDisable')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)

  child.cmd('WtrReload')
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  eq(child.lua_get([[require('websocket-text-relay.options').user_opts.enabled]]), true)
end

T['WtrReload preserves options passed to setup'] = function()
  child.lua([[
    require('websocket-text-relay').setup({
      port = 0,
      updates_per_second = 60,
      allow_network_access = true,
      allowed_hosts = { 'example.com' },
    })
  ]])

  child.cmd('WtrReload')
  child.cmd('WtrReload')

  eq(child.lua_get([[require('websocket-text-relay.options').opts.port]]), 0)
  eq(child.lua_get([[require('websocket-text-relay.options').opts.updates_per_second]]), 60)
  eq(child.lua_get([[require('websocket-text-relay.options').opts.allow_network_access]]), true)
  eq(child.lua_get([[require('websocket-text-relay.options').opts.allowed_hosts]]), { 'example.com' })
end

T['VimLeavePre autocmd stops running server and does not duplicate across WtrReload'] = function()
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelay', event = 'VimLeavePre' })]]), 1)

  child.cmd('WtrEnable')
  child.cmd('WtrReload')
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelay', event = 'VimLeavePre' })]]), 1)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), true)

  child.lua([[vim.api.nvim_exec_autocmds('VimLeavePre', {})]])
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').is_enabled()]]), false)
  eq(child.lua_get([[require('websocket-text-relay.editor.relay-manager').get_port()]]), vim.NIL)
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelay', event = 'VimLeavePre' })]]), 1)
  eq(child.lua_get([[#vim.api.nvim_get_autocmds({ group = 'WebsocketTextRelayEditor' })]]), 0)
end

T['options.set_opts validates atomically and normalizes localhost'] = function()
  local results = child.lua_get([[(function()
    local options = require('websocket-text-relay.options')

    options.set_opts({ host = 'localhost', port = 1234, updates_per_second = 15, allowed_hosts = { 'example.com' } })
    local lower_host = options.opts.host
    local lower_user_host = options.user_opts.host

    options.set_opts({ host = 'LOCALHOST', port = 1234, updates_per_second = 15, allowed_hosts = { 'example.com' } })
    local upper_host = options.opts.host
    local upper_user_host = options.user_opts.host

    local prev_opts = vim.deepcopy(options.opts)
    local prev_user_opts = vim.deepcopy(options.user_opts)

    local invalid_cases = {
      'not-a-table',
      { port = -1 },
      { port = 65536 },
      { port = 1.5 },
      { port = '80' },
      { port = 0 / 0 },
      { port = math.huge },
      { updates_per_second = 0 },
      { updates_per_second = -1 },
      { updates_per_second = 0 / 0 },
      { updates_per_second = math.huge },
      { host = '' },
      { host = 'bad host' },
      { allowed_hosts = 'str' },
      { allowed_hosts = { 123 } },
      { allowed_hosts = { '' } },
      { allowed_hosts = { 'a b' } },
      { allowed_hosts = { 'a,b' } },
      { enabled = 'yes' },
      { allow_network_access = 1 },
    }

    local all_rejected = true
    local preserved = true
    for _, case in ipairs(invalid_cases) do
      local ok = pcall(options.set_opts, case)
      if ok then
        all_rejected = false
      end
      if not vim.deep_equal(options.opts, prev_opts) or not vim.deep_equal(options.user_opts, prev_user_opts) then
        preserved = false
      end
    end

    return {
      lower_host = lower_host,
      lower_user_host = lower_user_host,
      upper_host = upper_host,
      upper_user_host = upper_user_host,
      all_rejected = all_rejected,
      preserved = preserved,
    }
  end)()]])

  eq(results.lower_host, '127.0.0.1')
  eq(results.lower_user_host, 'localhost')
  eq(results.upper_host, '127.0.0.1')
  eq(results.upper_user_host, 'LOCALHOST')
  eq(results.all_rejected, true)
  eq(results.preserved, true)
end

return T
