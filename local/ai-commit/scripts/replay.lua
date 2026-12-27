-- nvim --headless -u NONE -l local/ai-commit/scripts/replay.lua REPO REV [REPO REV ...]
-- Offline by default. AI_COMMIT_REPLAY_MODEL selects local Ollama unless explicitly
-- set to copilot:gpt-5.4-nano, which sends filtered staged evidence to Copilot.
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
local backend = model == 'copilot:gpt-5.4-nano' and 'copilot' or 'ollama'
if backend == 'copilot' then
  model = 'gpt-5.4-nano'
end
local used, failed, calls
-- Keep real preferences, routing and all non-selected providers out of replay.
local ai = require 'ai-provider'
if model then
  ai.setup {
    data_dir = temp .. '/data',
    cache_dir = temp .. '/cache',
    legacy = temp .. '/unused',
    defaults = { targets = { { provider = backend, model = model } } },
    routing = { fallback = false, timeout = 90000 },
    providers = { [backend] = backend == 'ollama' and { endpoint = 'http://127.0.0.1:11439' } or {} },
  }
end
local request = ai.request
function ai.request(req)
  if not model then
    req.prepare { input_bytes = config.values.max_prompt_bytes }
    return req.on_complete { ok = false, error = { kind = 'offline' } }
  end
  calls = calls + 1
  local complete = req.on_complete
  req.on_complete = function(result)
    used = result.meta and result.meta.model or model
    if not result.ok then
      failed = result.error.kind
    end
    complete(result)
  end
  return request(req)
end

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
  calls, used, failed = 0, nil, false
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
  local original = git(repo, 'show', '-s', '--format=%B', hash)
  -- A real title can occur in an earlier commit or in changed code. Verify
  -- the source of every example against the parent, not a substring match.
  assert(git(dir, 'rev-parse', 'HEAD') == parent, 'history must stop at the parent')
  for title in (ctx.style or ''):gmatch '%- ([^\n]+)' do
    local found = git(repo, 'log', '-1', '--no-merges', '--fixed-strings', '--grep=' .. title, '--format=%s', parent)
    assert(found == title, 'style example not found in parent history: ' .. title)
  end
  print(('%s %s files=%d omitted=%d hunks=%d symbols=%d bytes=%d calls=%d'):format(vim.fs.basename(repo), rev, #names, omitted, hunks, symbols, #prompt, calls))
  print('  original:\n    ' .. original:gsub('\n', '\n    '))
  print(('  result (%s):\n    %s'):format(ctx.fallback and 'local fallback' or used or 'offline', message:gsub('\n', '\n    ')))
  assert(not failed, 'model request failed: ' .. tostring(failed))
  assert(not model or calls > 0, 'model was never called')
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
