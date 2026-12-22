vim.opt.rtp:prepend(vim.fn.getcwd())

if #vim.api.nvim_list_uis() == 0 then
  local mini_test_dir = vim.fs.joinpath(vim.fn.getcwd(), '.deps', 'mini.test')
  if vim.fn.isdirectory(mini_test_dir) == 1 then
    vim.opt.rtp:append(mini_test_dir)
    require('mini.test').setup()
  end
end
