---@class AIProviderTarget
---@field provider string
---@field model string
---@field preset? string

---@class AIProviderBudget
---@field input_tokens integer Estimated safe prompt size
---@field input_bytes integer Estimated safe prompt size, in bytes
---@field output_tokens integer Reserved output allowance

---@class AIProviderError
---@field kind string
---@field status? integer
---@field retry? number Retry-After in milliseconds

---@class AIProviderResult
---@field ok boolean
---@field text? string Authoritative final response
---@field error? AIProviderError
---@field meta? table
---@field attempts table[]

---@class AIProviderRequest
---@field consumer string
---@field prompt? string
---@field prepare? fun(budget: AIProviderBudget): { prompt: string }|nil Called separately for each eligible target
---@field requirements? table<string,boolean>
---@field stream? boolean
---@field max_output_tokens? integer
---@field max_input_bytes? integer
---@field context_ratio? number
---@field chars_per_token? number
---@field on_stream? fun(event: { type: 'reset'|'delta', text?: string })
---@field on_status? fun(status: { phase: string, model: string, provider: string })
---@field on_complete fun(result: AIProviderResult)

local M = {}
local s
local pages = { 'overview', 'models', 'consumers', 'providers', 'activity' }
local layouts = { 'tab', 'split', 'float' }
local function ids()
  local result = vim.tbl_keys(s.providers)
  table.sort(result)
  return result
end
function M.register(id, info)
  assert(type(id) == 'string' and id ~= 'default' and type(info.name) == 'string')
  s.consumers[id] = vim.tbl_extend('force', s.consumers[id] or {}, info)
  s.changed()
end
---@param req AIProviderRequest
---@return {cancel: fun(self: table)}
function M.request(req)
  return require('ai-provider.router').request(s, req)
end
function M.catalog()
  return require('ai-provider.catalog').list(s)
end
function M.consumers()
  return vim.deepcopy(s.consumers)
end
function M.health()
  local result = {}
  for id, p in pairs(s.providers) do
    result[id] = { updated = p.updated, error = p.error and p.error.kind, latency = p.latency }
  end
  return result
end
function M.refresh(id, force)
  for _, name in ipairs(id and { id } or ids()) do
    require('ai-provider.catalog').refresh(s, assert(s.providers[name], 'Unknown provider: ' .. name), force ~= false)
  end
end
---@param opts? {page?: 'overview'|'models'|'consumers'|'providers'|'activity', consumer?: string, force?: boolean, layout?: 'tab'|'split'|'float', toggle?: boolean}
function M.open(opts)
  opts = opts or {}
  if opts.consumer then
    assert(opts.consumer == 'default' or s.consumers[opts.consumer], 'Unknown consumer: ' .. opts.consumer)
    opts.page = 'consumers'
  end
  assert(vim.tbl_contains(pages, opts.page or s.opts.ui.default_page), 'Unknown AI Provider page')
  assert(not opts.layout or vim.tbl_contains(layouts, opts.layout), 'Invalid dashboard layout')
  require('ai-provider.ui').open(s, opts, pages)
end
function M.setup(opts)
  local root = vim.fn.stdpath 'data' .. '/ai-provider'
  opts = vim.tbl_deep_extend('force', {
    data_dir = root,
    legacy = root .. '-preferences.json',
    cache_dir = vim.fn.stdpath 'cache' .. '/ai-provider',
    defaults = { targets = {} },
    providers = {},
    consumers = {},
    ui = { layout = 'tab', default_page = 'overview' },
    cache = { persist = true, models = 300, capabilities = 86400, loaded = 5 },
    routing = { timeout = 180000, connect = 3000, reserve = 10000, max_cooldown = 300000, recovery = true, fallback = true, stream = true },
  }, opts or {})
  assert(vim.tbl_contains(layouts, opts.ui.layout), 'Invalid dashboard layout')
  for _, field in ipairs { 'timeout', 'first', 'idle', 'connect', 'reserve', 'max_cooldown', 'max_attempts' } do
    local n = opts.routing[field]
    assert(n == nil or (type(n) == 'number' and n > 0), 'Invalid routing.' .. field)
  end
  local state = { opts = opts, providers = {}, consumers = {}, health = {}, activity = {}, store = require('ai-provider.storage').open(opts) }
  if s then
    s.closed = true
  end
  s = state
  function state.changed()
    if state.redraw and not state.closed then
      state.redraw()
    end
  end
  for id, cfg in pairs(opts.providers) do
    if cfg.enabled ~= false then
      local factory = cfg.adapter or require('ai-provider.providers.' .. id)
      local adapter = factory(cfg)
      assert(type(adapter.discover) == 'function' and type(adapter.execute) == 'function', 'Invalid adapter: ' .. id)
      s.providers[id] = { id = id, cfg = cfg, adapter = adapter, pending = {}, loaded_ttl = opts.cache.loaded, hits = 0, misses = 0 }
    end
  end
  for id, info in pairs(opts.consumers) do
    M.register(id, info)
  end
  for id in pairs(s.store.data.consumers) do
    s.consumers[id] = s.consumers[id] or { name = id }
  end
  function state.reset(id)
    for scope in pairs(state.health) do
      if not id or scope == id or vim.startswith(scope, id .. '\0') or vim.startswith(scope, id .. ':billing:') then
        state.health[scope] = nil
      end
    end
    state.changed()
  end
  function state.auth(id)
    local p = assert(state.providers[id], 'Unknown provider')
    if p.adapter.invalidate then
      p.adapter.invalidate()
      p.path, p.models, p.updated = nil, nil, nil
    end
    state.reset(id)
    M.refresh(id)
  end
  vim.api.nvim_create_user_command('AIProvider', function(cmd)
    local action, id = unpack(cmd.fargs)
    if action == 'toggle' then
      M.open { toggle = true }
    elseif vim.tbl_contains(layouts, action) then
      M.open { layout = action, page = id }
    elseif action == 'refresh' then
      M.refresh(id)
    elseif action == 'check' then
      M.open { page = 'providers', force = true }
    elseif action == 'auth' then
      state.auth(id or 'copilot')
    elseif action == 'reset-health' then
      state.reset(id)
    elseif action == 'consumer' then
      M.open { consumer = id or 'default' }
    else
      M.open { page = action }
    end
  end, {
    nargs = '*',
    complete = function(lead, line)
      local action = line:match 'AIProvider%s+(%S+)%s'
      local choices = vim.list_extend(vim.deepcopy(pages), { 'toggle', 'refresh', 'check', 'consumer', 'auth', 'reset-health' })
      vim.list_extend(choices, layouts)
      if vim.tbl_contains(layouts, action) then
        choices = pages
      elseif action == 'consumer' then
        choices = vim.list_extend({ 'default' }, vim.tbl_keys(s.consumers))
      elseif action then
        choices = ids()
      end
      return vim.tbl_filter(function(v)
        return vim.startswith(v, lead)
      end, choices)
    end,
  })
end
return M
