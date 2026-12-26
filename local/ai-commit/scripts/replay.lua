-- nvim --headless -u NONE -l local/ai-commit/scripts/replay.lua REPO REV [REPO REV ...]
-- No network by default. AI_COMMIT_REPLAY_MODEL enables a local Ollama model only.
local root = vim.fn.getcwd()
local data = vim.fn.stdpath 'data'
for _, dir in ipairs { root .. '/local/ai-commit', root .. '/local/ai-provider', data .. '/lazy/plenary.nvim' } do
  vim.opt.rtp:append(dir)
end
local model = vim.env.AI_COMMIT_REPLAY_MODEL
local config = require 'ai-commit.config'
config.setup { context = { pi = false, claude = false, opencode = false }, log_level = 'debug' }
local pipeline = require 'ai-commit.pipeline'
local prompts = require 'ai-commit.prompts'
local checks = require 'ai-commit.heuristics'
local temp = vim.fn.tempname()
local provider = model and require 'ai-provider.providers.ollama'
vim.g.ollama_endpoint = 'http://127.0.0.1:11439'
local calls = 0
package.loaded['ai-provider'] = {
  get_source_selection = function()
    return { provider = 'ollama' }
  end,
  get_selected_model = function()
    return model or 'offline'
  end,
  get_provider_config = function()
    return { context_size = 16384, timeout = 90000 }
  end,
  chat = function(_, request)
    calls = calls + 1
    if not provider then
      request.callback(nil)
      return
    end
    request.model, request.context_size, request.think = model, 16384, false
    provider.chat(request)
  end,
}

local function git(dir, ...)
  local result = vim.system({ 'git', '-C', dir, ... }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

local function replay(path, rev)
  local repo = vim.fn.fnamemodify(path, ':p'):gsub('/$', '')
  local hash = git(repo, 'rev-parse', '--verify', '--end-of-options', rev .. '^{commit}')
  local parent = git(repo, 'rev-parse', hash .. '^')
  local objects = git(repo, 'rev-parse', '--path-format=absolute', '--git-path', 'objects')
  local dir = temp .. '/' .. hash .. '/' .. vim.fs.basename(repo)
  vim.fn.mkdir(dir, 'p')
  git(dir, 'init', '-q', '--template=', '--object-format=' .. git(repo, 'rev-parse', '--show-object-format'))
  vim.fn.writefile({ objects }, dir .. '/.git/objects/info/alternates')
  git(dir, 'update-ref', 'HEAD', parent)
  git(dir, 'read-tree', hash)
  local expected = git(repo, 'diff', '--name-only', '-z', '--find-renames', parent, hash)
  vim.api.nvim_set_current_dir(dir)
  local ctx, finished, message
  calls = 0
  pipeline.run({
    is_cancelled = function()
      return false
    end,
    status = function() end,
    on_context = function(value)
      ctx = value
    end,
  }, function(value)
    message, finished = value, true
  end)
  assert(
    vim.wait(195000, function()
      return finished
    end),
    'timeout'
  )
  vim.api.nvim_set_current_dir(root)
  assert(ctx and checks.validate(message).valid, 'invalid message')
  local names, hunks, symbols, omitted = {}, 0, 0, 0
  for _, file in ipairs(ctx.files) do
    names[#names + 1] = file.path
    if file.omit or file.note == 'content unavailable' then
      omitted = omitted + 1
    end
    for _, hunk in ipairs(file.hunks) do
      hunks, symbols = hunks + 1, symbols + #hunk.symbols
    end
  end
  assert(table.concat(names, '\0') .. '\0' == expected, 'inventory mismatch')
  local prompt = assert(prompts.commit(ctx, config.values.max_prompt_bytes))
  assert(#prompt <= config.values.max_prompt_bytes)
  assert(not prompt:find(git(repo, 'show', '-s', '--format=%s', hash), 1, true), 'target subject leaked into prompt')
  print(('%s %s files=%d omitted=%d hunks=%d symbols=%d bytes=%d calls=%d'):format(vim.fs.basename(repo), rev, #names, omitted, hunks, symbols, #prompt, calls))
  print('  actual: ' .. git(repo, 'show', '-s', '--format=%s', hash))
  print('  result: ' .. message:match '[^\n]+')
end
assert(#arg >= 2 and #arg % 2 == 0, 'expected REPO REV pairs')
for _, name in ipairs { 'GIT_DIR', 'GIT_INDEX_FILE', 'GIT_WORK_TREE', 'GIT_COMMON_DIR' } do
  vim.env[name] = nil
end
local ok, err = xpcall(function()
  for i = 1, #arg, 2 do
    replay(arg[i], arg[i + 1])
  end
end, debug.traceback)
vim.api.nvim_set_current_dir(root)
vim.fn.delete(temp, 'rf')
assert(ok, err)
