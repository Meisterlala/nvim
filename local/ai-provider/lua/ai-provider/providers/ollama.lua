local http = require 'ai-provider.http'
local generate = require 'ai-provider.generate'
return function(cfg)
  local url = cfg.endpoint or vim.g.ollama_endpoint or vim.env.OLLAMA_HOST or 'http://127.0.0.1:11434'
  if not url:match '^https?://' then
    url = 'http://' .. url
  end
  url = url:gsub('/+$', '')
  local function discover(ctx, done)
    http.send(ctx, url .. '/api/tags', nil, nil, nil, function(data, err)
      if not data or not vim.islist(data.models) then
        return done(nil, err or { kind = 'invalid_response' })
      end
      local models = {}
      for _, item in ipairs(data.models) do
        local id = type(item) == 'table' and (item.name or item.model)
        if type(id) == 'string' then
          models[id] = { model = id, digest = item.digest, billing = 'local' }
        end
      end
      done(models)
    end)
  end
  local function loaded(ctx, done)
    http.send(ctx, url .. '/api/ps', nil, nil, nil, function(data, err)
      if not data or not vim.islist(data.models) then
        return done(nil, err)
      end
      local result = {}
      for _, m in ipairs(data.models) do
        if type(m) == 'table' and m.name then
          result[m.name] = m.context_length or true
        end
      end
      done(result)
    end)
  end
  local function describe(ctx, id, done)
    http.send(ctx, url .. '/api/show', nil, { model = id }, nil, function(data, err)
      if not data then
        return done(nil, err)
      end
      local info = type(data.model_info) == 'table' and data.model_info or {}
      local context = info[(info['general.architecture'] or '') .. '.context_length']
      local m = { limits = { context = tonumber(context) }, capabilities = { stream = true } }
      if vim.islist(data.capabilities) then
        for key, cap in pairs { chat = 'completion', vision = 'vision', tools = 'tools', reasoning = 'thinking' } do
          m.capabilities[key] = vim.tbl_contains(data.capabilities, cap)
        end
        if not m.capabilities.chat then
          m.reason = 'Not a completion model'
        end
      end
      done(m)
    end)
  end
  local function execute(ctx, done)
    generate(ctx, url .. '/api/chat', nil, {
      model = ctx.model.model,
      messages = { { role = 'user', content = ctx.prompt } },
      stream = ctx.stream,
      options = { num_predict = ctx.output, num_ctx = ctx.model.configured },
      think = ctx.model.think,
      keep_alive = cfg.keep_alive,
    }, done)
  end
  return {
    identity = function()
      return url
    end,
    discover = discover,
    describe = describe,
    loaded = loaded,
    execute = execute,
  }
end
