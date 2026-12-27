-- Run from the Neovim config root: nvim --headless -u NONE -l local/ai-commit/scripts/test_pipeline.lua
local root = vim.fn.getcwd()
vim.opt.rtp:append(root .. '/local/ai-commit')
vim.opt.rtp:append(vim.fn.stdpath 'data' .. '/lazy/plenary.nvim')
local repo = vim.fn.tempname()
vim.fn.mkdir(repo, 'p')
vim.env.GIT_INDEX_FILE, vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = nil, nil, nil
vim.api.nvim_set_current_dir(repo)
local function git(...)
  local out = vim.system({ 'git', ... }):wait()
  assert(out.code == 0, out.stderr)
  return out.stdout
end
local function save(path, lines)
  assert(vim.fn.writefile(lines, path) == 0)
end
local config = require 'ai-commit.config'
local checks = require 'ai-commit.heuristics'
local prompt = require 'ai-commit.prompts'
local pipeline = require 'ai-commit.pipeline'
local sessions = require 'ai-commit.session_context'
vim.opt.rtp:append(root .. '/local/ai-provider')
local fake = {}
local function setup_provider(timeout)
  require('ai-provider').setup {
    data_dir = repo .. '/.git/ai-test',
    legacy = repo .. '/.git/none',
    cache = { persist = false },
    defaults = { targets = { { provider = 'test', model = 'model' } } },
    routing = { timeout = timeout, recovery = false },
    providers = {
      test = {
        adapter = function()
          return {
            discover = function(_, done)
              done { model = { model = 'model', limits = { context = 8192 } } }
            end,
            execute = function(ctx, done)
              fake.chat(nil, {
                prompt = ctx.prompt,
                callback = done,
                is_cancelled = function()
                  return ctx.cancelled
                end,
              })
            end,
          }
        end,
      },
    },
  }
end
setup_provider(30000)
require('ai-commit').setup { context = { pi = false, claude = false, opencode = false }, log_level = 'debug' }
local function generate(chat)
  local done, result, context
  fake.chat = chat
  pipeline.run({
    is_cancelled = function()
      return false
    end,
    status = function() end,
    on_context = function(ctx)
      context = ctx
    end,
  }, function(msg)
    assert(not done, 'duplicate callback')
    done, result = true, msg
  end)
  assert(
    vim.wait(6000, function()
      return done
    end),
    'pipeline stalled'
  )
  return result, context
end
local function test()
  git('init', '-q')
  git('config', 'user.name', 'Test')
  git('config', 'user.email', 'test@example.invalid')
  assert(generate() == nil)
  save('session.lua', { 'local function validate(session)', '  -- one', '  -- two', '  -- three', '  -- four', '  return true', 'end' })
  save('old.txt', { 'rename' })
  save('removed.txt', { 'deleted' })
  git('add', '.')
  local initial = generate(function()
    error 'offline'
  end)
  assert(checks.validate(initial).valid, 'unborn branch fallback')
  git('-c', 'commit.gpgsign=false', 'commit', '-qm', 'feat(auth): accept sessions')
  git('mv', 'old.txt', 'new\tname.txt')
  git('rm', '-q', 'removed.txt')
  save('session.lua', { 'local function validate(session)', '  -- one', '  -- two', '  -- three', '  -- four', '  return not session.expired', 'end' })
  save('data.unknownextension', { 'password = "DO_NOT_SEND"', 'const ok = true' })
  save('.env', { 'DO_NOT_SEND' })
  save('app.min.js', { 'DO_NOT_SEND' })
  save('image.raw', { 'bin\nDO_NOT_SEND' })
  save('package-lock.json', { '{"packages":{"node_modules/example":{"version":"1.0"}}}' })
  git('add', '.')
  save('session.lua', { 'DO_NOT_SEND' })
  local prompts = {}
  local msg, ctx = generate(function(_, req)
    prompts[#prompts + 1] = req.prompt
    req.callback(#prompts == 1 and 'misc: update stuff' or '```text\nFix(auth): reject expired sessions.\n```')
    req.callback 'chore: ignore duplicate response'
  end)
  assert(msg == 'fix(auth): reject expired sessions', tostring(msg))
  assert(#prompts == 2)
  local rules = require 'ai-commit.rules'
  for _, text in ipairs(prompts) do
    assert(text:find(rules.commit_header, 1, true) == 1)
    assert(text:find('SPECIFICATION (condensed)', 1, true))
    assert(not text:find 'DO_NOT_SEND', 'leaked unstaged/sensitive/generated data')
    for _, expected in ipairs { 'session.expired', 'new\\tname.txt', 'old.txt', 'removed.txt', 'example: absent -> 1.0', 'binary', 'const ok' } do
      assert(text:find(expected, 1, true), expected .. ' missing')
    end
  end
  assert(ctx.style == '- feat(auth): accept sessions', 'expected a single deduplicated example')
  assert(prompts[1]:find(ctx.style, 1, true))
  assert(checks.normalize 'Fix: HTTP requests time out.' == 'fix: HTTP requests time out')
  assert(not checks.validate('feat(auth): accept sessions', ctx).valid)
  assert(not checks.validate('fix(auth): reject expired sessions\n\nRefs #999', ctx).valid)
  if vim.treesitter.language.add 'lua' then
    assert(prompts[1]:find('function validate(', 1, true), 'missing enclosing declaration')
  end
  local saved = require('ai-commit.context.symbols').enrich
  require('ai-commit.context.symbols').enrich = function()
    error 'missing parser'
  end
  local no_parser = generate(function(_, req)
    if req.prompt:find('session.expired', 1, true) then
      req.callback 'fix: reject expired sessions'
    else
      req.callback(nil)
    end
  end)
  assert(no_parser == 'fix: reject expired sessions')
  require('ai-commit.context.symbols').enrich = saved
  assert(prompts[2]:find(rules.refinement, 1, true))
  local ranked = sessions.rank(ctx, {
    { provider = 'pi', transcript = 'user message:\n```\nfix session expiration\n```', updated_at = 1 },
    { provider = 'claude', transcript = 'user message:\n```\npaint the wall\n```', updated_at = 2 },
  })
  assert(ranked and ranked.updated_at == 1)
  local tiny = prompt.commit(ctx, 10)
  assert(not tiny)
  local file = ctx.files[#ctx.files]
  local big = string.rep('+local x = 1\n', 1000)
  file.hunks = { { header = '@@ -1 +1 @@', full = big, compact = big, symbols = {} } }
  local limit = #rules.commit_header + 2500
  local limited, reduced = prompt.commit(ctx, limit)
  assert(limited and #limited <= limit and reduced)
  assert(limited:find(rules.commit_header, 1, true) == 1)
  for _, entry in ipairs(ctx.files) do
    assert(limited:find(vim.json.encode(entry.path), 1, true))
  end
  assert(checks.validate('release: publish version 2').valid)
  assert(checks.validate('feat(api)!: remove legacy endpoint').valid)
  assert(checks.validate('feat(api): replace legacy endpoint\n\nBREAKING-CHANGE: clients must use v2').valid)
  assert(checks.validate('fix: reject expired sessions\n\nRefs #123').valid)
  assert(not checks.validate('feat!: add a button', { files = { { status = 'A' } } }).valid)
  assert(not checks.validate('fix: fix bug').valid)
  assert(checks.validate('fix(api)!: remove legacy endpoint\n\nBREAKING CHANGE: clients must use v2').valid)
  local fallback = generate(function(_, req)
    req.callback 'not a commit'
  end)
  assert(fallback:match '^chore:' and checks.validate(fallback).valid)
  local offline = generate(function(_, req)
    req.callback(nil)
  end)
  assert(offline == fallback)
  setup_provider(10)
  local late
  local timed_out = generate(function(_, req)
    late = req
  end)
  assert(timed_out == fallback and late.is_cancelled())
  late.callback 'fix: stale response'
  setup_provider(30000)
  local kept = generate(function(_, req)
    req.callback('fix: reject expired sessions\n\n' .. string.rep('Unnecessary details.\n', 12))
  end)
  assert(kept == 'fix: reject expired sessions')
  local stale = generate(function(_, req)
    git('add', 'session.lua')
    req.callback 'fix: reject expired sessions'
  end)
  assert(stale == nil, 'stale result inserted')
  git('reset', '-q', 'HEAD', '--', '.')
  save('README.md', { 'new text' })
  git('add', 'README.md')
  assert(generate(function()
    error 'offline'
  end) == 'docs: add README.md')
  save('.gitattributes', { 'internal.txt ai-commit-ignore' })
  save('internal.txt', { 'PRIVATE CONTENT' })
  git('add', '.gitattributes', 'internal.txt')
  save('.gitattributes', {})
  local sent
  local _, excluded = generate(function(_, req)
    sent = req.prompt
    req.callback 'docs: describe authentication'
  end)
  assert(excluded.excluded == 1 and sent and not sent:find('PRIVATE CONTENT', 1, true))
  git('reset', '-q', 'HEAD', '--', '.')
  save('tray.rs', { '// Wait for the desktop panel before registering.', 'fn register() {}' })
  save('tray_test.rs', { 'fn test_register_late_panel() {}' })
  git('add', 'tray.rs', 'tray_test.rs')
  local _, evidence = generate(function(_, req)
    sent = req.prompt
    req.callback 'fix(tray): register after the panel starts'
  end)
  assert(evidence.clues:find('Wait for the desktop panel', 1, true))
  assert(evidence.clues:find('test register late panel', 1, true))
  assert(sent:find(evidence.clues, 1, true))
  assert(#evidence.primary == 1 and evidence.files[evidence.primary[1]].path == 'tray.rs')
  for _, path in ipairs { 'lib.rs', 'App.cs', 'worker.py', 'notes.txt' } do
    git('reset', '-q', 'HEAD', '--', '.')
    save(path, { 'staged example' })
    git('add', path)
    local received = false
    generate(function(_, req)
      received = req.prompt:find('staged example', 1, true) and req.prompt:find(path, 1, true)
      req.callback 'chore: add example'
    end)
    assert(received, path .. ' was not included')
  end
  git('reset', '-q', 'HEAD', '--', '.')
  git('add', 'README.md')
  local state = require 'ai-commit.state'
  local function buffer_test(edit)
    vim.cmd 'enew!'
    local buf = vim.api.nvim_get_current_buf()
    fake.chat = function(_, req)
      if edit then
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'my edits' })
      end
      req.callback 'docs: describe authentication'
    end
    vim.bo.filetype = 'gitcommit'
    require('ai-commit').insert()
    assert(vim.wait(5000, function()
      return not state.in_flight_buffers[buf]
    end))
    assert(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == (edit and 'my edits' or 'docs: describe authentication'))
  end
  buffer_test(true)
  buffer_test(false)
  local buf = vim.api.nvim_get_current_buf()
  local tail = { '', '# private comment', '# ------------------------ >8 ------------------------', 'diff --git a/private b/private', '+private patch' }
  local function contents()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  local function wait_for_result()
    assert(vim.wait(5000, function()
      return not state.in_flight_buffers[buf]
    end))
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, tail)
  require('ai-commit').insert()
  wait_for_result()
  local original = contents()
  assert(original[1] == 'docs: describe authentication' and vim.deep_equal(vim.list_slice(original, 2), tail))
  local answer, calls = nil, 0
  local input = vim.ui.input
  vim.ui.input = function(_, callback)
    callback(answer)
  end
  fake.chat = function(_, req)
    calls = calls + 1
    sent = req.prompt
    req.callback 'docs: explain login\n\nExplain when sessions expire.'
  end
  vim.cmd 'AICommit'
  assert(calls == 0 and vim.deep_equal(contents(), original), 'cancel changed draft')
  answer = 'focus on login'
  vim.cmd 'AICommit'
  wait_for_result()
  assert(sent:find(answer, 1, true) and sent:find(original[1], 1, true) and not sent:find('private', 1, true))
  assert(vim.deep_equal(vim.list_slice(contents(), 4), tail))
  local revised = contents()
  answer = ''
  fake.chat = function(_, req)
    sent = req.prompt
    req.callback(nil)
  end
  vim.cmd 'AICommit'
  wait_for_result()
  assert(sent:find('focus on login', 1, true) and sent:find('Explain when sessions expire.', 1, true))
  assert(vim.deep_equal(contents(), revised), 'fallback replaced existing draft')
  save('README.md', { 'different content' })
  git('add', 'README.md')
  fake.chat = function(_, req)
    sent = req.prompt
    req.callback 'docs: revise login guide'
  end
  vim.cmd 'AICommit'
  wait_for_result()
  assert(not sent:find('focus on login', 1, true) and sent:find('different content', 1, true))
  assert(contents()[1] == 'docs: revise login guide' and vim.deep_equal(vim.list_slice(contents(), 2), tail))
  local slow
  fake.chat = function(_, req)
    slow = req
  end
  vim.cmd 'AICommit'
  assert(vim.wait(5000, function()
    return slow ~= nil
  end))
  answer = 'emphasize login requirements'
  fake.chat = function(_, req)
    sent = req.prompt
    req.callback 'docs: explain login requirements'
  end
  vim.cmd 'AICommit'
  wait_for_result()
  slow.callback 'docs: stale result'
  assert(slow.is_cancelled() and sent:find(answer, 1, true))
  assert(contents()[1] == 'docs: explain login requirements')
  vim.cmd 'silent undo'
  assert(contents()[1] == 'docs: revise login guide', 'undo did not restore previous draft')
  vim.ui.input = input
  print 'ai-commit pipeline passed'
end
local ok, err = xpcall(test, debug.traceback)
vim.api.nvim_set_current_dir(root)
vim.fn.delete(repo, 'rf')
assert(ok, err)
