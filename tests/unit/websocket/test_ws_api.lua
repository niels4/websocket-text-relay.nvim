local bit = require('bit')
local MiniTest = require('mini.test')
local message_encoder = require('websocket-text-relay.websocket.message-encoder')
local state = require('websocket-text-relay.websocket.state')
local ws_api = require('websocket-text-relay.websocket.api.ws-api')

local eq = MiniTest.expect.equality
local CODES = message_encoder.RESPONSE_API_CODES
local LEVELS = message_encoder.LOG_LEVELS

---@param n integer
---@return string
local function u16_be(n)
  return string.char(bit.band(bit.rshift(n, 8), 0xFF), bit.band(n, 0xFF))
end

---@param n integer
---@return string
local function u32_be(n)
  return string.char(bit.band(bit.rshift(n, 24), 0xFF), bit.band(bit.rshift(n, 16), 0xFF), bit.band(bit.rshift(n, 8), 0xFF), bit.band(n, 0xFF))
end

---@param is_editor boolean
---@param pid integer
---@param name string
---@return string
local function msg_init(is_editor, pid, name)
  return string.char(0x01, is_editor and 1 or 0) .. u32_be(pid) .. name
end

---@param ends_with string
---@return string
local function msg_watch(ends_with)
  return string.char(0x02) .. ends_with
end

---@param ends_with string
---@return string
local function msg_unwatch(ends_with)
  return string.char(0x03) .. ends_with
end

---@param file_name string
---@param contents string
---@return string
local function msg_relay(file_name, contents)
  return string.char(0x04) .. u16_be(#file_name) .. file_name .. contents
end

---@param data string
---@return string
local function msg_echo(data)
  return string.char(0xFC) .. data
end

---@param suffixes string[]
---@return string?
local function watched_files(suffixes)
  local payload = message_encoder.encode_watched_files(suffixes)
  return payload
end

---@param raw_ends_with string
---@return string?
local function file_update_header(raw_ends_with)
  local header = message_encoder.encode_file_update_header(raw_ends_with)
  return header
end

---@param payload WsSendPayload?
---@return string
local function flatten(payload)
  if payload == nil then
    return ''
  end
  if type(payload) == 'table' then
    return table.concat(payload)
  end
  return payload
end

---@return uv.uv_tcp_t
---@return WsSendPayload[]
local function connect_mock()
  local h = {}
  local handle = h --[[@as uv.uv_tcp_t]]
  ---@type WsSendPayload[]
  local sent = {}
  ws_api.on_connect(handle, function(payload)
    sent[#sent + 1] = payload
  end)
  return handle, sent
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      ws_api.on_server_stop()
    end,
    post_case = function()
      ws_api.on_server_stop()
    end,
  },
})

T['INIT'] = MiniTest.new_set()

T['INIT']['sends WATCHED_FILES snapshot to editors and supports repeat INIT'] = function()
  local watcher, watcher_sent = connect_mock()
  ws_api.on_message(watcher, msg_init(false, 0, 'browser'))
  eq(#watcher_sent, 0)

  ws_api.on_message(watcher, msg_watch('src/b.js'))
  ws_api.on_message(watcher, msg_watch('./a.js'))

  local editor, editor_sent = connect_mock()
  ws_api.on_message(editor, msg_init(true, 1234, 'nvim'))
  eq(#editor_sent, 1)
  eq(editor_sent[1], watched_files({ 'a.js', 'src/b.js' }))
  eq(state.clients[editor].pid, 1234)
  eq(state.clients[editor].name, 'nvim')

  -- Repeat INIT with is_editor=true updates metadata (clearing pid=0) and resends snapshot.
  ws_api.on_message(editor, msg_init(true, 0, 'nvim-2'))
  eq(#editor_sent, 2)
  eq(editor_sent[2], watched_files({ 'a.js', 'src/b.js' }))
  eq(state.clients[editor].pid, nil)
  eq(state.clients[editor].name, 'nvim-2')

  -- Toggling is_editor=false stops notifications.
  ws_api.on_message(editor, msg_init(false, 0, 'viewer'))
  eq(#editor_sent, 2)
  ws_api.on_message(watcher, msg_watch('c.js'))
  eq(#editor_sent, 2)
end

T['WATCH_FILE'] = MiniTest.new_set()

T['WATCH_FILE']['logs error for invalid path'] = function()
  local w, sent = connect_mock()
  ws_api.on_message(w, msg_watch('../secret'))
  eq(#sent, 1)
  local first = flatten(sent[1])
  eq(first:byte(1), CODES.LOG)
  eq(first:byte(2), LEVELS.ERROR)
end

T['WATCH_FILE']['sends WATCHED_FILES before REQUEST_FILE and skips self-request'] = function()
  local editor, editor_sent = connect_mock()
  ws_api.on_message(editor, msg_init(true, 10, 'nvim-1'))
  eq(#editor_sent, 1) -- initial empty snapshot

  local w1, w1_sent = connect_mock()
  ws_api.on_message(w1, msg_watch('./app.js'))
  eq(#w1_sent, 0)

  -- Brand new suffix: WATCHED_FILES then REQUEST_FILE.
  eq(#editor_sent, 3)
  eq(editor_sent[2], watched_files({ 'app.js' }))
  eq(editor_sent[3], message_encoder.encode_request_file('app.js'))

  -- Duplicate exact raw_ends_with on same client: silent no-op.
  ws_api.on_message(w1, msg_watch('./app.js'))
  eq(#editor_sent, 3)

  -- Second watcher on same norm_suffix: skips WATCHED_FILES, sends REQUEST_FILE.
  local w2 = connect_mock()
  ws_api.on_message(w2, msg_watch('app.js'))
  eq(#editor_sent, 4)
  eq(editor_sent[4], message_encoder.encode_request_file('app.js'))

  -- Editor watching a file gets WATCHED_FILES (new global suffix) but not REQUEST_FILE for itself.
  ws_api.on_message(editor, msg_watch('editor-own.js'))
  eq(#editor_sent, 5)
  eq(editor_sent[5], watched_files({ 'app.js', 'editor-own.js' }))
end

T['UNWATCH_FILE and disconnect'] = MiniTest.new_set()

T['UNWATCH_FILE and disconnect']['rejects invalid paths with LOG ERROR'] = function()
  local w, sent = connect_mock()
  for _, bad in ipairs({ '../x', 'dir/', 'dir/.', '.' }) do
    ws_api.on_message(w, msg_unwatch(bad))
  end
  eq(#sent, 4)
  for _, payload in ipairs(sent) do
    local raw = flatten(payload)
    eq(raw:byte(1), CODES.LOG)
    eq(raw:byte(2), LEVELS.ERROR)
  end
end

T['UNWATCH_FILE and disconnect']['matches exact raw key and broadcasts only when global set changes'] = function()
  local editor, editor_sent = connect_mock()
  ws_api.on_message(editor, msg_init(true, 1, 'nvim'))
  eq(#editor_sent, 1)

  local w1 = connect_mock()
  local w2 = connect_mock()
  ws_api.on_message(w1, msg_watch('./app.js'))
  eq(#editor_sent, 3) -- snapshot + request

  ws_api.on_message(w2, msg_watch('app.js'))
  eq(#editor_sent, 4) -- request only

  -- Wrong raw spelling is a silent no-op.
  ws_api.on_message(w1, msg_unwatch('app.js'))
  eq(#editor_sent, 4)

  -- Removing one of two global refs does not broadcast.
  ws_api.on_message(w1, msg_unwatch('./app.js'))
  eq(#editor_sent, 4)

  -- Disconnecting the last watcher broadcasts the empty snapshot.
  ws_api.on_disconnect(w2)
  eq(#editor_sent, 5)
  eq(editor_sent[5], watched_files({}))
end

T['RELAY_FILE'] = MiniTest.new_set()

T['RELAY_FILE']['handles invalid path and zero-match silently'] = function()
  local editor, editor_sent = connect_mock()
  ws_api.on_message(editor, msg_init(true, 1, 'nvim'))

  ws_api.on_message(editor, msg_relay('../bad.js', 'secret'))
  eq(#editor_sent, 2)
  local raw = flatten(editor_sent[2])
  eq(raw:byte(1), CODES.LOG)
  eq(raw:byte(2), LEVELS.ERROR)

  ws_api.on_message(editor, msg_relay('/repo/unwatched.js', 'body'))
  eq(#editor_sent, 2)
end

T['RELAY_FILE']['delivers scatter-gather sharing contents, 0-byte string, self-echo suppression, and deterministic order'] = function()
  local sender, sender_sent = connect_mock()
  ws_api.on_message(sender, msg_init(true, 1, 'nvim'))
  ws_api.on_message(sender, msg_watch('app.js'))

  local w1, w1_sent = connect_mock()
  ws_api.on_message(w1, msg_watch('src/app.js'))
  ws_api.on_message(w1, msg_watch('./app.js'))

  local w2, w2_sent = connect_mock()
  ws_api.on_message(w2, msg_watch('app.js'))

  local body = 'console.log(42);'
  local before_relay = #sender_sent
  ws_api.on_message(sender, msg_relay('/repo/src/app.js', body))

  -- Sender must not receive its own relay.
  eq(#sender_sent, before_relay)

  -- w1 has two matching overlapping watches delivered in raw_ends_with ascending order.
  eq(#w1_sent, 2)
  eq(type(w1_sent[1]), 'table')
  eq(type(w1_sent[2]), 'table')
  local p1 = w1_sent[1] --[[@as string[] ]]
  local p2 = w1_sent[2] --[[@as string[] ]]
  eq(p1[1], file_update_header('./app.js'))
  eq(p2[1], file_update_header('src/app.js'))
  eq(p1[2], body)
  eq(p2[2], body)

  eq(#w2_sent, 1)
  eq(type(w2_sent[1]), 'table')
  local p3 = w2_sent[1] --[[@as string[] ]]
  eq(p3[1], file_update_header('app.js'))
  eq(p3[2], body)

  -- 0-byte contents sends plain header string.
  ws_api.on_message(sender, msg_relay('/repo/src/app.js', ''))
  eq(#w2_sent, 2)
  eq(type(w2_sent[2]), 'string')
  eq(w2_sent[2], file_update_header('app.js'))
end

T['ECHO_REQUEST'] = MiniTest.new_set()

T['ECHO_REQUEST']['returns scatter-gather pair for non-empty and 1-byte string for empty'] = function()
  local c, sent = connect_mock()
  ws_api.on_message(c, msg_echo('\x00\xFFhello'))
  ws_api.on_message(c, msg_echo(''))

  eq(#sent, 2)
  eq(type(sent[1]), 'table')
  local p1 = sent[1] --[[@as string[] ]]
  eq(p1[1], '\xFD')
  eq(p1[2], '\x00\xFFhello')
  eq(type(sent[2]), 'string')
  eq(sent[2], '\xFD')
end

T['reentrancy'] = MiniTest.new_set()

T['reentrancy']['stale outer WATCHED_FILES broadcast stops after nested disconnect broadcast'] = function()
  local e1_h = {}
  local e1 = e1_h --[[@as uv.uv_tcp_t]]
  local w_h = {}
  local w = w_h --[[@as uv.uv_tcp_t]]
  local e2_h = {}
  local e2 = e2_h --[[@as uv.uv_tcp_t]]

  ---@type WsSendPayload[]
  local e1_sent = {}
  ---@type WsSendPayload[]
  local e2_sent = {}

  local trigger = false
  ws_api.on_connect(e1, function(payload)
    e1_sent[#e1_sent + 1] = payload
    if trigger then
      trigger = false
      ws_api.on_disconnect(w)
    end
  end)
  ws_api.on_connect(w, function(_) end)
  ws_api.on_connect(e2, function(payload)
    e2_sent[#e2_sent + 1] = payload
  end)

  ws_api.on_message(e1, msg_init(true, 1, 'e1'))
  ws_api.on_message(e2, msg_init(true, 2, 'e2'))
  eq(#e1_sent, 1)
  eq(#e2_sent, 1)

  trigger = true
  ws_api.on_message(w, msg_watch('temp.js'))

  -- e1 received: init([]), outer(['temp.js']), inner([]) -> last is [].
  eq(e1_sent[#e1_sent], watched_files({}))
  -- e2 must NOT receive the stale outer ['temp.js'] after the nested [].
  eq(e2_sent[#e2_sent], watched_files({}))
  eq(#e2_sent, 2)
end

T['reentrancy']['watcher evicted during first overlapping relay does not receive second FILE_UPDATE'] = function()
  local sender = connect_mock()
  local w_h = {}
  local w = w_h --[[@as uv.uv_tcp_t]]
  ---@type WsSendPayload[]
  local w_sent = {}
  ws_api.on_connect(w, function(payload)
    w_sent[#w_sent + 1] = payload
    ws_api.on_disconnect(w)
  end)

  ws_api.on_message(w, msg_watch('app.js'))
  ws_api.on_message(w, msg_watch('src/app.js'))

  ws_api.on_message(sender, msg_relay('/repo/src/app.js', 'data'))
  eq(#w_sent, 1)
  eq(state.clients[w], nil)
end

T['reentrancy']['editor evicted during Step 1 WATCHED_FILES does not cause stale REQUEST_FILE'] = function()
  local e1_h = {}
  local e1 = e1_h --[[@as uv.uv_tcp_t]]
  local e2_h = {}
  local e2 = e2_h --[[@as uv.uv_tcp_t]]

  ---@type WsSendPayload[]
  local e1_sent = {}
  ---@type WsSendPayload[]
  local e2_sent = {}

  local evict_e2 = false
  ws_api.on_connect(e1, function(payload)
    e1_sent[#e1_sent + 1] = payload
    if evict_e2 then
      evict_e2 = false
      ws_api.on_disconnect(e2)
    end
  end)
  ws_api.on_connect(e2, function(payload)
    e2_sent[#e2_sent + 1] = payload
  end)

  ws_api.on_message(e1, msg_init(true, 1, 'e1'))
  ws_api.on_message(e2, msg_init(true, 2, 'e2'))

  evict_e2 = true
  ws_api.on_message(e2, msg_watch('vanishing.js'))

  -- Verify e1 never received REQUEST_FILE for 'vanishing.js'.
  for _, payload in ipairs(e1_sent) do
    local raw = flatten(payload)
    eq(raw:byte(1) ~= CODES.REQUEST_FILE, true)
  end
  eq(state.clients[e2], nil)
  eq(state.watched_refcounts['vanishing.js'], nil)
end

return T
