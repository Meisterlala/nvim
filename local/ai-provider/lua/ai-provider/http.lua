-- Feed headers and body through stdin, never through argv. Only structured
-- error categories (not response bodies or prompts) leave the transport.
local M = {}
local function quote(s)
  assert(not s:find '[\r\n%z]', 'Invalid curl config value')
  return '"' .. s:gsub('\\', '\\\\'):gsub('"', '\\"') .. '"'
end

local function decode(s)
  local ok, obj = pcall(vim.json.decode, s, { luanil = { object = true } })
  if ok and type(obj) == 'table' then
    return obj
  end
end

local function failure(status, body, retry, code)
  local kind = 'network'
  local data = status == 400 and decode(body)
  if data and type(data.error) == 'table' and data.error.code == 'model_not_supported' then
    return { kind = 'unsupported', status = status }
  end
  body = body:lower()
  if code == 28 then
    kind = 'timeout'
  elseif status == 401 then
    kind = 'auth'
  elseif body:find 'quota' or body:find 'premium_request' or status == 402 then
    kind = 'quota'
  elseif status == 429 then
    kind = 'rate'
  elseif status == 403 then
    kind = body:find 'account' and 'auth' or 'restricted'
  elseif status == 404 then
    kind = 'missing'
  elseif status >= 500 then
    kind = 'server'
  elseif body:find 'context' or body:find 'too many tokens' then
    kind = 'context'
  elseif status >= 400 then
    kind = 'rejected'
  elseif code == 0 then
    kind = 'invalid_response'
  end
  return { kind = kind, status = status, retry = retry }
end

function M.send(ctx, url, headers, body, on_event, done)
  local config = { 'url = ' .. quote(url), 'header = "Content-Type: application/json"' }
  for k, v in pairs(headers or {}) do
    table.insert(config, 'header = ' .. quote(k .. ': ' .. v))
  end
  if body then
    table.insert(config, 'data-binary = ' .. quote(vim.json.encode(body)))
  end
  local args = {
    'curl',
    '-q',
    '-sNi',
    '--suppress-connect-headers',
    '--proto',
    '=http,https',
    '--connect-timeout',
    tostring((ctx.connect or 3000) / 1000),
    '--max-time',
    tostring((ctx.timeout or 5000) / 1000),
    '--config',
    '-',
  }
  local status, retry, reading_headers = 0, nil, true
  local pending, lines, size, bad, proc = '', {}, 0, nil, nil
  local function line(s)
    s = s:gsub('\r$', '')
    if reading_headers then
      local n = s:match '^HTTP/%S+ (%d+)'
      if n then
        status = tonumber(n)
      end
      local after = s:lower():match '^retry%-after:%s*(.+)'
      if after then
        local seconds = tonumber(after)
        if not seconds then
          local ok, timestamp = pcall(vim.fn.strptime, '%a, %d %b %Y %H:%M:%S GMT', after)
          if ok and timestamp > 0 then
            seconds = timestamp - vim.fn.strptime('%Y-%m-%d %H:%M:%S', os.date '!%Y-%m-%d %H:%M:%S')
          end
        end
        if seconds then
          retry = math.max(1, seconds) * 1000
        end
      end
      if s == '' and status >= 200 then
        reading_headers = false
      end
    elseif status == 200 and on_event then
      if s == '' or s:match '^:' or s:match '^event:' or s:match '^id:' then
        return
      end
      s = s:gsub('^data:%s*', '')
      if s == '[DONE]' then
        on_event { done_marker = true }
        return
      end
      local event = decode(s)
      if event then
        on_event(event)
      else
        bad = { kind = 'invalid_response' }
      end
    else
      table.insert(lines, s)
    end
  end
  local function consume(chunk)
    if ctx.cancelled or bad then
      return
    end
    local text = pending .. chunk
    local pos = 1
    while true do
      local i = text:find('\n', pos, true)
      if not i then
        break
      end
      if not pcall(line, text:sub(pos, i - 1)) then
        bad = { kind = 'invalid_response' }
        break
      end
      pos = i + 1
    end
    pending = text:sub(pos)
  end
  local ok, job = pcall(
    vim.system,
    args,
    {
      stdin = table.concat(config, '\n') .. '\n',
      stderr = false,
      stdout = function(_, chunk)
        if not chunk or ctx.cancelled then
          return
        end
        size = size + #chunk
        if size > 16 * 1024 * 1024 then
          bad = { kind = 'too_large' }
          if proc then
            proc:kill(15)
          end
        else
          vim.schedule(function()
            consume(chunk)
          end)
        end
      end,
    },
    vim.schedule_wrap(function(result)
      if ctx.cancelled then
        return
      end
      ctx.job = nil
      if pending ~= '' then
        consume '\n'
      end
      local text = table.concat(lines, '\n')
      if bad then
        done(nil, bad)
      elseif result.code ~= 0 or status ~= 200 then
        done(nil, failure(status, text, retry, result.code))
      elseif on_event then
        done(true)
      else
        local data = decode(text)
        if data then
          done(data)
        else
          done(nil, { kind = 'invalid_response' })
        end
      end
    end)
  )
  if not ok then
    done(nil, { kind = 'transport' })
    return
  end
  proc, ctx.job = job, job
end

function M.cancel(ctx)
  ctx.cancelled = true
  if ctx.job then
    pcall(ctx.job.kill, ctx.job, 15)
  end
  if ctx.detach then
    ctx.detach()
  end
end

-- Subscribers own cancellation, not the underlying shared operation.
function M.shared(owner, key, ctx, start, done)
  local group = owner[key]
  if not group then
    group = { waiters = {}, connect = ctx.connect }
    owner[key] = group
  end
  group.waiters[ctx] = done
  ctx.detach = function()
    group.waiters[ctx] = nil
    if not next(group.waiters) and owner[key] == group then
      owner[key] = nil
      M.cancel(group)
    end
  end
  if group.started then
    return
  end
  group.started = true
  local function finish(value, err)
    if owner[key] ~= group then
      return
    end
    owner[key] = nil
    for client, callback in pairs(group.waiters) do
      client.detach = nil
      if not client.cancelled then
        local ok = pcall(callback, value, err)
        if not ok then
          vim.notify('AI Provider: async callback failed', vim.log.levels.ERROR)
        end
      end
    end
  end
  if not pcall(start, group, finish) then
    finish(nil, { kind = 'adapter' })
  end
end
return M
