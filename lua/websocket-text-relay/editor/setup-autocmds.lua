local state = require('websocket-text-relay.editor.state')

local AUGROUP_NAME = 'WebsocketTextRelayEditor'

local M = {}

M.setup = function()
  local group = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

  vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile' }, {
    group = group,
    callback = function(ev)
      if not state.running then
        return
      end
      local matched, newly_activated, raw_name = state.reconcile_buffer(ev.buf)
      if matched and newly_activated and raw_name then
        state.send_relay_file(raw_name, state.get_buffer_contents(ev.buf))
      end
    end,
  })

  vim.api.nvim_create_autocmd('BufFilePost', {
    group = group,
    callback = function(ev)
      if not state.running then
        return
      end
      local matched, _, raw_name = state.reconcile_buffer(ev.buf)
      if matched and raw_name then
        state.cancel_buffer_throttle(ev.buf)
        state.send_relay_file(raw_name, state.get_buffer_contents(ev.buf))
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout', 'BufUnload' }, {
    group = group,
    callback = function(ev)
      state.deactivate_buffer(ev.buf)
    end,
  })
end

M.clear = function()
  vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })
end

return M
