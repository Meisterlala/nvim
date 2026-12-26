local M = {}
local curl = require 'ai-provider.curl'
local log = require 'ai-provider.log'

local AUTH_URL = 'https://api.github.com/copilot_internal/v2/token'
local API_ENDPOINT = 'https://api.githubcopilot.com'
local auto_tiers = { ['auto-efficiency'] = 'efficiency', ['auto-balance'] = 'balance', ['auto-intelligence'] = 'intelligence' }

local state = {
  api_token = nil,
  oauth_token = nil,
}

local function is_cancelled(request)
  return request and request.is_cancelled and request.is_cancelled()
end

local function format_body_for_log(body, max_len)
  if type(body) ~= 'string' then
    return '<no body>'
  end

  local compact = body:gsub('%s+', ' '):gsub('^%s+', ''):gsub('%s+$', '')
  if compact == '' then
    return '<empty body>'
  end

  local limit = max_len or 300
  if #compact <= limit then
    return compact
  end

  return compact:sub(1, limit) .. '...'
end

local function get_headers()
  local ok, avante_copilot = pcall(require, 'avante.providers.copilot')
  if ok and avante_copilot and avante_copilot.build_headers then
    local success, headers = pcall(avante_copilot.build_headers, avante_copilot)
    if success and headers then
      headers['Authorization'] = nil
      return headers
    end
  end

  return {
    ['User-Agent'] = 'GitHubCopilotChat/0.26.7',
    ['Editor-Version'] = 'vscode/1.105.1',
    ['Editor-Plugin-Version'] = 'copilot-chat/0.26.7',
    ['Copilot-Integration-Id'] = 'vscode-chat',
  }
end

local function get_config_dir()
  local xdg_config = vim.fn.expand '$XDG_CONFIG_HOME'
  if xdg_config and vim.fn.isdirectory(xdg_config) > 0 then
    return xdg_config
  end
  if vim.fn.has 'unix' == 1 then
    return vim.fn.expand '~/.config'
  end
  return vim.fn.expand '~/AppData/Local'
end

local function get_oauth_token()
  if state.oauth_token then
    return state.oauth_token
  end

  local Path = require 'plenary.path'
  local config_dir = get_config_dir()
  for _, filename in ipairs { 'hosts.json', 'apps.json' } do
    local token_path = Path:new(config_dir):joinpath('github-copilot', filename)
    if token_path:exists() then
      local ok, data = pcall(vim.json.decode, token_path:read())
      if ok then
        for key, value in pairs(data) do
          if key:match 'github.com' and value.oauth_token then
            state.oauth_token = value.oauth_token
            log.info('copilot oauth token found in ' .. filename)
            return state.oauth_token
          end
        end
      else
        log.warn('copilot failed to parse ' .. filename)
      end
    end
  end

  log.error 'copilot oauth token not found'
  return nil
end

local function register_job(request, job)
  if request and request.register_http_job and job then
    request.register_http_job(job)
  end
end

local function elapsed_ms_since(started_at)
  return (vim.uv.hrtime() - started_at) / 1e6
end

local function get_api_token(request, callback)
  if state.api_token and state.api_token.expires_at and state.api_token.expires_at > os.time() then
    callback(state.api_token.token)
    return nil
  end

  local oauth_token = get_oauth_token()
  if not oauth_token then
    callback(nil)
    return nil
  end

  local job = curl.json {
    url = AUTH_URL,
    headers = {
      ['Authorization'] = 'token ' .. oauth_token,
      ['Accept'] = 'application/json',
    },
    timeout = 5000,
    callback = function(response)
      if is_cancelled(request) then
        return
      end

      if response.status ~= 200 then
        log.error(string.format('copilot auth failed status=%s body=%s', tostring(response.status), format_body_for_log(response.body)))
        callback(nil)
        return
      end

      if type(response.json) ~= 'table' or not response.json.token or not response.json.expires_at then
        log.error('copilot auth response missing fields body=' .. format_body_for_log(response.body))
        callback(nil)
        return
      end

      state.api_token = response.json
      callback(state.api_token.token)
    end,
  }
  register_job(request, job)
  return job
end

function M.check(callback, opts)
  opts = opts or {}
  M.auth(callback, opts)
end

function M.auth(callback, opts)
  get_api_token(opts or {}, function(token)
    callback(token ~= nil)
  end)
end

local routes = {}
local SMALL = 'copilot-utility-small'
-- Successful streaming commit probes, one ID per distinct returned model.
-- Intersect with the live catalog; don't send billable probes when opening the picker.
local verified = {
  ['gpt-4o-mini-2024-07-18'] = SMALL,
  ['gpt-4o-2024-08-06'] = 'gpt-4o-2024-08-06',
  ['gpt-4o-2024-11-20'] = 'gpt-4o-2024-11-20',
  ['gpt-4.1-2025-04-14'] = 'gpt-4.1-2025-04-14',
  ['gpt-5.4-nano'] = 'gpt-5.4-nano',
}

local function price_label(model)
  local billing = model.billing
  local prices = type(billing) == 'table' and billing.token_prices
  local rates = type(prices) == 'table' and prices.default
  if type(rates) ~= 'table' or type(rates.input_price) ~= 'number' or type(rates.output_price) ~= 'number' then
    return 'price unknown'
  end
  if rates.input_price == 0 and rates.output_price == 0 then
    return 'free'
  end
  return 'metered'
end

function M.picker_label(id)
  if auto_tiers[id] then
    return 'Auto — ' .. auto_tiers[id]:gsub('^%l', string.upper) .. ' [metered]'
  end
  local entry = routes[id]
  if not entry then
    return id
  end
  local name = id == entry.id and id or (id .. ' → ' .. entry.id)
  return name .. ' [' .. entry.price .. ']'
end

local function api_url()
  return (state.api_token.endpoints and state.api_token.endpoints.api) or API_ENDPOINT
end

local function model_route(model)
  if not model.capabilities or model.capabilities.type ~= 'chat' or model.capabilities.family == 'search-agent' then
    return
  end
  if model.policy == false or (type(model.policy) == 'table' and model.policy.state ~= 'enabled') then
    return
  end
  local endpoints = model.supported_endpoints
  if endpoints == nil or endpoints == vim.NIL or vim.tbl_contains(endpoints, '/chat/completions') then
    return '/chat/completions'
  elseif vim.tbl_contains(endpoints, '/responses') then
    return '/responses'
  end
end

function M.list_models(callback, opts)
  get_api_token(opts or {}, function(token)
    if not token then
      callback {}
      return
    end
    local headers = get_headers()
    headers.Authorization = 'Bearer ' .. token
    headers['OpenAI-Intent'] = 'model-access'
    headers['X-GitHub-Api-Version'] = '2026-08-01'
    local job = curl.json {
      url = api_url() .. '/models',
      headers = headers,
      timeout = 5000,
      callback = function(response)
        local data = response.status == 200 and response.json and response.json.data
        if type(data) ~= 'table' then
          log.warn('Copilot model discovery failed: ' .. tostring(response.status))
          callback(vim.tbl_keys(auto_tiers))
          return
        end
        local available = {}
        for _, model in ipairs(data) do
          local key = verified[model.id]
          local route = key and model_route(model)
          if route then
            available[key] = {
              id = model.id,
              path = route,
              limit = (model.capabilities.limits or {}).max_output_tokens,
              prompt_limit = (model.capabilities.limits or {}).max_prompt_tokens,
              price = price_label(model),
            }
          end
        end
        routes = available
        local models = vim.list_extend(vim.tbl_keys(routes), vim.tbl_keys(auto_tiers))
        table.sort(models)
        callback(models)
      end,
    }
    register_job(opts, job)
  end)
end

function M.prompt_limit(model, callback, opts)
  local function report()
    callback(routes[model] and routes[model].prompt_limit)
  end
  if auto_tiers[model] or routes[model] then
    report()
  else
    M.list_models(report, opts)
  end
end

local function response_text(data)
  local chunks = {}
  for _, item in ipairs(data.output or {}) do
    if item.type == 'message' then
      for _, part in ipairs(item.content or {}) do
        if part.type == 'output_text' then
          table.insert(chunks, part.text)
        end
      end
    end
  end
  return table.concat(chunks)
end

function M.chat(request)
  local started_at = vim.uv.hrtime()
  local active_job = nil
  local proxy_job = {
    shutdown = function()
      if active_job and active_job.shutdown then
        active_job:shutdown()
      end
    end,
  }
  register_job(request, proxy_job)

  local function emit_status(phase, message)
    if request.on_status then
      request.on_status {
        provider = 'copilot',
        phase = phase,
        message = message,
        model = request.model,
        elapsed_ms = elapsed_ms_since(started_at),
      }
    end
  end

  emit_status('authenticating', 'Authenticating with Copilot')
  local auth_job = get_api_token(request, function(token)
    if is_cancelled(request) then
      return
    end

    if not token then
      if request.callback then
        request.callback(nil, {
          requested_model = request.model,
          used_model = request.model,
          elapsed_ms = elapsed_ms_since(started_at),
          error = 'copilot authentication failed',
        })
      end
      return
    end

    local endpoint = api_url()
    local headers = get_headers()
    headers['Authorization'] = 'Bearer ' .. token
    headers['Content-Type'] = 'application/json'
    headers['OpenAI-Intent'] = 'conversation-other'

    local requested_model = request.model or SMALL

    local function fail(message)
      if request.callback then
        request.callback(nil, { requested_model = requested_model, error = message, elapsed_ms = elapsed_ms_since(started_at) })
      end
    end

    local function send_chat(entry)
      if is_cancelled(request) then
        return
      end
      if not entry then
        return fail('Copilot model unavailable: ' .. requested_model .. '. Check the model picker.')
      end
      local model, route = entry.id, entry.path
      local responses = route == '/responses'
      local chunks = {}
      local used_model = model
      local stream_error = nil
      local body = {
        messages = { { role = 'user', content = request.prompt } },
        stream = request.stream ~= false,
        max_tokens = request.max_tokens,
      }
      body.model = model
      if body.max_tokens and type(entry.limit) == 'number' then
        body.max_tokens = math.min(body.max_tokens, entry.limit)
      end
      if responses then
        body.input, body.messages = body.messages, nil
        body.max_output_tokens, body.max_tokens = body.max_tokens, nil
      end

      emit_status('generating', 'Generating response')
      if body.stream then
        active_job = curl.stream_json_lines {
          method = 'POST',
          url = endpoint .. route,
          headers = headers,
          body = body,
          timeout = request.timeout or 30000,
          is_cancelled = request.is_cancelled,
          on_json_line = function(data)
            if is_cancelled(request) then
              return
            end

            used_model = data.model or (data.response and data.response.model) or used_model
            if data.type == 'response.failed' or data.type == 'response.incomplete' or data.type == 'error' then
              stream_error = data.type
            elseif type(data.error) == 'table' then
              stream_error = data.error
            end
            local choice = data.choices and data.choices[1]
            local delta = choice and choice.delta and choice.delta.content
            if responses and data.type == 'response.output_text.delta' then
              delta = data.delta
            end
            if type(delta) ~= 'string' or delta == '' then
              return
            end

            table.insert(chunks, delta)
            if request.on_chunk then
              request.on_chunk(delta, data, 'message')
            end
          end,
          callback = function(code, error_message, status)
            if is_cancelled(request) then
              return
            end

            local elapsed_ms = elapsed_ms_since(started_at)
            if code ~= 0 or (status and status >= 400) or stream_error then
              local error_message_with_status = 'copilot api request failed: ' .. tostring(status or code)
              local error_body = error_message or (stream_error and vim.json.encode(stream_error)) or nil
              log.error(string.format('%s elapsed_ms=%.0f body=%s', error_message_with_status, elapsed_ms, format_body_for_log(error_body)))

              if request.callback then
                request.callback(nil, {
                  requested_model = requested_model,
                  used_model = used_model,
                  elapsed_ms = elapsed_ms,
                  error = error_message_with_status,
                })
              end
              return
            end

            local message = table.concat(chunks, '')
            if message == '' then
              log.error 'copilot streaming response missing message'
              if request.callback then
                request.callback(nil, {
                  requested_model = requested_model,
                  used_model = used_model,
                  elapsed_ms = elapsed_ms,
                  error = 'copilot returned no content',
                })
              end
              return
            end

            log.info(string.format('copilot streaming response requested_model=%s used_model=%s elapsed_ms=%.0f', requested_model, used_model, elapsed_ms))
            emit_status('done', 'Response complete')
            if request.callback then
              request.callback(message, {
                requested_model = requested_model,
                used_model = used_model,
                elapsed_ms = elapsed_ms,
              })
            end
          end,
        }
        register_job(request, active_job)
        return
      end

      active_job = curl.json {
        method = 'POST',
        url = endpoint .. route,
        headers = headers,
        body = body,
        timeout = request.timeout or 30000,
        callback = function(response)
          if is_cancelled(request) then
            return
          end

          local elapsed_ms = elapsed_ms_since(started_at)
          if response.status ~= 200 then
            local error_message = 'copilot api request failed: ' .. tostring(response.status)
            log.error(string.format('%s elapsed_ms=%.0f body=%s', error_message, elapsed_ms, format_body_for_log(response.body)))
            if request.callback then
              request.callback(nil, {
                requested_model = requested_model,
                used_model = model,
                elapsed_ms = elapsed_ms,
                error = error_message,
              })
            end
            return
          end

          local data = response.json
          local message = data and data.choices and data.choices[1] and data.choices[1].message and data.choices[1].message.content
          if responses and data and data.status == 'completed' then
            message = response_text(data)
          end
          if type(message) ~= 'string' or message == '' then
            log.error('copilot response missing message body=' .. format_body_for_log(response.body))
            if request.callback then
              request.callback(nil, {
                requested_model = requested_model,
                used_model = model,
                elapsed_ms = elapsed_ms,
                error = 'copilot returned no content',
              })
            end
            return
          end

          local used_model = data.model or model
          log.info(string.format('copilot response requested_model=%s used_model=%s elapsed_ms=%.0f', requested_model, used_model, elapsed_ms))
          emit_status('done', 'Response complete')
          if request.callback then
            request.callback(message, {
              requested_model = requested_model,
              used_model = used_model,
              elapsed_ms = elapsed_ms,
            })
          end
        end,
      }
      register_job(request, active_job)
    end

    local tier = auto_tiers[requested_model]
    if tier then
      emit_status('routing', 'Selecting Copilot model')
      headers['X-GitHub-Api-Version'] = '2026-08-01'
      active_job = curl.json {
        method = 'POST',
        url = endpoint .. '/auto',
        headers = vim.deepcopy(headers),
        body = { prompt = request.prompt, tier = tier },
        timeout = request.timeout or 10000,
        callback = function(response)
          if is_cancelled(request) then
            return
          end
          local data = response.status == 200 and response.json
          local selected = type(data) == 'table' and data.selected_model
          local route = type(selected) == 'table' and model_route(selected)
          if not route or type(selected.id) ~= 'string' or selected.id == '' or type(data.session_token) ~= 'string' or data.session_token == '' then
            return fail('Copilot Auto could not route ' .. tier .. ' (HTTP ' .. tostring(response.status) .. ')')
          end
          -- A routing token is scoped to this request, not the shared model catalog.
          headers['Copilot-Session-Token'] = data.session_token
          send_chat { id = selected.id, path = route, limit = (selected.capabilities.limits or {}).max_output_tokens }
        end,
      }
      register_job(request, active_job)
    elseif routes[requested_model] then
      send_chat(routes[requested_model])
    else
      M.list_models(function()
        send_chat(routes[requested_model])
      end, request)
    end
  end)
  if auth_job then
    active_job = auth_job
  end
  return proxy_job
end

return M
