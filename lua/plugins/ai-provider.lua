--- @type LazySpec
return {
  dir = vim.fn.stdpath 'config' .. '/local/ai-provider',
  name = 'ai-provider',
  event = 'VeryLazy',
  cmd = { 'AIProvider' },
  dependencies = { 'nvim-lua/plenary.nvim' },
  opts = {
    default_provider = 'ollama',
    providers = {
      copilot = {
        default_model = 'copilot-utility-small',
      },
      ['llama-cpp'] = {
        -- llama-swap or llama-server. LLAMA_CPP_ENDPOINT and LLAMA_CPP_API_KEY override these settings.
        endpoint = 'http://127.0.0.1:11435',
        -- api_key = '...', -- prefer the environment for secrets
        default_model = 'auto', -- first discovered chat candidate unless you pick a model
        discovery_timeout = 3000,
        timeout = 180000,
      },
      ollama = {
        default_model = 'gemma4:e2b',
        context_size = 1024 * 8,
        timeout = 180000,
        keep_alive = '1h',
        models = {
          ['gemma4:e2b 32k'] = {
            model = 'gemma4:e2b',
            context_size = 1024 * 32,
          },
          ['gemma4:e2b 32k fast'] = {
            model = 'gemma4:e2b',
            context_size = 1024 * 32,
            think = false,
          },
          ['gemma4:e2b 64k'] = {
            model = 'gemma4:e2b',
            context_size = 1024 * 64,
          },
          ['gemma4:e2b 64k fast'] = {
            model = 'gemma4:e2b',
            context_size = 1024 * 64,
            think = false,
          },
          ['qwen3.5:4b 64k'] = {
            model = 'qwen3.5:4b',
            context_size = 1024 * 64,
          },
          ['qwen3.5:4b 128k'] = {
            model = 'qwen3.5:4b',
            context_size = 1024 * 128,
          },
          ['qwen3.5:4b 128k fast'] = {
            model = 'qwen3.5:4b',
            context_size = 1024 * 128,
            think = false,
          },
          ['qwen3.5:4b 256k fast'] = {
            model = 'qwen3.5:4b',
            context_size = 1024 * 256,
            think = false,
          },
        },
      },
    },
  },
  keys = {
    {
      '<leader>pd',
      function()
        require('ai-provider').select_model()
      end,
      desc = 'AI [P]rovider [D]efault Model',
    },
    {
      '<leader>ps',
      function()
        require('ai-provider').select_source_model()
      end,
      desc = 'AI [P]rovider Set [S]pecific Consumer Model',
    },
    {
      '<leader>pc',
      '<cmd>AIProvider ollama check<cr>',
      desc = 'AI [P]rovider [C]heck Ollama',
    },
    {
      '<leader>pl',
      '<cmd>AIProvider models<cr>',
      desc = 'AI [P]rovider [L]ist Models',
    },
  },
  config = function(_, opts)
    require('ai-provider').setup(opts)
  end,
}
