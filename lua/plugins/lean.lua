local keymaps = {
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

local function set_infoview_conceal(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local opts = vim.wo[win][0]
    opts.conceallevel = 2
    opts.concealcursor = 'nvic'
  end
end

local function setup_infoview(buf)
  vim.api.nvim_buf_call(buf, function()
    -- Global syntax is off; load Lean's own Infoview highlights explicitly.
    vim.cmd 'runtime! syntax/leaninfo.lua'
    -- Render a text dagger without changing the underlying name or terminal fonts.
    vim.cmd.syntax [[match LeanInfoTextDagger /✝/ conceal cchar=† containedin=ALL]]
  end)
  set_infoview_conceal(buf)
end

local function reset_infoview(buf)
  if vim.b[buf].current_syntax == 'leaninfo' then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd.syntax 'clear'
      vim.b.current_syntax = nil
    end)
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(win, function()
      vim.cmd 'setlocal conceallevel< concealcursor<'
    end)
  end
end

local function configure_buffer(buf)
  local ft = vim.bo[buf].filetype
  local previous = vim.b[buf].lean_configured_ft
  if previous == ft then
    return
  end

  -- A buffer can change filetype without being unloaded.
  for key in pairs(keymaps[previous] or {}) do
    pcall(vim.keymap.del, 'n', key, { buffer = buf })
  end
  if previous == 'leaninfo' then
    reset_infoview(buf)
  end

  local maps = keymaps[ft]
  vim.b[buf].lean_configured_ft = maps and ft or nil
  if not maps then
    return
  end

  for key, mapping in pairs(maps) do
    local rhs, desc = unpack(mapping)
    vim.keymap.set('n', key, rhs, { buffer = buf, desc = 'Lean: ' .. desc })
  end
  if ft == 'leaninfo' then
    setup_infoview(buf)
  end
end

--- @type LazySpec
return {
  'Julian/lean.nvim',
  event = { 'BufReadPre *.lean', 'BufNewFile *.lean' },
  init = function()
    local lean_fmt = require 'lean_fmt'
    lean_fmt.setup_commands()
    local group = vim.api.nvim_create_augroup('LeanBuffers', { clear = true })
    vim.api.nvim_create_autocmd('FileType', {
      group = group,
      desc = 'Configure Lean and Infoview buffers',
      callback = function(event)
        configure_buffer(event.buf)
        if vim.bo[event.buf].filetype == 'lean' then
          lean_fmt.prepare(event.buf)
        end
      end,
    })
    vim.api.nvim_create_autocmd('BufWinEnter', {
      group = group,
      desc = 'Apply Infoview conceal options when shown in another window',
      callback = function(event)
        if vim.bo[event.buf].filetype == 'leaninfo' then
          set_infoview_conceal(event.buf)
        end
      end,
    })
  end,
}
