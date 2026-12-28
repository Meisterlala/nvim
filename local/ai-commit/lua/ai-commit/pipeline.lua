local config = require 'ai-commit.config'
local context = require 'ai-commit.context'
local git = require 'ai-commit.context.git'
local sessions = require 'ai-commit.session_context'
local attribution = require 'ai-commit.attribution'
local providers = require 'ai-commit.providers'
local prompts = require 'ai-commit.prompts'
local checks = require 'ai-commit.heuristics'
local log = require('ai-commit.log').get
local M = {}

local function summarize(ctx, await, request)
  local session = sessions.collect(ctx, await)
  if not session or session.transcript == '' then
    return
  end
  ctx.user_refs = session.refs
  local summary = providers.complete(config.summary_source_id, function(bytes)
    return prompts.summary(ctx, session, bytes)
  end, session.label .. ': Summarizing session', await, request)
  if summary and #summary <= 1200 and not summary:match '^NONE' then
    ctx.intent = summary
  end
end

local function generate(ctx, await, request)
  local opts = config.values.refinement
  local attempts = opts.enabled and opts.max_iterations or 0
  local draft, failures, backup
  local seen = {}
  for iteration = 0, attempts do
    local source = iteration == 0 and config.message_source_id or config.refine_source_id
    local action = iteration == 0 and 'Generating commit message' or iteration .. '. Refinement'
    local response = providers.complete(source, function(bytes)
      local prompt, reduced = prompts.commit(ctx, bytes, draft, failures)
      ctx.diff_meta = { truncated = reduced }
      return prompt
    end, action, await, request)
    if not response or #response > 4096 then
      break
    end
    local normalized = attribution.finish(checks.normalize(response))
    local validation = checks.validate(normalized, ctx)
    log().debug(('Validation: iteration=%d valid=%s failures=%d warnings=%d'):format(iteration, validation.valid, #validation.failures, #validation.warnings))
    if validation.valid then
      return normalized
    end
    -- Give the model a chance to condense meaningful context before falling
    -- back to a bare subject. A migration or trailer must survive refinement.
    local subject = normalized:match '^([^\n]+)\n'
    local protected = normalized:match '\nBREAKING[ %-]CHANGE:' or normalized:match '\n[%w%-]+ #' or normalized:match '\n[%w%-]+: %S'
    if subject and not subject:match '!:' and not subject:match '^revert' and not protected and checks.validate(subject, ctx).valid then
      backup = subject
    end
    failures = validation.failures
    log().warn('Rejected draft: ' .. table.concat(failures, '; '))
    if seen[normalized] then
      log().debug 'Stopping refinement: repeated rejected draft'
      break
    end
    seen[normalized] = true
    draft = normalized
  end
  return backup
end

-- Each asynchronous boundary resumes at most once, even for synchronous
-- providers. Late replies after a timeout or closing the buffer are ignored.
function M.run(request, finish)
  local logger = log()
  local cwd = vim.fn.getcwd()
  local ctx = { cwd = cwd }
  local began = vim.uv.hrtime()
  local function report(stage, err)
    -- Keep source locations, never log error bodies that may include model input.
    local location = tostring(err):match '([^/\n]+%.lua:%d+):' or 'unknown location'
    logger.warn(stage .. ' failed at ' .. location)
  end
  local function await(label, timeout, start)
    local thread = coroutine.running()
    local started = vim.uv.hrtime()
    local settled, timer = false, nil
    local function done(value)
      if settled then
        return
      end
      settled = true
      vim.schedule(function()
        if timer and not timer:is_closing() then
          timer:close()
        end
        if request.is_cancelled() then
          return
        end
        logger.debug(('Stage %s: %.1fms result=%s'):format(label, (vim.uv.hrtime() - started) / 1e6, type(value)))
        local ok, err = coroutine.resume(thread, value)
        if not ok then
          report('Pipeline after ' .. label, err)
          -- Cannot safely insert a fallback after losing the snapshot check.
          finish(nil)
        end
      end)
    end
    -- The provider owns its entire fallback deadline and cancellation.
    timer = timeout
      and vim.defer_fn(function()
        if not settled and not request.is_cancelled() then
          logger.warn('Timed out: ' .. label)
        end
        done(nil)
      end, timeout)
    local ok, err = pcall(start, done)
    if not ok then
      report('Starting ' .. label, err)
      done(nil)
    end
    return coroutine.yield()
  end
  local function run(args, input)
    local result = await('git ' .. args[1], 6000, function(done)
      vim.system(vim.list_extend({ 'git' }, args), { cwd = cwd, stdin = input, timeout = 5000 }, done)
    end)
    if not result or result.code ~= 0 then
      logger.debug('Git unavailable: ' .. args[1])
      return nil
    end
    return result.stdout
  end
  coroutine.wrap(function()
    local cache = request.cache or {}
    local evidence = context.collect(ctx, run, await, request.status, cache.evidence)
    if not evidence then
      local excluded = not request.previous and ctx.excluded and ctx.excluded > 0 and git.snapshot(run) == ctx.snapshot
      finish(excluded and 'chore: update excluded files' or nil)
      return
    end
    logger.debug(('Staged analysis: %.1fms'):format((vim.uv.hrtime() - began) / 1e6))
    if evidence ~= cache.evidence then
      cache.feedback = nil
      if evidence.excluded == 0 then
        local summarized, err = pcall(summarize, evidence, await, request)
        if not summarized then
          report('Session summary', err)
        end
      end
      cache.evidence = evidence
    end
    -- Keep per-attempt state out of the reusable staged evidence.
    ctx = vim.tbl_extend('force', {}, evidence)
    if request.feedback and request.feedback ~= '' then
      cache.feedback = cache.feedback and (cache.feedback .. '\n' .. request.feedback) or request.feedback
      cache.feedback = vim.fn.strcharpart(cache.feedback, math.max(0, vim.fn.strchars(cache.feedback) - 1500))
    end
    ctx.previous = request.previous and attribution.finish(request.previous)
    ctx.feedback = cache.feedback
    if request.on_context then
      request.on_context(ctx)
    end
    local ok, message = pcall(generate, ctx, await, request)
    if not ok then
      report('Generation', message)
    end
    if not ok or not message then
      if request.previous then
        finish(nil)
        return
      end
      logger.warn 'Using local Conventional Commit fallback'
      ctx.fallback = true
      message = context.fallback(ctx)
    end
    if git.snapshot(run) ~= ctx.snapshot then
      logger.warn 'Index changed or unreadable during generation; discarding stale message'
      finish(nil)
      return
    end
    logger.info(('Generation complete: %.1fms requests=%d'):format((vim.uv.hrtime() - began) / 1e6, request.calls or 0))
    local final = attribution.finish(message, request.previous, ctx.authors, cache.auto_authors)
    cache.auto_authors = ctx.authors
    finish(final)
  end)()
end

return M
