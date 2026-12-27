local storage = require 'ai-provider.storage'
local http = require 'ai-provider.http'
local M = {}

local function path(s, p)
  if not p.path then
    local identity = p.adapter.identity and p.adapter.identity() or ''
    p.path = s.opts.cache_dir .. '/' .. vim.fn.sha256('v2:' .. p.id .. ':' .. identity) .. '.json'
  end
  return p.path
end

local function load(s, p)
  if p.models then
    return
  end
  local cache = s.opts.cache.persist and storage.read(path(s, p))
  p.models = {}
  if not cache or type(cache.models) ~= 'table' or type(cache.updated) ~= 'number' then
    return
  end
  for id, m in pairs(cache.models) do
    if
      type(id) ~= 'string'
      or type(m) ~= 'table'
      or m.model ~= id
      or (m.limits and type(m.limits) ~= 'table')
      or (m.capabilities and type(m.capabilities) ~= 'table')
    then
      return
    end
  end
  p.models, p.updated = cache.models, cache.updated
end

local function save(s, p)
  s.changed()
  if not s.opts.cache.persist or p.saving then
    return
  end
  p.saving = true
  vim.defer_fn(function()
    p.saving = false
    if not s.closed then
      pcall(storage.write, path(s, p), { models = p.models, updated = p.updated })
    end
  end, 200)
end

local function enrich(s, p, ctx, m, done)
  if not p.adapter.describe or (m.described and os.time() - m.described < s.opts.cache.capabilities) then
    return done(m)
  end
  http.shared(p.pending, 'info:' .. m.model, ctx, function(shared, finish)
    shared.timeout = p.cfg.discovery_timeout
    p.adapter.describe(shared, m.model, function(info)
      local current = p.models[m.model]
      if info and current and current.digest == m.digest then
        current.reason, current.described = info.reason, os.time()
        current.capabilities, current.limits = info.capabilities, info.limits
        save(s, p)
      end
      finish(current or m)
    end)
  end, done)
end

local function background(s, p)
  local now = os.time()
  if p.adapter.loaded and (not p.loaded_at or now - p.loaded_at >= s.opts.cache.loaded) then
    http.shared(p.pending, 'loaded', {}, function(ctx, done)
      ctx.timeout = 1500
      p.adapter.loaded(ctx, function(models)
        p.loaded, p.loaded_at = models, os.time()
        s.changed()
        done(true)
      end)
    end, function() end)
  end
  if not p.adapter.describe or p.enriching then
    return
  end
  p.enriching = true
  local models = vim.tbl_values(p.models)
  local count = 0
  local function worker()
    local m = table.remove(models)
    if not m or s.closed then
      count = count + 1
      if count == 2 then
        p.enriching = false
      end
      return
    end
    enrich(s, p, {}, m, vim.schedule_wrap(worker))
  end
  worker()
  worker()
end

function M.refresh(s, p, force, ctx, done)
  load(s, p)
  local ui = not ctx
  local now = os.time()
  local function ready(models, err)
    if ui and models then
      background(s, p)
    end
    if done then
      done(models, err)
    end
  end
  if not force and p.updated and now - p.updated < s.opts.cache.models then
    return ready(p.models)
  end
  if not force and p.error and now - p.checked < 15 then
    return ready(nil, p.error)
  end
  http.shared(p.pending, 'discover', ctx or {}, function(shared, finish)
    local start = vim.uv.hrtime()
    shared.timeout = p.cfg.discovery_timeout or 5000
    local function discover(retried)
      p.adapter.discover(shared, function(models, err)
        if err and err.kind == 'auth' and not retried and p.adapter.invalidate then
          p.adapter.invalidate()
          return discover(true)
        end
        p.checked, p.error, p.latency = os.time(), err, (vim.uv.hrtime() - start) / 1e6
        if models then
          for id, m in pairs(models) do
            local old = p.models[id]
            if old and old.described and old.digest == m.digest then
              models[id] = old
            end
          end
          p.models, p.updated = models, p.checked
          save(s, p)
        end
        finish(models, err)
        s.changed()
      end)
    end
    discover(false)
  end, ready)
end

local function normalize(p, m, t)
  local cfg = p.cfg
  local preset = t.preset and (cfg.presets or {})[t.model] and cfg.presets[t.model][t.preset]
  local override = (cfg.overrides or {})[t.model] or {}
  local item = vim.tbl_deep_extend('force', { capabilities = {}, limits = {}, billing = 'unknown' }, m, override)
  item.provider, item.preset = p.id, t.preset
  if t.preset and not preset then
    item.reason = 'Missing preset'
  end
  preset = preset or {}
  item.configured = preset.context_size or override.context_size or cfg.context_size
  item.think = preset.think
  if item.think == nil then
    item.think = cfg.think
  end
  item.timeout = preset.timeout or cfg.timeout
  item.loaded = p.loaded and os.time() - p.loaded_at < p.loaded_ttl and p.loaded[m.model] or nil
  for _, field in ipairs { 'context', 'runtime', 'input', 'output' } do
    local n = item.limits[field]
    if type(n) ~= 'number' or n <= 0 then
      item.limits[field] = nil
    end
  end
  item.window = math.min(item.configured or math.huge, item.limits.context or math.huge, item.limits.runtime or math.huge)
  if item.window == math.huge then
    item.window = nil
  end
  return item
end

function M.resolve(s, p, t, ctx, done)
  load(s, p)
  local function resolve(models, err)
    local id = t.model
    if id == 'auto' and p.id == 'llama-cpp' then
      for _, name in ipairs(vim.fn.sort(vim.tbl_keys(p.models))) do
        if not p.models[name].reason then
          id = name
          break
        end
      end
    end
    local model = p.models[id]
    if not model then
      return done(nil, err or { kind = 'missing' })
    end
    enrich(s, p, ctx, model, function(m)
      done(normalize(p, m, t))
    end)
  end
  if p.models[t.model] and p.updated then
    p.hits = p.hits + 1
    if os.time() - p.updated >= s.opts.cache.models then
      M.refresh(s, p, false, {})
    end
    return resolve(p.models)
  end
  p.misses = p.misses + 1
  M.refresh(s, p, false, ctx, resolve)
end

function M.list(s)
  local result, seen = {}, {}
  local function add(m)
    local key = storage.key(m)
    if not seen[key] then
      seen[key] = true
      table.insert(result, m)
    end
  end
  for _, p in pairs(s.providers) do
    load(s, p)
    for id, m in pairs(p.models) do
      add(normalize(p, m, m))
      for name in pairs((p.cfg.presets or {})[id] or {}) do
        add(normalize(p, m, { model = id, preset = name }))
      end
    end
    if p.id == 'llama-cpp' then
      add(normalize(p, { model = 'auto', billing = 'local', name = 'Automatic (first chat candidate)' }, { model = 'auto' }))
    end
  end
  for _, list in pairs(vim.tbl_extend('force', s.store.data.consumers, { default = s.store.data.default })) do
    for _, t in ipairs(list.targets) do
      add(vim.tbl_extend('force', t, { reason = 'Not discovered', limits = {}, capabilities = {}, billing = 'unknown' }))
    end
  end
  return result
end
return M
