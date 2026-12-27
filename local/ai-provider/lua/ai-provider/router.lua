local http = require 'ai-provider.http'
local catalog = require 'ai-provider.catalog'
local key = require('ai-provider.storage').key
local M = {}
local function now()
  return vim.uv.hrtime() / 1e6
end
local cooldown = {
  network = 10000,
  server = 15000,
  timeout = 30000,
  rate = 60000,
  quota = 60000,
  auth = 30000,
  restricted = 60000,
  missing = 15000,
  interrupted = 10000,
  empty = 10000,
}
local endpoint = { network = true, server = true, auth = true }

-- A quota on a metered model must not disable the free tier. Unknown
-- billing is scoped to the individual model, never to all unknown models.
local function scope(t, m, kind)
  if endpoint[kind] then
    return t.provider
  end
  if kind == 'quota' and m and m.billing ~= 'unknown' then
    return t.provider .. ':billing:' .. m.billing
  end
  return key(t)
end

local function acquire(s, ctx, id)
  local h = s.health[id]
  if not ctx.recovery or not h or h.owner == ctx then
    return true
  end
  if h.owner or h.until_ms > now() then
    return false
  end
  h.owner = ctx
  ctx.probes[id] = h
  return true
end

local function release(s, ctx, success)
  for id, h in pairs(ctx.probes) do
    h.owner = nil
    if success and s.health[id] == h then
      s.health[id] = nil
    end
  end
end

local function record(s, ctx, err)
  local kind = err.kind
  if not cooldown[kind] or not ctx.recovery then
    return
  end
  local id = scope(ctx.target, ctx.model, kind)
  local count = ((s.health[id] or {}).count or 0) + 1
  local ms = err.retry or math.min(s.opts.routing.max_cooldown, cooldown[kind] * 2 ^ math.min(count - 1, 8))
  ctx.attempt.cooldown = ms
  s.health[id] = { kind = kind, count = count, until_ms = now() + ms }
end

function M.budget(m, req)
  local limits = m.limits
  local output = math.min(req.max_output_tokens or 1024, limits.output or math.huge)
  local remaining = m.window and m.window - output or math.huge
  local input = math.min(remaining, limits.input or math.huge)
  if input == math.huge then
    input = 8192
  end
  input = math.floor((input - 64) * (req.context_ratio or 0.8))
  return {
    input_tokens = input,
    input_bytes = math.min(req.max_input_bytes or math.huge, math.floor(input * (req.chars_per_token or 3))),
    output_tokens = output,
  }
end

function M.request(s, req)
  assert(type(req.consumer) == 'string' and type(req.on_complete) == 'function', 'Expected consumer and on_complete')
  local list = s.store.get(req.consumer)
  local policy = vim.tbl_extend('force', s.opts.routing, list)
  local started = now()
  local deadline = started + policy.timeout
  local activity = { consumer = req.consumer, time = os.date '%H:%M:%S', attempts = {} }
  local handle, active, finished, index = {}, nil, false, 0
  local max = math.min(#list.targets, policy.fallback == false and 1 or policy.max_attempts or math.huge)
  local advance
  local function stop(ctx, err, meta)
    active = nil
    if ctx.timer and not ctx.timer:is_closing() then
      ctx.timer:close()
    end
    http.cancel(ctx)
    release(s, ctx, not err)
    local a = ctx.attempt
    a.ms = now() - ctx.start
    a.error = err
    a.meta = meta
  end
  local function finish(text, err, meta)
    if finished then
      return
    end
    finished = true
    if active then
      stop(active, err)
    end
    activity.ms = now() - started
    activity.error = err
    table.insert(s.activity, 1, activity)
    if #s.activity > 100 then
      table.remove(s.activity)
    end
    s.changed()
    req.on_complete { ok = not err, text = text, error = err, meta = meta, attempts = activity.attempts }
  end
  function handle:cancel()
    finish(nil, { kind = 'cancelled' })
  end
  local function notify(fn, event)
    if fn and not finished and not pcall(fn, event) then
      finish(nil, { kind = 'consumer' })
    end
  end
  advance = function(last, retry)
    if finished then
      return
    end
    if now() >= deadline then
      return finish(nil, { kind = 'deadline' })
    end
    if not retry then
      index = index + 1
    end
    if index > max then
      return finish(nil, last or { kind = 'no_targets' })
    end
    local t = list.targets[index]
    local p = s.providers[t.provider]
    local a = { provider = t.provider, model = t.model, preset = t.preset, position = index }
    table.insert(activity.attempts, a)
    local ctx = { start = now(), target = t, attempt = a, probes = {}, recovery = policy.recovery ~= false, connect = policy.connect }
    active = ctx
    local function result(text, err, meta)
      if active ~= ctx then
        return
      end
      if now() >= deadline then
        return finish(nil, { kind = 'deadline' })
      end
      if not err and (type(text) ~= 'string' or not text:find '%S') then
        err = { kind = 'empty' }
      end
      stop(ctx, err, meta)
      if not err then
        return finish(text, nil, meta)
      end
      if err.kind == 'invalid_request' or err.kind == 'cancelled' then
        return finish(nil, err)
      end
      local renew = err.kind == 'auth' and not retry and p and p.adapter.invalidate and ctx.model
      if renew then
        p.adapter.invalidate()
      else
        if p and err.kind == 'missing' then
          p.updated = nil
        end
        record(s, ctx, err)
      end
      vim.schedule(function()
        advance(err.kind == 'cooldown' and last or err, renew)
      end)
    end
    if not p then
      return result(nil, { kind = 'disabled' })
    end
    if not acquire(s, ctx, t.provider) or not acquire(s, ctx, key(t)) then
      return result(nil, { kind = 'cooldown' })
    end
    -- Keep a portion of the deadline for later targets, without forcing a
    -- cold local model to share equally with fast remote models.
    local remaining = deadline - ctx.start
    local reserve = math.min(remaining * 0.5, (max - index) * policy.reserve)
    local limit = math.min(deadline - reserve, ctx.start + (p.cfg.timeout or policy.timeout))
    local idle_at = ctx.start + (policy.first or p.cfg.first or (t.provider == 'copilot' and 15000 or 60000))
    ctx.timer = assert(vim.uv.new_timer())
    local function arm()
      if active ~= ctx then
        return
      end
      local delay = math.min(limit, idle_at) - now()
      if delay <= 0 then
        return result(nil, { kind = 'timeout' })
      end
      ctx.timer:start(math.ceil(delay), 0, vim.schedule_wrap(arm))
    end
    arm()
    if active ~= ctx then
      return
    end
    local phase, progressed
    local function status(name)
      if phase == name then
        return
      end
      phase = name
      notify(req.on_status, { phase = name, model = t.model, provider = t.provider })
    end
    local chunks, queued = {}, false
    local function flush()
      if active ~= ctx or #chunks == 0 then
        return
      end
      local text = table.concat(chunks)
      queued, chunks = false, {}
      notify(req.on_stream, { type = 'delta', text = text })
    end
    ctx.progress = function(name, chunk)
      if active ~= ctx then
        return
      end
      idle_at = now() + (policy.idle or p.cfg.idle or 20000)
      -- The idle limit may be shorter than the initial cold-start allowance.
      -- Subsequent chunks only push it out, so the existing timer can rearm itself.
      if not progressed then
        progressed = true
        arm()
      end
      status(name)
      if not chunk then
        return
      end
      a.first_ms = a.first_ms or now() - ctx.start
      if ctx.stream and req.on_stream then
        table.insert(chunks, chunk)
        if not queued then
          queued = true
          vim.defer_fn(flush, 33)
        end
      end
    end
    local function execute(m, err)
      if active ~= ctx then
        return
      end
      if not m then
        return result(nil, err or { kind = 'missing' })
      end
      ctx.model = m
      a.billing = m.billing
      if not acquire(s, ctx, scope(t, m, 'quota')) then
        return result(nil, { kind = 'cooldown' })
      end
      if m.reason then
        return result(nil, { kind = 'unsupported' })
      end
      for cap, needed in pairs(req.requirements or {}) do
        if needed and m.capabilities[cap] ~= true and not (cap == 'chat' and m.capabilities.chat == nil) then
          return result(nil, { kind = 'unsupported' })
        end
      end
      if m.timeout then
        limit = math.min(deadline - reserve, ctx.start + m.timeout)
      end
      local budget = M.budget(m, req)
      if budget.input_bytes < 1 then
        return result(nil, { kind = 'context' })
      end
      local prepared = req
      if req.prepare then
        local ok, value = pcall(req.prepare, budget)
        if not ok then
          return result(nil, { kind = 'invalid_request' })
        end
        if not value then
          return result(nil, { kind = 'context' })
        end
        prepared = value
      end
      if type(prepared) ~= 'table' or type(prepared.prompt) ~= 'string' or prepared.prompt == '' then
        return result(nil, { kind = 'invalid_request' })
      end
      if #prepared.prompt > budget.input_bytes then
        return result(nil, { kind = 'context' })
      end
      ctx.prompt, ctx.output = prepared.prompt, budget.output_tokens
      ctx.stream = policy.stream ~= false and req.stream ~= false and m.capabilities.stream ~= false
      if not ctx.stream then
        idle_at = limit
      end
      ctx.timeout = math.ceil(limit - now())
      arm()
      if active ~= ctx then
        return
      end
      notify(req.on_stream, { type = 'reset' })
      status(m.billing == 'local' and not m.loaded and 'loading' or 'generating')
      if active ~= ctx then
        return
      end
      local ok = pcall(p.adapter.execute, ctx, function(text, failure, meta)
        if active ~= ctx then
          return
        end
        if not failure then
          flush()
          if text and p.adapter.loaded then
            p.loaded, p.loaded_at = { [m.model] = true }, os.time()
          end
        end
        result(text, failure, meta)
      end)
      if not ok then
        result(nil, { kind = 'adapter' })
      end
    end
    status 'routing'
    if active ~= ctx then
      return
    end
    local ok = pcall(catalog.resolve, s, p, t, ctx, function(...)
      if not pcall(execute, ...) then
        result(nil, { kind = 'adapter' })
      end
    end)
    if not ok then
      result(nil, { kind = 'adapter' })
    end
  end
  vim.schedule(function()
    advance()
  end)
  return handle
end
return M
