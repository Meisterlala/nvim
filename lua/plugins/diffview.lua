--- @type LazySpec | LazySpec[]
return {
  'sindrets/diffview.nvim',
  cmd = { 'DiffviewOpen', 'DiffviewFileHistory' },
  keys = {
    {
      '<leader>r',
      function()
        if require('diffview.lib').get_current_view() then
          vim.cmd.DiffviewClose()
        else
          vim.cmd.DiffviewOpen()
        end
      end,
      desc = 'Toggle Git [R]eview',
    },
  },
  config = function()
    -- Diffview calls if_nil in a fast Git callback. Trigger Neovim's one-time
    -- deprecation notice here instead, where nvim_echo is allowed.
    if vim.fn.has 'nvim-0.14' == 1 and vim.F.if_nil then
      vim.cmd 'silent lua vim.F.if_nil(nil, false)'
    end
    local toggle = { 'n', 'ß', require('diffview.actions').toggle_files, { desc = 'Toggle Diffview files' } }
    require('diffview').setup {
      enhanced_diff_hl = true,
      keymaps = {
        view = { toggle },
        file_panel = { toggle },
        file_history_panel = { toggle },
      },
    }
  end,
}
