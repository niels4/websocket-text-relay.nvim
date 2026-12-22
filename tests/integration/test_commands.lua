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
  local port = child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]])
  eq(type(port) == 'number' and port > 0, true)
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled', ('WS Server listening on 127.0.0.1:%d'):format(port) })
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
  local port1 = child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]])
  eq(type(port1) == 'number' and port1 > 0, true)
  eq(child.lua_get('_G._test_notifications'), { 'WTR Enabled', ('WS Server listening on 127.0.0.1:%d'):format(port1) })

  -- Immediately after enabling (0s elapsed), guard blocks disable
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]]), port1)
  eq(child.lua_get('#_G._test_notifications'), 2)

  -- At 1s elapsed (<= 1s guard boundary), guard still blocks disable
  child.lua('_G._test_now = 1001')
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]]), port1)
  eq(child.lua_get('#_G._test_notifications'), 2)

  -- After guard window elapses (> 1s), toggle disables and stops server
  child.lua('_G._test_now = 1002')
  child.cmd('WtrToggle')
  eq(child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]]), vim.NIL)
  eq(child.lua_get('_G._test_notifications[3]'), 'WTR disabled')
  eq(child.lua_get('_G._test_notifications[4]'), 'WS Server stopped')

  -- Toggling again re-enables on a fresh ephemeral port
  child.cmd('WtrToggle')
  local port2 = child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]])
  eq(type(port2) == 'number' and port2 > 0, true)
  eq(child.lua_get('_G._test_notifications[5]'), 'WTR Enabled')
  eq(child.lua_get('_G._test_notifications[6]'), ('WS Server listening on 127.0.0.1:%d'):format(port2))
end

T['WtrReload unloads modules, re-registers commands, and notifies'] = function()
  child.lua([[
    _G._test_now = 1000
    os.time = function()
      return _G._test_now
    end
    require('websocket-text-relay.wtr-commands')._marker = true
    require('websocket-text-relay.websocket.http-server')._marker = true
  ]])

  child.cmd('WtrToggle')
  child.cmd('WtrReload')

  eq(child.lua_get([[require('websocket-text-relay.wtr-commands')._marker == nil]]), true)
  eq(child.lua_get([[require('websocket-text-relay.websocket.http-server')._marker == nil]]), true)
  eq(child.lua_get([[package.loaded['websocket-text-relay'] ~= nil]]), true)
  eq(child.lua_get('_G._test_notifications[#_G._test_notifications]'), 'WTR reloaded')

  -- Re-registered WtrToggle uses the fresh module state rather than the old startup guard
  child.lua('_G._test_notifications = {}')
  child.cmd('WtrToggle')
  local port = child.lua_get([[require('websocket-text-relay.websocket.ws-server').get_port()]])
  eq(type(port) == 'number' and port > 0, true)
  eq(child.lua_get('_G._test_notifications[1]'), 'WTR Enabled')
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

return T
