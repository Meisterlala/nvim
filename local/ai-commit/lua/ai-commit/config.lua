local M = {}

M.summary_source_id = 'ai-commit.summary'
M.message_source_id = 'ai-commit.message'
M.refine_source_id = 'ai-commit.refine'

M.values = {
  context = {
    opencode = true,
    claude = true,
    pi = true,
    recent_commits = true,
    staged_changes = true,
  },
  attribution = {
    enabled = true,
    lookback_hours = 24,
    min_contribution = 0.30,
    min_lines = 10,
    multiple_models = true,
    llama_cpp_presets = vim.fn.expand '~/.config/llama-cpp/models.ini',
    identities = {}, -- [model_id, family or provider] = { name = 'Display name', email = '...' }
  },
  max_tokens = 2048,
  instructions = '',
  max_blob_bytes = 512 * 1024,
  max_snapshot_bytes = 8 * 1024 * 1024,
  spinner_interval = 80,
  preview_lines = 5,
  preview_max_chars = 4000,
  max_prompt_bytes = 32000,
  prompt_context_ratio = 0.8,
  prompt_chars_per_token = 3,
  refinement = {
    enabled = true,
    max_iterations = 1,
  },
  model_highlight_group = 'Special',
  opencode_context = {
    db_path = vim.fn.expand '~/.local/share/opencode/opencode.db',
    recent_ms = 60 * 60 * 1000,
    recent_user_messages = 4,
    max_message_chars = 5000,
    max_transcript_chars = 30000,
  },
  claude_context = {
    projects_dir = vim.fn.expand '~/.claude/projects',
    recent_ms = 60 * 60 * 1000,
    recent_user_messages = 4,
    max_message_chars = 5000,
    max_transcript_chars = 30000,
  },
  pi_context = {
    sessions_dir = '',
    recent_ms = 60 * 60 * 1000,
    recent_user_messages = 4,
    max_message_chars = 5000,
    max_transcript_chars = 30000,
  },
  log_level = 'warn',
}

---@param opts table|nil
function M.setup(opts)
  if type(opts) == 'table' then
    M.values = vim.tbl_deep_extend('force', M.values, opts)
  end
end

return M
