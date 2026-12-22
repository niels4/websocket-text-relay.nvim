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
      ]])
    end,
    post_once = child.stop,
  },
})

T['WtrEnable notifies WTR Enabled'] = function()
  child.cmd('WtrEnable')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })
end

T['WtrDisable notifies WTR disabled'] = function()
  child.cmd('WtrDisable')
  eq(child.lua_get('_G._test_notifications'), { 'WTR disabled' })
end

T['WtrToggle enables, respects 1-second startup guard, disables after guard, and re-enables'] = function()
  child.lua([[
    _G._test_now = 1000
    os.time = function()
      return _G._test_now
    end
  ]])

  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

  -- Immediately after enabling (0s elapsed), guard blocks disable
  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

  -- At 1s elapsed (<= 1s guard boundary), guard still blocks disable
  child.lua('_G._test_now = 1001')
  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled' })

  -- After guard window elapses (> 1s), toggle disables
  child.lua('_G._test_now = 1002')
  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled', 'WTR disabled' })

  -- Toggling again enables
  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled', 'WTR disabled', 'WTR Enabled' })
end

T['WtrReload unloads modules, re-registers commands, and notifies'] = function()
  child.lua([[
    _G._test_now = 1000
    os.time = function()
      return _G._test_now
    end
    require('websocket-text-relay.wtr-commands')._marker = true
    require('websocket-text-relay.websocket.server')._marker = true
  ]])

  child.cmd('WtrToggle')
  child.cmd('WtrReload')

  eq(child.lua_get([[require('websocket-text-relay.wtr-commands')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.websocket.server')._marker == nil]]), true)
  eq(child.lua_get([[package.loaded['websocket-text-relay'] ~= nil]]), true)
  eq(child.lua_get('_G._test_notifications[#_G._test_notifications]'), 'WTR reloaded')

  -- Re-registered WtrToggle uses the fresh module state rather than the old startup guard
  child.lua('_G._test_notifications = {}')
  child.cmd('WtrToggle')
  eq(child.lua_get('_G._test_notifications[1]'), 'WTR Enabled')
end

T['WtrReload preserves options passed to setup'] = function()
  child.lua([[
    require('websocket-text-relay').setup({
      updates_per_second = 60,
      allow_network_access = true,
      allowed_hosts = { 'example.com' },
    })
  ]])

  child.cmd('WtrReload')
  child.cmd('WtrReload')

  eq(child.lua_get([[require('websocket-text-relay.options').opts.updates_per_second]]), 60)
  eq(child.lua_get([[require('websocket-text-relay.options').opts.allow_network_access]]), true)
  eq(child.lua_get([[require('websocket-text-relay.options').opts.allowed_hosts]]), { 'example.com' })
end

return T
