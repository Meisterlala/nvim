local http = require 'ai-provider.http'
local generate = require 'ai-provider.generate'
return function(cfg)
  local url = vim.env.LLAMA_CPP_ENDPOINT or cfg.endpoint or 'http://127.0.0.1:8080'
  if not url:match '^https?://' then
    url = 'http://' .. url
  end
  url = url:gsub('/+$', ''):gsub('/v1$', '')
  local key = vim.env.LLAMA_CPP_API_KEY or cfg.api_key
  local headers = {}
  if key and key ~= '' then
    headers.Authorization = 'Bearer ' .. key
  end
  local function discover(ctx, done)
    http.send(ctx, url .. '/v1/models', headers, nil, nil, function(data, err)
      if not data or not vim.islist(data.data) then
        return done(nil, err or { kind = 'invalid_response' })
      end
      local models = {}
      for _, entry in ipairs(data.data) do
        if type(entry) == 'table' and type(entry.id) == 'string' then
          local meta = type(entry.meta) == 'table' and entry.meta or {}
          local m =
            { model = entry.id, billing = 'local', limits = { context = tonumber(entry.context_length or meta.n_ctx_train), runtime = tonumber(meta.n_ctx) } }
          if
            vim.islist(entry.capabilities)
            and vim.tbl_contains(entry.capabilities, 'embedding')
            and not vim.tbl_contains(entry.capabilities, 'completion')
          then
            m.reason = 'Embedding only'
          end
          models[m.model] = m
        end
      end
      done(models)
    end)
  end
  local function execute(ctx, done)
    generate(ctx, url .. '/v1/chat/completions', headers, {
      model = ctx.model.model,
      messages = { { role = 'user', content = ctx.prompt } },
      max_tokens = ctx.output,
      stream = ctx.stream,
    }, done)
  end
  return {
    identity = function()
      return url .. (key or '')
    end,
    discover = discover,
    execute = execute,
  }
end
