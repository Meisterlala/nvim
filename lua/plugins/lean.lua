--- @type LazySpec
return {
  'Julian/lean.nvim',
  event = { 'BufReadPre *.lean', 'BufNewFile *.lean' },
  init = function()
    local mappings = {
      lean = {
        ['<leader>ci'] = { '<cmd>LeanInfoviewToggle<cr>', 'Toggle infoview' },
        ['<leader>cj'] = { '<cmd>LeanGotoInfoview<cr>', 'Jump to infoview' },
        ['<leader>cR'] = { '<cmd>LeanRestartFile<cr>', 'Restart current file' },
        ['<leader>cg'] = { '<cmd>LeanGoal<cr>', 'Show goal' },
        ['<leader>cG'] = { '<cmd>LeanTermGoal<cr>', 'Show term goal' },
        ['<leader>cd'] = { '<cmd>LeanLineDiagnostics<cr>', 'Show line diagnostics' },
        ['<leader>cs'] = { '<cmd>LeanInfoviewAcceptSuggestion<cr>', 'Accept first suggestion' },
      },
      leaninfo = {
        ['<leader>ci'] = { '<cmd>LeanInfoviewToggle<cr>', 'Toggle infoview' },
        ['<leader>cg'] = { '<Plug>(LeanInfoviewGoToGoal)', 'Jump to first goal' },
        ['<leader>cs'] = { '<Plug>(LeanInfoviewAcceptSuggestion)', 'Accept first suggestion' },
      },
    }

    vim.api.nvim_create_autocmd('FileType', {
      group = vim.api.nvim_create_augroup('LeanKeymaps', { clear = true }),
      callback = function(event)
        local buf = event.buf
        local ft = vim.bo[buf].filetype
        local previous = vim.b[buf].lean_keymaps_ft
        -- Global syntax is off, but Infoview needs its syntax file to define its highlight groups.
        if ft == 'leaninfo' then
          vim.api.nvim_buf_call(buf, function()
            vim.cmd 'runtime! syntax/leaninfo.lua'
          end)
        elseif previous == 'leaninfo' and vim.b[buf].current_syntax == 'leaninfo' then
          vim.api.nvim_buf_call(buf, function()
            vim.cmd.syntax 'clear'
            vim.b.current_syntax = nil
          end)
        end
        if previous == ft then
          return
        end
        if previous then
          for key in pairs(mappings[previous]) do
            pcall(vim.keymap.del, 'n', key, { buffer = buf })
          end
        end
        local current = mappings[ft]
        if current then
          for key, mapping in pairs(current) do
            vim.keymap.set('n', key, mapping[1], { buffer = buf, desc = 'Lean: ' .. mapping[2] })
          end
        end
        vim.b[buf].lean_keymaps_ft = current and ft or nil
      end,
    })
  end,
}
