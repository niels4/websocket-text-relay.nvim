-- Run with: nvim --clean -l tests/deps.lua

local deps = {
  {
    name = 'mini.test',
    url = 'https://github.com/nvim-mini/mini.test.git',
    rev = 'e0ef84ad615f8348f451ee29b1d220cb93f6946c', -- v0.19.0
  },
}

---@param cmd string[]
---@param cwd? string
---@return string
local function git(cmd, cwd)
  local res = vim.system(vim.list_extend({ 'git' }, cmd), { cwd = cwd, text = true }):wait()
  if res.code ~= 0 then
    error(string.format('git %s failed (%d): %s', table.concat(cmd, ' '), res.code, res.stderr or ''))
  end
  return vim.trim(res.stdout or '')
end

vim.fn.mkdir('.deps', 'p')

for _, dep in ipairs(deps) do
  local dir = vim.fs.joinpath('.deps', dep.name)
  if vim.fn.isdirectory(dir) == 0 then
    git({ 'init', '-q', dir })
    git({ 'remote', 'add', 'origin', dep.url }, dir)
  end

  local ok, head = pcall(git, { 'rev-parse', 'HEAD' }, dir)
  if not ok or head ~= dep.rev then
    git({ 'fetch', '--depth', '1', 'origin', dep.rev }, dir)
    git({ 'checkout', '--detach', '-q', 'FETCH_HEAD' }, dir)
  end
end
