local config = require 'ai-commit.config'
local log = require('ai-commit.log').get
local M = {}

function M.select_model()
  require('ai-provider').open { consumer = config.message_source_id }
end

function M.select_summary_model()
  require('ai-provider').open { consumer = config.summary_source_id }
end

function M.select_refinement_model()
  require('ai-provider').open { consumer = config.refine_source_id }
end

function M.complete(source, build, action, await, request)
  local opts = config.values
  request.calls = (request.calls or 0) + 1
  return await(action, nil, function(done)
    request.handle = require('ai-provider').request {
      consumer = source,
      max_output_tokens = opts.max_tokens,
      max_input_bytes = opts.max_prompt_bytes,
      context_ratio = opts.prompt_context_ratio,
      chars_per_token = opts.prompt_chars_per_token,
      prepare = function(budget)
        local text = build(budget.input_bytes)
        if text then
          return { prompt = text }
        end
      end,
      on_status = function(event)
        request.status(action .. ' with ' .. event.provider .. '/' .. event.model .. (event.phase == 'generating' and '' or ' (' .. event.phase .. ')'))
      end,
      on_stream = function(event)
        if event.type == 'reset' then
          if request.on_reset then
            request.on_reset()
          end
        elseif request.on_chunk then
          request.on_chunk(event.text)
        end
      end,
      on_complete = function(result)
        if not result.ok then
          log().warn(('Request failed: consumer=%s reason=%s'):format(source, result.error.kind))
          return done(nil)
        end
        done((require('ai-commit.util').clean_message(result.text)))
      end,
    }
  end)
end

return M
