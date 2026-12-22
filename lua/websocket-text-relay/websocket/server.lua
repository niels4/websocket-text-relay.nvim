local function start()
  vim.notify('Websocket server started.')
end

local function stop()
  vim.notify('Websocket server stopped.')
end

return {
  start = start,
  stop = stop,
}
