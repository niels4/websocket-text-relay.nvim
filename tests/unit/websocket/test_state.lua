local MiniTest = require('mini.test')
local state = require('websocket-text-relay.websocket.state')

local eq = MiniTest.expect.equality

---@return uv.uv_tcp_t
local function fake_handle()
  local h = {}
  return h --[[@as uv.uv_tcp_t]]
end

---@return WsApiClient
local function register_client()
  local handle = fake_handle()
  ---@type WsApiClient
  local client = {
    id = state.next_client_id(),
    send = function(_) end,
    name = '',
    is_editor = false,
    watched_files = {},
  }
  state.clients[handle] = client
  return client
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      state.clear()
    end,
    post_case = function()
      state.clear()
    end,
  },
})

T['watches'] = MiniTest.new_set()

T['watches']['add_watch and remove_watch handle duplicates and missing entries'] = function()
  local c = register_client()

  local added1, changed1 = state.add_watch(c, './app.js', 'app.js')
  eq(added1, true)
  eq(changed1, true)
  eq(state.watched_refcounts['app.js'], 1)
  eq(state.watched_version, 1)

  local added2, changed2 = state.add_watch(c, './app.js', 'app.js')
  eq(added2, false)
  eq(changed2, false)
  eq(state.watched_refcounts['app.js'], 1)
  eq(state.watched_version, 1)

  local rem_missing, chg_missing = state.remove_watch(c, 'app.js')
  eq(rem_missing, false)
  eq(chg_missing, false)
  eq(state.watched_version, 1)

  local rem1, chg1 = state.remove_watch(c, './app.js')
  eq(rem1, true)
  eq(chg1, true)
  eq(state.watched_refcounts['app.js'], nil)
  eq(state.watched_version, 2)

  local rem2, chg2 = state.remove_watch(c, './app.js')
  eq(rem2, false)
  eq(chg2, false)
  eq(state.watched_version, 2)
end

T['watches']['tracks refcounts across multiple clients'] = function()
  local c1 = register_client()
  local c2 = register_client()

  local a1, chg1 = state.add_watch(c1, 'src/app.js', 'src/app.js')
  eq(a1, true)
  eq(chg1, true)
  eq(state.watched_refcounts['src/app.js'], 1)
  eq(state.watched_version, 1)

  local a2, chg2 = state.add_watch(c2, './src/app.js', 'src/app.js')
  eq(a2, true)
  eq(chg2, false)
  eq(state.watched_refcounts['src/app.js'], 2)
  eq(state.watched_version, 1)

  local r1, rc1 = state.remove_watch(c1, 'src/app.js')
  eq(r1, true)
  eq(rc1, false)
  eq(state.watched_refcounts['src/app.js'], 1)
  eq(state.watched_version, 1)

  local r2, rc2 = state.remove_watch(c2, './src/app.js')
  eq(r2, true)
  eq(rc2, true)
  eq(state.watched_refcounts['src/app.js'], nil)
  eq(state.watched_version, 2)
end

T['watches']['tracks alias spellings on the same client independently'] = function()
  local c = register_client()

  local a1, chg1 = state.add_watch(c, './app.js', 'app.js')
  eq(a1, true)
  eq(chg1, true)
  eq(state.watched_refcounts['app.js'], 1)
  eq(state.watched_version, 1)

  local a2, chg2 = state.add_watch(c, 'app.js', 'app.js')
  eq(a2, true)
  eq(chg2, false)
  eq(state.watched_refcounts['app.js'], 2)
  eq(state.watched_version, 1)

  eq(state.get_client_watched_files(c), { './app.js', 'app.js' })
  eq(state.get_watched_files(), { 'app.js' })

  local r1, rc1 = state.remove_watch(c, './app.js')
  eq(r1, true)
  eq(rc1, false)
  eq(state.watched_refcounts['app.js'], 1)
  eq(state.watched_version, 1)
  eq(state.get_client_watched_files(c), { 'app.js' })

  local r2, rc2 = state.remove_watch(c, 'app.js')
  eq(r2, true)
  eq(rc2, true)
  eq(state.watched_refcounts['app.js'], nil)
  eq(state.watched_version, 2)
  eq(state.get_client_watched_files(c), {})
  eq(state.get_watched_files(), {})
end

T['remove_client'] = MiniTest.new_set()

T['remove_client']['bumps watched_version at most once when dropping multiple unique suffixes'] = function()
  local h1 = fake_handle()
  local c1 = {
    id = state.next_client_id(),
    send = function(_) end,
    name = 'w1',
    is_editor = false,
    watched_files = {},
  }
  state.clients[h1] = c1

  local h2 = fake_handle()
  local c2 = {
    id = state.next_client_id(),
    send = function(_) end,
    name = 'w2',
    is_editor = false,
    watched_files = {},
  }
  state.clients[h2] = c2

  state.add_watch(c1, 'a.js', 'a.js')
  state.add_watch(c1, 'b.js', 'b.js')
  state.add_watch(c1, 'shared.js', 'shared.js')
  state.add_watch(c2, 'shared.js', 'shared.js')
  eq(state.watched_version, 3)

  local removed, global_changed = state.remove_client(h1)
  eq(removed, true)
  eq(global_changed, true)
  eq(state.clients[h1], nil)
  eq(state.watched_refcounts['a.js'], nil)
  eq(state.watched_refcounts['b.js'], nil)
  eq(state.watched_refcounts['shared.js'], 1)
  eq(state.watched_version, 4)

  local removed_again, chg_again = state.remove_client(h1)
  eq(removed_again, false)
  eq(chg_again, false)
  eq(state.watched_version, 4)
end

T['remove_client']['does not bump watched_version when client has no unique global watches'] = function()
  local h1 = fake_handle()
  local c1 = {
    id = state.next_client_id(),
    send = function(_) end,
    name = 'w1',
    is_editor = false,
    watched_files = {},
  }
  state.clients[h1] = c1

  local h2 = fake_handle()
  local c2 = {
    id = state.next_client_id(),
    send = function(_) end,
    name = 'w2',
    is_editor = false,
    watched_files = {},
  }
  state.clients[h2] = c2

  state.add_watch(c1, 'shared.js', 'shared.js')
  state.add_watch(c2, 'shared.js', 'shared.js')
  eq(state.watched_version, 1)

  local removed, global_changed = state.remove_client(h1)
  eq(removed, true)
  eq(global_changed, false)
  eq(state.watched_version, 1)
  eq(state.watched_refcounts['shared.js'], 1)
end

T['sorting and clear'] = MiniTest.new_set()

T['sorting and clear']['returns sorted global normalized suffixes and sorted verbatim client keys'] = function()
  local c = register_client()
  state.add_watch(c, 'z.js', 'z.js')
  state.add_watch(c, './src/b.js', 'src/b.js')
  state.add_watch(c, '/a.js', 'a.js')

  eq(state.get_watched_files(), { 'a.js', 'src/b.js', 'z.js' })
  eq(state.get_client_watched_files(c), { './src/b.js', '/a.js', 'z.js' })
end

T['sorting and clear']['clear resets clients, refcounts, next_id, and watched_version'] = function()
  local c = register_client()
  eq(c.id, 1)
  state.add_watch(c, 'app.js', 'app.js')
  eq(state.watched_version, 1)

  state.clear()

  eq(next(state.clients), nil)
  eq(next(state.watched_refcounts), nil)
  eq(state.watched_version, 0)
  eq(state.next_client_id(), 1)
end

return T
