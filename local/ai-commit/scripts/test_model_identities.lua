-- nvim --headless -u NONE -l local/ai-commit/scripts/test_model_identities.lua
vim.opt.rtp:append(vim.fn.getcwd() .. '/local/ai-commit')
local opts = require('ai-commit.config').values.attribution
local identity = require('ai-commit.attribution.models').identity
local preset = vim.fn.tempname()
opts.llama_cpp_presets = preset
assert(vim.fn.writefile({
  '[custom-preset]',
  'hf-repo = unsloth/Qwen3.8-27B-GGUF:Q4_K_M',
  '[other-preset]',
  'model = /tmp/models/google_gemma-4-26B-A4B-it-Q4_K_M.gguf',
}, preset) == 0)
local cases = {
  { 'llama-cpp', 'custom-preset', 'Qwen 3.8 27B', 'qwen-coder@alibabacloud.com' },
  { 'llama.cpp', 'other-preset', 'Gemma 4 26B A4B IT', 'noreply@google.com' },
  { 'llama-cpp', 'qwen38-27b', 'Qwen 3.8 27B', 'qwen-coder@alibabacloud.com' },
  { 'llama-cpp', 'bartowski/Qwen_Qwen3.5-9B-GGUF:Q4_K_M', 'Qwen 3.5 9B', 'qwen-coder@alibabacloud.com' },
  { 'llama-cpp', '/models/Qwen3.8-27B-Q4_K_M-00001-of-00002.gguf', 'Qwen 3.8 27B', 'qwen-coder@alibabacloud.com' },
  { 'ollama', 'qwen3.8:27b', 'Qwen 3.8 27B', 'qwen-coder@alibabacloud.com' },
  { 'ollama', 'llama3.3:70b', 'Llama 3.3 70B', 'noreply@meta.com' },
  { 'openrouter', 'qwen/qwen4-35b-a3b:free', 'Qwen 4 35B A3B', 'qwen-coder@alibabacloud.com' },
  { 'openrouter', 'mistralai/devstral-2', 'Devstral 2', 'vibe@mistral.ai' },
  { 'openrouter', 'z-ai/glm-5.3-flash', 'GLM 5.3 Flash', 'noreply@z.ai' },
  { 'openrouter', 'moonshotai/kimi-k2.5', 'Kimi K2.5', 'noreply@moonshot.ai' },
  { 'openrouter', 'x-ai/grok-4.5', 'Grok 4.5', 'noreply@x.ai' },
  { 'github-copilot', 'gemini-3.1-pro', 'Gemini 3.1 Pro', 'noreply@google.com' },
  { 'amazon-bedrock', 'us.anthropic.claude-sonnet-4-5-20250929-v1:0', 'Claude Sonnet 4.5', 'noreply@anthropic.com' },
  { 'amazon-bedrock', 'deepseek.v3.2', 'DeepSeek V3.2', 'noreply@deepseek.com' },
  { 'openai', 'gpt-6.3-astra', 'GPT-6.3 Astra', 'noreply@openai.com' },
  { 'openai-codex', 'future-family-7', 'Future Family 7', 'noreply@openai.com' },
  { 'llama-cpp', 'mystery-model' },
  { 'openrouter', 'openrouter/auto' },
  { 'llama-cpp', 'notqwen3.8' },
  { 'llama-cpp', 'qwen3.8\nInjected: text' },
}
for _, c in ipairs(cases) do
  local actual = identity(c[1], c[2])
  local expected = c[3] and c[3] .. ' <' .. c[4] .. '>'
  assert(actual == expected, c[2] .. ': expected ' .. tostring(expected) .. ', got ' .. tostring(actual))
end
opts.identities.qwen = { email = 'qwen@example.org' }
opts.identities['custom-preset'] = { name = 'Custom', email = 'custom@example.org' }
assert(identity('llama-cpp', 'custom-preset') == 'Custom <custom@example.org>')
assert(identity('ollama', 'qwen3.8:27b') == 'Qwen 3.8 27B <qwen@example.org>')
vim.fn.delete(preset)
print 'ai-commit model identities passed'
