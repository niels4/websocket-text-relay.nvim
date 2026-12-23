-- Run with: nvim --headless --noplugin -u tests/helpers/integration-scaffold.lua -l tests/test.lua [args]

local MiniTest = require('mini.test')

-- Prevent orphaned child Neovim processes on Ctrl-C
local sig = assert(vim.uv.new_signal(), 'Failed to create signal handle')
sig:start('sigint', function()
  MiniTest.stop()
end)

local file ---@type string?
local line ---@type integer?
local filter ---@type string?
local suite ---@type string?

local i = 1
while i <= #_G.arg do
  local a = _G.arg[i]
  if a == '--unit' then
    suite = 'unit'
  elseif a == '--integration' then
    suite = 'integration'
  elseif a == '--filter' or a == '-f' then
    i = i + 1
    filter = _G.arg[i]
    if not filter then
      io.stderr:write('Missing pattern for ' .. a .. '\n')
      vim.cmd('cquit 2')
      return
    end
  elseif a == '--line' or a == '-l' then
    i = i + 1
    local parsed = tonumber(_G.arg[i])
    if not parsed then
      io.stderr:write('Invalid line number for ' .. a .. '\n')
      vim.cmd('cquit 2')
      return
    end
    line = math.floor(parsed)
  elseif a and not vim.startswith(a, '-') then
    file = a
  else
    io.stderr:write('Unknown argument: ' .. tostring(a) .. '\n')
    vim.cmd('cquit 2')
    return
  end
  i = i + 1
end

if line and not file then
  io.stderr:write('--line requires a test file path\n')
  vim.cmd('cquit 2')
  return
end

---@type table
local opts = { collect = {} }

if suite then
  opts.collect.find_files = function()
    return vim.fn.globpath(vim.fs.joinpath('tests', suite), '**/test_*.lua', true, true)
  end
end

if filter then
  opts.collect.filter_cases = function(case)
    local desc = table.concat(case.desc, ' | ')
    if desc:find(filter, 1, true) ~= nil then
      return true
    end
    local ok, matched = pcall(desc.match, desc, filter)
    return ok and matched ~= nil
  end
end

local ok, err = xpcall(function()
  if file and line then
    MiniTest.run_at_location({ file = file, line = line }, opts)
  elseif file then
    MiniTest.run_file(file, opts)
  else
    MiniTest.run(opts)
  end
end, debug.traceback)

if not ok then
  io.stderr:write(tostring(err) .. '\n')
  vim.cmd('cquit 1')
end
