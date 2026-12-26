local config = require 'ai-commit.config'
local context = require 'ai-commit.context'
local git = require 'ai-commit.context.git'
local sessions = require 'ai-commit.session_context'
local providers = require 'ai-commit.providers'
local prompts = require 'ai-commit.prompts'
local checks = require 'ai-commit.heuristics'
local log = require('ai-commit.log').get
local M = {}

local function summarize(ctx, await, request)
  local session = sessions.collect(ctx, await)
  if not session then
    return
  end
  local target = providers.resolve(config.summary_source_id)
  if not target then
    return
  end
  local prompt = prompts.summary(ctx, session, providers.budget(target, await, request))
  if not prompt then
    return
  end
  local summary = providers.complete(target, prompt, session.label .. ': Summarizing session', await, request)
  if summary and #summary <= 2400 and not summary:match '^NONE' then
    ctx.intent = summary
  end
end

local function generate(ctx, await, request)
  local opts = config.values.refinement
  local attempts = opts.enabled and opts.max_iterations or 0
  local draft, failures
  for iteration = 0, attempts do
    local source = iteration == 0 and config.message_source_id or config.refine_source_id
    local target = providers.resolve(source)
    if not target then
      break
    end
    local prompt, reduced = prompts.commit(ctx, providers.budget(target, await, request), draft, failures)
    if not prompt then
      break
    end
    ctx.diff_meta = { truncated = reduced }
    local action = iteration == 0 and 'Generating commit message' or iteration .. '. Refinement'
    local response = providers.complete(target, prompt, action, await, request)
    if not response or #response > 4096 then
      break
    end
    local normalized = checks.normalize(response)
    local validation = checks.validate(normalized, ctx)
    log().debug(('Validation: iteration=%d valid=%s failures=%d warnings=%d'):format(iteration, validation.valid, #validation.failures, #validation.warnings))
    if validation.valid then
      return normalized
    end
    -- Keep a good subject instead of asking the model to rewrite a verbose
    -- body. Never silently discard breaking-change information or trailers.
    local subject = normalized:match '^([^\n]+)\n'
    local protected = normalized:match '\nBREAKING[ %-]CHANGE:' or normalized:match '\n[%w%-]+ #' or normalized:match '\n[%w%-]+: %S'
    if subject and not subject:match '!:' and not subject:match '^revert' and not protected and checks.validate(subject, ctx).valid then
      log().info 'Kept valid subject without invalid body'
      return subject
    end
    failures = validation.failures
    log().warn('Rejected draft: ' .. table.concat(failures, '; '))
    if draft == normalized then
      break
    end
    draft = normalized
  end
end

-- Each asynchronous boundary resumes at most once, even for synchronous
-- providers. Late replies after a timeout or closing the buffer are ignored.
function M.run(request, finish)
  local logger = log()
  local cwd = vim.fn.getcwd()
  local ctx = { cwd = cwd }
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
          finish(context.fallback(ctx))
        end
      end)
    end
    timer = vim.defer_fn(function()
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
    if not context.collect(ctx, run, await, request.status) then
      finish(ctx.excluded and ctx.excluded > 0 and 'chore: update excluded files' or nil)
      return
    end
    if request.on_context then
      request.on_context(ctx)
    end
    local summarized, err = true, nil
    if ctx.excluded == 0 then
      summarized, err = pcall(summarize, ctx, await, request)
    end
    if not summarized then
      report('Session summary', err)
    end
    local ok, message = pcall(generate, ctx, await, request)
    if not ok then
      report('Generation', message)
    end
    if not ok or not message then
      logger.warn 'Using local Conventional Commit fallback'
      message = context.fallback(ctx)
    end
    if git.snapshot(run) ~= ctx.snapshot then
      logger.warn 'Index changed or unreadable during generation; discarding stale message'
      finish(nil)
      return
    end
    finish(message)
  end)()
end

return M
