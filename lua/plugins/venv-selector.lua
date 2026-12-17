--- @type LazySpec | LazySpec[]
return {
  {
    'linux-cultist/venv-selector.nvim',
    branch = 'main',
    dependencies = {
      'neovim/nvim-lspconfig',
      'mfussenegger/nvim-dap',
      'mfussenegger/nvim-dap-python', --optional
      { 'nvim-telescope/telescope.nvim', dependencies = { 'nvim-lua/plenary.nvim' } },
    },
    keys = {
      { '<leader>sv', '<cmd>VenvSelect<cr>', desc = '[S]earch Python [V]env' },
    },
    opts = {
      -- Your settings go here
    },
    ft = { 'python' },
  },
}
