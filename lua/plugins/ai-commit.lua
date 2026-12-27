--- @type LazySpec
return {
  dir = vim.fn.stdpath 'config' .. '/local/ai-commit',
  name = 'ai-commit',
  ft = 'gitcommit',
  cmd = { 'AICommit', 'AICommitModel', 'AICommitSummaryModel', 'AICommitRefinementModel' },
  keys = {
    -- Don't fall back to opening Neogit if the prefix times out in the editor.
    { '<leader>g', '<nop>', ft = 'gitcommit' },
    { '<leader>ga', '<cmd>AICommit<cr>', ft = 'gitcommit', desc = '[G]it [A]I generate or revise commit message' },
  },
  dependencies = { 'nvim-lua/plenary.nvim', 'ai-provider' },
  opts = {},
  config = function(_, opts)
    require('ai-commit').setup(opts)
  end,
}
