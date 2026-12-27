local http = require 'ai-provider.http'

-- Normalize Ollama NDJSON, OpenAI chat completions and Responses SSE.
return function(ctx, url, headers, body, done)
  local parts, meta, failure, complete = {}, {}, nil, false
  local function event(d)
    if failure or ctx.cancelled then
      return
    end
    if d.error or d.type == 'response.failed' or d.type == 'response.incomplete' or d.type == 'error' then
      failure = { kind = 'stream_error' }
      return
    end
    local response = d.response or d
    meta.model = response.model or meta.model
    meta.usage = response.usage or meta.usage
    if d.eval_count then
      meta.usage = { input_tokens = d.prompt_eval_count, output_tokens = d.eval_count }
      meta.load_ms = (d.load_duration or 0) / 1e6
      if (d.eval_duration or 0) > 0 then
        meta.tokens_per_second = d.eval_count * 1e9 / d.eval_duration
      end
    end
    local choice = (d.choices or {})[1] or {}
    local reason = choice.finish_reason or d.done_reason
    if reason == 'length' or reason == 'content_filter' then
      failure = { kind = reason }
      return
    end
    if d.done or d.done_marker or reason or d.type == 'response.completed' then
      complete = true
    end
    local msg = d.message or choice.delta or choice.message or {}
    local text = msg.content
    if d.type == 'response.output_text.delta' then
      text = d.delta
    end
    if not body.stream and response.output then
      for _, item in ipairs(response.output) do
        for _, piece in ipairs(item.content or {}) do
          if piece.type == 'output_text' then
            table.insert(parts, piece.text)
          end
        end
      end
    end
    if type(text) == 'string' and text ~= '' then
      table.insert(parts, text)
      ctx.progress('generating', text)
    elseif msg.thinking or msg.reasoning_content or (d.type or ''):find 'reasoning' then
      ctx.progress 'thinking'
    end
  end
  http.send(ctx, url, headers, body, body.stream and event or nil, function(data, err)
    if err then
      return done(nil, err)
    end
    if not body.stream and not pcall(event, data) then
      failure = { kind = 'invalid_response' }
    end
    if failure then
      return done(nil, failure)
    end
    if body.stream and not complete then
      return done(nil, { kind = 'interrupted' })
    end
    local text = table.concat(parts)
    if not text:find '%S' then
      return done(nil, { kind = 'empty' })
    end
    done(text, nil, meta)
  end)
end
