-- Loopback only. Exercise the real curl transport, including fragmented streams.
vim.opt.rtp:append(vim.fn.getcwd() .. '/local/ai-provider')
local uv = vim.uv
local server = assert(uv.new_tcp())
assert(server:bind('127.0.0.1', 0))
local url = 'http://127.0.0.1:' .. server:getsockname().port
local prompt = 'test "quotes"\n$HOME `shell` \\ λ\nend'
local routes = {
  ['/api/tags'] = '{"models":[{"name":"fixture","digest":"a1"}]}',
  ['/api/show'] = '{"model_info":{"general.architecture":"test","test.context_length":32768},"capabilities":["completion","thinking"]}',
  ['/api/chat'] = '{"message":{"content":"ok"}}\n{"done":true,"eval_count":1}\n',
  ['/v1/models'] = '{"data":[{"id":"fixture"}]}',
  ['/v1/chat/completions'] = 'data: {"choices":[{"delta":{"content":"ok"}}]}\r\n\r\ndata: [DONE]\r\n\r\n',
  ['/broken'] = 'data: {"choices":[{"delta":{"content":"partial"}}]}\n',
  ['/rate'] = '{"message":"rate"}',
  ['/unsupported'] = '{"error":{"code":"model_not_supported"}}',
}
local calls = {}
assert(server:listen(16, function()
  local client = assert(uv.new_tcp())
  server:accept(client)
  local raw = ''
  client:read_start(function(_, chunk)
    if not chunk then
      return
    end
    raw = raw .. chunk
    local headers, body = raw:match '^(.-)\r\n\r\n(.*)$'
    if not headers or #body < tonumber(headers:lower():match 'content%-length: (%d+)' or 0) then
      return
    end
    client:read_stop()
    local path = assert(headers:match '^%u+ (%S+)')
    calls[path] = (calls[path] or 0) + 1
    if path == '/api/chat' or path == '/v1/chat/completions' then
      assert(vim.json.decode(body).messages[1].content == prompt)
    end
    local payload = assert(routes[path], path)
    local status = path == '/rate' and '429 Too Many Requests\r\nRetry-After: 6' or '200 OK'
    if path == '/unsupported' then
      status = '400 Bad Request'
    end
    client:write('HTTP/1.1 ' .. status .. '\r\nContent-Length: ' .. #payload .. '\r\n\r\n' .. payload:sub(1, 8))
    vim.schedule(function()
      client:write(payload:sub(9), function()
        client:close()
      end)
    end)
  end)
end))
local function wait(f)
  assert(vim.wait(3000, f, 2), 'timeout')
end
local ai = require 'ai-provider'
local temp = vim.fn.tempname()
for _, id in ipairs { 'ollama', 'llama-cpp' } do
  vim.env.LLAMA_CPP_ENDPOINT = nil
  vim.env.LLAMA_CPP_API_KEY = nil
  local opts = {
    defaults = { targets = { { provider = id, model = 'fixture' } } },
    providers = { [id] = { endpoint = url } },
    legacy = temp .. '/unused',
    data_dir = temp,
    cache_dir = temp .. '/cache',
  }
  ai.setup(opts)
  local result
  ai.request {
    consumer = 'test',
    prompt = prompt,
    on_complete = function(r)
      result = r
    end,
  }
  wait(function()
    return result
  end)
  assert(result.text == 'ok', vim.inspect(result))
  if id == 'ollama' then
    assert(ai.catalog()[1].window == 32768)
    vim.wait(250)
    ai.setup(opts)
    assert(ai.catalog()[1].window == 32768 and calls['/api/show'] == 1)
  end
end
local generate = require 'ai-provider.generate'
for path, kind in pairs { ['/broken'] = 'interrupted', ['/rate'] = 'rate', ['/unsupported'] = 'unsupported' } do
  local failure
  generate({ progress = function() end }, url .. path, {}, { stream = true }, function(_, err)
    failure = err
  end)
  wait(function()
    return failure
  end)
  assert(failure.kind == kind, vim.inspect(failure))
  if kind == 'rate' then
    assert(failure.retry == 6000)
  end
end
server:close()
vim.wait(220)
vim.fn.delete(temp, 'rf')
print 'ai-provider HTTP tests passed'
