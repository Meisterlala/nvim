local config = require 'ai-commit.config'
local log = require('ai-commit.log').get
local M = {}

function M.select_model()
  require('ai-provider').select_source_model(config.message_source_id)
end

function M.select_summary_model()
  require('ai-provider').select_source_model(config.summary_source_id)
end

function M.select_refinement_model()
  require('ai-provider').select_source_model(config.refine_source_id)
end

function M.resolve(source)
  local ai = require 'ai-provider'
  local selection = ai.get_source_selection(source)
  local provider = selection and selection.provider or ai.get_default_provider()
  if not provider then
    return
  end
  local model = ai.get_selected_model(provider, source)
  if not model then
    return
  end
  local settings = ai.get_provider_config(provider) or {}
  local profile = (settings.models or {})[model]
  local timeout = type(profile) == 'table' and profile.timeout or settings.timeout
  return { source = source, provider = provider, model = model, timeout = timeout or config.values.timeout_ms }
end

function M.budget(target, await, request)
  local ai = require 'ai-provider'
  local opts = config.values
  local settings = ai.get_provider_config(target.provider) or {}
  local model = (settings.models or {})[target.model]
  local window = type(model) == 'table' and model.context_size or settings.context_size
  local limit = window and (window - opts.max_tokens)
  local implementation = ai.get_provider and ai.get_provider(target.provider)
  if implementation and implementation.prompt_limit then
    local reported = await('model limits', 6500, function(done)
      implementation.prompt_limit(target.model, done, request)
    end)
    if type(reported) == 'number' then
      limit = math.min(limit or reported, reported)
    end
  end
  local bytes = math.min(opts.max_prompt_bytes, math.floor((limit or 8192) * opts.prompt_context_ratio * opts.prompt_chars_per_token))
  log().debug(('Budget: source=%s model=%s input_tokens=%s max_bytes=%d'):format(target.source, target.model, limit or 'unknown', bytes))
  return bytes
end

function M.complete(target, prompt, action, await, request)
  local logger = log()
  logger.info(('Request: source=%s provider=%s model=%s bytes=%d'):format(target.source, target.provider, target.model, #prompt))
  local expired = false
  local result = await(action, target.timeout + 2000, function(done)
    local ai = require 'ai-provider'
    request.status(action .. ' with ' .. target.model)
    if request.on_request_start then
      request.on_request_start(target.source, target.model)
    end
    ai.chat(target.provider, {
      source_id = target.source,
      prompt = prompt,
      max_tokens = config.values.max_tokens,
      stream = true,
      timeout = target.timeout,
      is_cancelled = function()
        return expired or request.is_cancelled()
      end,
      register_http_job = request.register_http_job,
      on_chunk = function(chunk)
        if not expired and request.on_chunk then
          request.on_chunk(chunk)
        end
      end,
      status_interval = config.values.spinner_interval,
      on_status = function(status)
        if expired then
          return
        end
        if status.phase == 'loading' or status.phase == 'thinking' or status.phase == 'routing' then
          request.status(action .. ' with ' .. target.model .. ' (' .. status.phase .. ')')
        elseif status.phase == 'generating' then
          request.status(action .. ' with ' .. target.model)
        end
      end,
      callback = function(text, meta)
        if type(text) ~= 'string' or not text:find '%S' then
          logger.warn('Empty or failed response for ' .. target.source .. ' status=' .. tostring(meta and meta.status))
          done(nil)
          return
        end
        logger.debug(('Response: source=%s model=%s bytes=%d'):format(target.source, meta and meta.used_model or target.model, #text))
        done((require('ai-commit.util').clean_message(text)))
      end,
    })
  end)
  expired = true
  return result
end

return M
