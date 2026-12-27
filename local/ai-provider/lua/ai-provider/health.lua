local M = {}
function M.check()
  vim.health.start 'AI Provider'
  if vim.fn.executable 'curl' == 1 then
    vim.health.ok 'curl available'
  else
    vim.health.error 'Install curl'
  end
  for id, p in pairs(require('ai-provider').health()) do
    if p.error then
      vim.health.warn(id .. ': ' .. p.error)
    elseif p.updated then
      vim.health.ok(id .. ': catalog updated ' .. os.date('%c', p.updated))
    else
      vim.health.info(id .. ': not checked. Run :AIProvider check')
    end
  end
end
return M
