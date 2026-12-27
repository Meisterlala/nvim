--- @type LazySpec
return {
  dir = vim.fn.stdpath 'config' .. '/local/ai-provider',
  name = 'ai-provider',
  cmd = { 'AIProvider' },
  opts = {
    ui = { layout = 'split' }, -- 'float', 'split' (bottom half), or 'tab'
    defaults = { targets = { { provider = 'ollama', model = 'gemma4:e2b' } } },
    -- Visible even before the gitcommit filetype loads.
    consumers = {
      ['ai-commit.message'] = { group = 'AI Commit', name = 'Commit Message', short = 'MSG' },
      ['ai-commit.summary'] = { group = 'AI Commit', name = 'Session Summary', short = 'SUM' },
      ['ai-commit.refine'] = { group = 'AI Commit', name = 'Refinement', short = 'REF' },
    },
    providers = {
      copilot = { default_model = 'copilot-utility-small', timeout = 30000 },
      ['llama-cpp'] = {
        endpoint = 'http://127.0.0.1:11435',
        default_model = 'auto',
        discovery_timeout = 3000,
        timeout = 180000,
      },
      ollama = {
        default_model = 'gemma4:e2b',
        context_size = 8192,
        timeout = 180000,
        keep_alive = '1h',
        presets = {
          ['gemma4:e2b'] = {
            ['32k'] = { context_size = 32768 },
            ['32k fast'] = { context_size = 32768, think = false },
            ['64k'] = { context_size = 65536 },
            ['64k fast'] = { context_size = 65536, think = false },
          },
          ['qwen3.5:4b'] = {
            ['64k'] = { context_size = 65536 },
            ['128k'] = { context_size = 131072 },
            ['128k fast'] = { context_size = 131072, think = false },
            ['256k fast'] = { context_size = 262144, think = false },
          },
        },
      },
    },
  },
  keys = {
    { '<leader>pp', '<cmd>AIProvider toggle<cr>', desc = 'Toggle AI Provider dashboard' },
    { '<leader>pl', '<cmd>AIProvider models<cr>', desc = 'AI Provider models' },
    { '<leader>ps', '<cmd>AIProvider consumers<cr>', desc = 'AI Provider consumers' },
    { '<leader>pd', '<cmd>AIProvider consumer default<cr>', desc = 'AI Provider defaults' },
    { '<leader>pc', '<cmd>AIProvider providers<cr>', desc = 'AI Provider status' },
    { '<leader>pa', '<cmd>AIProvider activity<cr>', desc = 'AI Provider activity' },
    { '<leader>pr', '<cmd>AIProvider refresh<cr>', desc = 'AI Provider refresh' },
  },
}
