-- https://github.com/joeveiga/ng.nvim
-- Angular JS support

--- @type LazySpec | LazySpec[]
return {
  {
    'joeveiga/ng.nvim',
    lazy = true,
    init = function()
      -- Detect the first template even before ng.nvim is loaded.
      vim.filetype.add {
        pattern = {
          ['.*%.component%.html'] = 'htmlangular',
        },
      }

      vim.api.nvim_create_autocmd('FileType', {
        pattern = { 'typescript', 'html', 'htmlangular' },
        callback = function(event)
          local angular = event.match == 'htmlangular' or vim.fs.root(event.buf, 'angular.json')
          if not angular and event.match == 'typescript' then
            for _, line in ipairs(vim.api.nvim_buf_get_lines(event.buf, 0, 100, false)) do
              if line:find '["\']@angular/' then
                angular = true
                break
              end
            end
          end
          if angular then
            vim.api.nvim_del_autocmd(event.id)
            require('lazy').load { plugins = { 'ng.nvim' } }
          end
        end,
      })
    end,
    config = function()
      local ng = require 'ng'

      -- Ensure the Angular parser is installed
      local ok, ts = pcall(require, 'nvim-treesitter')
      if ok and not vim.list_contains(ts.get_installed 'parsers', 'angular') then
        ts.install({ 'angular' }):await(function(err)
          if err then
            vim.notify('Angular parser installation failed: ' .. tostring(err), vim.log.levels.ERROR)
          end
        end)
      end

      -- Key mappings for Angular navigation
      vim.keymap.set('n', '<leader>dt', ng.goto_template_for_component, {
        noremap = true,
        silent = true,
        desc = 'Go to template for component',
      })
      vim.keymap.set('n', '<leader>dc', ng.goto_component_with_template_file, {
        noremap = true,
        silent = true,
        desc = 'Go to component with template file',
      })
      vim.keymap.set('n', '<leader>dT', ng.get_template_tcb, {
        noremap = true,
        silent = true,
        desc = 'Get template TCB',
      })
    end,
  },
}
