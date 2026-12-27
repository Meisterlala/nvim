local config = require 'ai-commit.config'
local git = require 'ai-commit.context.git'
local filter = require 'ai-commit.context.filter'
local diff = require 'ai-commit.context.diff'
local log = require('ai-commit.log').get
local analysis = require 'ai-commit.context.analysis'
local M = { fallback = analysis.fallback }

function M.collect(ctx, run, await, status, cached)
  local opts = config.values
  status 'Reading staged snapshot'
  ctx.snapshot = git.snapshot(run)
  if not ctx.snapshot or ctx.snapshot == '' then
    log().info 'No staged snapshot; leaving commit buffer alone'
    return false
  end
  local inventory = git.parse(ctx.snapshot)
  ctx.files = git.exclude(run, inventory)
  ctx.excluded = #inventory - #ctx.files
  log().debug(('Inventory: files=%d excluded=%d'):format(#inventory, ctx.excluded))
  if #ctx.files == 0 then
    return false
  end
  -- Always recheck the index and attributes, including local attribute overrides.
  if cached and cached.cwd == ctx.cwd and cached.snapshot == ctx.snapshot and #cached.files == #ctx.files then
    local same = true
    for i, file in ipairs(ctx.files) do
      if file.path ~= cached.files[i].path then
        same = false
        break
      end
    end
    if same then
      return cached
    end
  end
  for _, file in ipairs(ctx.files) do
    filter.classify(file)
  end
  log().info(('Collected %d staged files'):format(#ctx.files))
  git.metadata(await, ctx, opts.context.recent_commits)
  ctx.instructions = type(opts.instructions) == 'table' and (opts.instructions[ctx.repository] or '') or opts.instructions
  if not opts.context.staged_changes then
    analysis.analyze(ctx)
    return ctx
  end
  status 'Analyzing staged changes'
  local blobs = git.blobs(run, ctx.files, opts)
  local start = vim.uv.hrtime()
  for i, file in ipairs(ctx.files) do
    if not pcall(diff.process, file, blobs) then
      file.hunks = {}
      file.note = 'content unavailable'
      log().warn(('File %d: processing failed; keeping inventory'):format(i))
    end
    log().debug(
      ('File %d: %s %s +%d -%d hunks=%d omitted=%s'):format(i, file.status, file.category, file.added, file.removed, #file.hunks, tostring(file.omit == true))
    )
    if vim.uv.hrtime() - start > 12000000 then
      await('yield', 1000, function(done)
        done(true)
      end)
      start = vim.uv.hrtime()
    end
  end
  analysis.analyze(ctx)
  return ctx
end

return M
