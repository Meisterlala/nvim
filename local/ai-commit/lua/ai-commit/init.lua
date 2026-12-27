local config = require 'ai-commit.config'
local generator = require 'ai-commit.generator'
local log = require('ai-commit.log').get
local providers = require 'ai-commit.providers'
local state = require 'ai-commit.state'

local M = {}

---@param opts table|nil
function M.setup(opts)
  config.setup(opts)

  local logger = log()
  local ai = require 'ai-provider'
  ai.register(config.message_source_id, { group = 'AI Commit', name = 'Commit Message' })
  ai.register(config.summary_source_id, { group = 'AI Commit', name = 'Session Summary' })
  ai.register(config.refine_source_id, { group = 'AI Commit', name = 'Refinement' })

  state.ns_id = vim.api.nvim_create_namespace 'ai_commit_spinner'

  vim.api.nvim_create_autocmd('FileType', {
    pattern = 'gitcommit',
    group = vim.api.nvim_create_augroup('AICommitMessage', { clear = true }),
    callback = function(event)
      logger.debug 'gitcommit FileType autocmd triggered'
      vim.schedule(function()
        if vim.api.nvim_get_current_buf() == event.buf then
          generator.insert()
        end
      end)
    end,
  })

  vim.api.nvim_create_user_command('AICommit', function()
    generator.insert(true)
  end, {
    desc = 'Generate or revise the commit message with optional instructions',
  })

  vim.api.nvim_create_user_command('AICommitModel', providers.select_model, {
    desc = 'Select AI commit model',
  })

  vim.api.nvim_create_user_command('AICommitSummaryModel', providers.select_summary_model, {
    desc = 'Select AI commit summary model',
  })

  vim.api.nvim_create_user_command('AICommitRefinementModel', providers.select_refinement_model, {
    desc = 'Select AI commit refinement model',
  })
end

function M.insert()
  generator.insert()
end

function M.select_model()
  providers.select_model()
end

function M.select_refinement_model()
  providers.select_refinement_model()
end

return M
