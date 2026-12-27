local http = require 'ai-provider.http'
local generate = require 'ai-provider.generate'
local read = require('ai-provider.storage').read
local tiers = { ['auto-efficiency'] = 'efficiency', ['auto-balance'] = 'balance', ['auto-intelligence'] = 'intelligence' }
local verified =
  { ['gpt-4o-mini-2024-07-18'] = true, ['gpt-4o-2024-08-06'] = true, ['gpt-4o-2024-11-20'] = true, ['gpt-4.1-2025-04-14'] = true, ['gpt-5.4-nano'] = true }

local function credentials()
  local dir = (vim.env.XDG_CONFIG_HOME or vim.fn.expand '~/.config') .. '/github-copilot/'
  for _, name in ipairs { 'hosts.json', 'apps.json' } do
    for host, value in pairs(read(dir .. name) or {}) do
      if host:match '^github%.com' and type(value) == 'table' and type(value.oauth_token) == 'string' then
        return value.oauth_token
      end
    end
  end
end

local function describe(m)
  local cap = m.capabilities or {}
  local limits, support = cap.limits or {}, cap.supports or {}
  local rates = (((m.billing or {}).token_prices or {}).default or {})
  local price = 'unknown'
  if type(rates.input_price) == 'number' and type(rates.output_price) == 'number' then
    price = rates.input_price == 0 and rates.output_price == 0 and 'free' or 'metered'
  end
  local reason, path
  if m.policy == false or (type(m.policy) == 'table' and m.policy.state ~= 'enabled') then
    reason = 'Disabled by policy'
  elseif cap.type ~= 'chat' or cap.family == 'search-agent' then
    reason = 'Not a chat model'
  elseif not m.supported_endpoints or vim.tbl_contains(m.supported_endpoints, '/chat/completions') then
    path = '/chat/completions'
  elseif vim.tbl_contains(m.supported_endpoints, '/responses') then
    path = '/responses'
  else
    reason = 'Unsupported endpoint'
  end
  return {
    model = m.id,
    name = m.name,
    path = path,
    reason = reason,
    billing = price,
    verified = verified[m.id],
    limits = { context = limits.max_context_window_tokens, input = limits.max_prompt_tokens, output = limits.max_output_tokens },
    capabilities = { chat = cap.type == 'chat', stream = support.streaming, reasoning = support.reasoning, vision = support.vision, tools = support.tool_calls },
  }
end

return function()
  local api, pending = nil, {}
  local function auth(ctx, done)
    if api and api.expires_at > os.time() + 60 then
      return done(api)
    end
    http.shared(pending, 'token', ctx, function(shared, finish)
      local token = credentials()
      if not token then
        return finish(nil, { kind = 'auth' })
      end
      http.send(
        shared,
        'https://api.github.com/copilot_internal/v2/token',
        { Authorization = 'token ' .. token, Accept = 'application/json' },
        nil,
        nil,
        function(data, err)
          if data and type(data.token) == 'string' and type(data.expires_at) == 'number' then
            api = data
            finish(api)
          else
            finish(nil, err or { kind = 'auth' })
          end
        end
      )
    end, done)
  end
  local function with_token(ctx, done, run)
    auth(ctx, function(token, err)
      if not token then
        return done(nil, err)
      end
      local url = (token.endpoints or {}).api or 'https://api.githubcopilot.com'
      local headers = {
        Authorization = 'Bearer ' .. token.token,
        ['User-Agent'] = 'GitHubCopilotChat/0.26.7',
        ['Editor-Version'] = 'vscode/1.105.1',
        ['Editor-Plugin-Version'] = 'copilot-chat/0.26.7',
        ['Copilot-Integration-Id'] = 'vscode-chat',
        ['OpenAI-Intent'] = 'conversation-other',
      }
      run(url, headers)
    end)
  end
  local function discover(ctx, done)
    with_token(ctx, done, function(url, headers)
      headers['OpenAI-Intent'] = 'model-access'
      headers['X-GitHub-Api-Version'] = '2026-08-01'
      http.send(ctx, url .. '/models', headers, nil, nil, function(data, err)
        if not data or not vim.islist(data.data) then
          return done(nil, err or { kind = 'invalid_response' })
        end
        local models = {}
        for _, entry in ipairs(data.data) do
          local ok, m = pcall(describe, entry)
          if ok and type(m.model) == 'string' then
            models[m.model] = m
          end
        end
        local small = models['gpt-4o-mini-2024-07-18']
        if small and not models['copilot-utility-small'] then
          local alias = vim.deepcopy(small)
          alias.model, alias.actual = 'copilot-utility-small', small.model
          models[alias.model] = alias
        end
        for id, tier in pairs(tiers) do
          models[id] = { model = id, tier = tier, billing = 'metered', capabilities = { chat = true } }
        end
        done(models)
      end)
    end)
  end
  local function execute(ctx, done)
    with_token(ctx, done, function(url, headers)
      local function send(m)
        if not m.path then
          return done(nil, { kind = 'missing' })
        end
        local body = { model = m.actual or m.model, stream = ctx.stream and m.capabilities.stream ~= false }
        local messages = { { role = 'user', content = ctx.prompt } }
        local count = math.min(ctx.output, (m.limits or {}).output or ctx.output)
        if m.path == '/responses' then
          body.input, body.max_output_tokens = messages, count
        else
          body.messages, body.max_tokens = messages, count
        end
        generate(ctx, url .. m.path, headers, body, done)
      end
      if not ctx.model.tier then
        return send(ctx.model)
      end
      headers['X-GitHub-Api-Version'] = '2026-08-01'
      http.send(ctx, url .. '/auto', headers, { prompt = ctx.prompt, tier = ctx.model.tier }, nil, function(data, err)
        if not data or type(data.session_token) ~= 'string' then
          return done(nil, err or { kind = 'missing' })
        end
        local ok, m = pcall(describe, data.selected_model)
        if not ok then
          return done(nil, { kind = 'missing' })
        end
        headers['Copilot-Session-Token'] = data.session_token
        send(m)
      end)
    end)
  end
  return {
    identity = function()
      return vim.fn.sha256(credentials() or 'anonymous')
    end,
    discover = discover,
    execute = execute,
    authenticate = auth,
    invalidate = function()
      api = nil
    end,
  }
end
