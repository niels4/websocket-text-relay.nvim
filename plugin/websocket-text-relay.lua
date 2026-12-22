local wtr = require('websocket-text-relay.wtr-commands')

vim.api.nvim_create_user_command('WtrEnable', wtr.enable, { nargs = 0 })
vim.api.nvim_create_user_command('WtrDisable', wtr.disable, { nargs = 0 })
vim.api.nvim_create_user_command('WtrToggle', wtr.toggle, { nargs = 0 })

-- Development helper: reloads all plugin modules and commands in place with the previous setup options.
local function reload()
  ---@type WtrUserOptions?
  local prev_opts = nil
  local options_mod = package.loaded['websocket-text-relay.options']
  if type(options_mod) == 'table' then
    prev_opts = options_mod.user_opts
  end

  wtr.disable()
  for name in pairs(package.loaded) do
    if type(name) == 'string' and (name == 'websocket-text-relay' or vim.startswith(name, 'websocket-text-relay.')) then
      package.loaded[name] = nil
    end
  end
  vim.cmd.runtime('plugin/websocket-text-relay.lua')
  require('websocket-text-relay').setup(prev_opts)
  vim.notify('WTR reloaded')
end

vim.api.nvim_create_user_command('WtrReload', reload, {
  nargs = 0,
  desc = 'Development helper: reload websocket-text-relay plugin',
})
