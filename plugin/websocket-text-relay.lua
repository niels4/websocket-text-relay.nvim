local relay_manager = require('websocket-text-relay.editor.relay-manager')
local wtr = require('websocket-text-relay.wtr-commands')

local augroup = vim.api.nvim_create_augroup('WebsocketTextRelay', { clear = true })

vim.api.nvim_create_user_command('WtrEnable', wtr.enable, { nargs = 0, desc = 'Start the websocket-text-relay server' })
vim.api.nvim_create_user_command('WtrDisable', wtr.disable, { nargs = 0, desc = 'Stop the websocket-text-relay server' })
vim.api.nvim_create_user_command('WtrToggle', wtr.toggle, { nargs = 0, desc = 'Toggle the websocket-text-relay server' })

vim.api.nvim_create_autocmd('VimLeavePre', {
  group = augroup,
  callback = function()
    wtr.disable()
  end,
})

-- Development helper: reloads all plugin modules and commands in place with the previous setup options.
local function reload()
  ---@type WtrUserOptions?
  local prev_opts = nil
  local options_mod = package.loaded['websocket-text-relay.options']
  if type(options_mod) == 'table' then
    prev_opts = options_mod.user_opts
  end
  local was_running = relay_manager.is_enabled()

  wtr.disable()
  for name in pairs(package.loaded) do
    if type(name) == 'string' and (name == 'websocket-text-relay' or vim.startswith(name, 'websocket-text-relay.')) then
      package.loaded[name] = nil
    end
  end
  vim.cmd.runtime('plugin/websocket-text-relay.lua')
  require('websocket-text-relay')
  if prev_opts ~= nil then
    require('websocket-text-relay.options').set_opts(prev_opts)
  end
  if was_running then
    require('websocket-text-relay.wtr-commands').enable()
  end
  vim.notify('WTR reloaded')
end

vim.api.nvim_create_user_command('WtrReload', reload, {
  nargs = 0,
  desc = 'Development helper: reload websocket-text-relay plugin',
})
