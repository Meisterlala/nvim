local curl = require 'ai-provider.curl'
local M = {}

local function connection(config)
  local endpoint = vim.env.LLAMA_CPP_ENDPOINT or config.endpoint or 'http://127.0.0.1:8080'
  if not endpoint:match '^https?://' then
    endpoint = 'http://' .. endpoint
  end
  local key = vim.env.LLAMA_CPP_API_KEY or config.api_key
  local headers = {}
  if key and key ~= '' then
    headers.Authorization = 'Bearer ' .. key
  end
  return endpoint:gsub('/+$', ''):gsub('/v1$', '') .. '/v1', headers
end

local function track(request, job)
  if request.register_http_job then
    request.register_http_job(job)
  end
  return job
end

function M.list_models(callback, opts)
  opts = opts or {}
  local config = opts.provider_config or {}
  local url, headers = connection(config)
  return track(
    opts,
    curl.json {
      url = url .. '/models',
      headers = headers,
      timeout = config.discovery_timeout or 3000,
      callback = function(response)
        local data = type(response.json) == 'table' and response.json.data
        if response.status ~= 200 or type(data) ~= 'table' or not vim.islist(data) then
          callback(nil, response.error or ('Invalid llama.cpp model catalog (HTTP %d)'):format(response.status))
          return
        end
        local models, seen = {}, {}
        for _, entry in ipairs(data) do
          local id = type(entry) == 'table' and entry.id
          if type(id) == 'string' and id ~= '' and not seen[id] then
            seen[id] = true
            table.insert(models, id)
          end
        end
        callback(models)
      end,
    }
  )
end

function M.check(callback, opts)
  return M.list_models(function(models)
    callback(models ~= nil)
  end, opts)
end

M.auth = M.check

function M.chat(request)
  local config = request.provider_config or {}
  local url, headers = connection(config)
  local started = vim.uv.hrtime()
  local meta = { requested_model = request.model, used_model = request.model }
  local chunks, phase = {}, nil

  local function cancelled()
    return request.is_cancelled and request.is_cancelled()
  end

  local function status(next_phase, message)
    if request.on_status and phase ~= next_phase then
      phase = next_phase
      request.on_status { provider = 'llama-cpp', model = meta.used_model, phase = phase, message = message }
    end
  end

  local function finish(err)
    if cancelled() then
      return
    end
    meta.elapsed_ms = (vim.uv.hrtime() - started) / 1e6
    meta.error = err or meta.error or (#chunks == 0 and 'No content returned by llama.cpp' or nil)
    status(meta.error and 'error' or 'done', meta.error or 'Done')
    if request.callback then
      request.callback(not meta.error and table.concat(chunks) or nil, meta)
    end
  end

  local function consume(data)
    if cancelled() or type(data) ~= 'table' then
      return
    end
    if type(data.error) == 'table' or type(data.error) == 'string' then
      meta.error = type(data.error) == 'table' and data.error.message or tostring(data.error)
      return
    end
    if type(data.model) == 'string' then
      meta.used_model = data.model
    end
    if type(data.usage) == 'table' then
      meta.prompt_eval_count = data.usage.prompt_tokens
      meta.eval_count = data.usage.completion_tokens
    end
    local choice = type(data.choices) == 'table' and data.choices[1]
    if type(choice) ~= 'table' then
      return
    end
    if type(choice.finish_reason) == 'string' then
      meta.done_reason = choice.finish_reason
    end
    local delta = choice.delta or choice.message
    if type(delta) ~= 'table' then
      return
    end
    local function emit(text, kind)
      if type(text) ~= 'string' or text == '' then
        return
      end
      if kind == 'message' then
        table.insert(chunks, text)
        status('generating', 'Generating')
      else
        status('thinking', 'Thinking')
      end
      if request.on_chunk and request.stream ~= false then
        request.on_chunk(text, data, kind)
      end
    end
    emit(delta.reasoning_content, 'thinking')
    emit(delta.content, 'message')
  end

  local function send(model)
    meta.used_model = model
    status('loading', 'Loading ' .. model)
    local body = {
      model = model,
      messages = { { role = 'user', content = request.prompt } },
      max_tokens = request.max_tokens,
      stream = request.stream ~= false,
    }
    local think = request.think
    if think == nil then
      think = config.think
    end
    if think ~= nil then
      body.chat_template_kwargs = { enable_thinking = think }
    end
    local opts = {
      method = 'POST',
      url = url .. '/chat/completions',
      headers = headers,
      body = body,
      timeout = request.timeout or config.timeout or 180000,
    }
    if not body.stream then
      opts.callback = function(response)
        consume(response.json)
        meta.status = response.status
        finish(meta.error or response.error or (response.status ~= 200 and 'HTTP ' .. response.status or nil))
      end
      return track(request, curl.json(opts))
    end
    body.stream_options = { include_usage = true }
    opts.is_cancelled = request.is_cancelled
    opts.on_json_line = consume
    opts.callback = function(code, err, http_status)
      meta.status = http_status
      local failed = code ~= 0 or http_status ~= 200
      finish(meta.error or (failed and (err or 'llama.cpp request failed') or nil))
    end
    return track(request, curl.stream_json_lines(opts))
  end

  if cancelled() then
    return
  end
  if request.model ~= 'auto' then
    return send(request.model)
  end
  status('routing', 'Discovering llama.cpp models')
  return M.list_models(function(models, err)
    if cancelled() then
      return
    end
    -- llama-swap also advertises unloaded models and non-chat services.
    for _, id in ipairs(models or {}) do
      local name = id:lower()
      if not name:find 'embed' and not name:find 'rerank' then
        send(id)
        return
      end
    end
    finish(err or 'No llama.cpp chat models found')
  end, request)
end

return M
