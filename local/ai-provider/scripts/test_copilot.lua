-- Offline Copilot fixtures; no credentials or network access required.
vim.opt.rtp:append(vim.fn.getcwd() .. '/local/ai-provider')
local root = vim.fn.tempname()
vim.env.XDG_CONFIG_HOME = root
require('ai-provider.storage').write(root .. '/github-copilot/apps.json', { ['github.com:fixture'] = { oauth_token = 'not-a-token' } })
local ai = require 'ai-provider'
local http = require 'ai-provider.http'
local tokens, discovery, attempts = 0, 0, {}
local function model(id, price, route)
  return {
    id = id,
    capabilities = { type = 'chat', limits = { max_output_tokens = 4096, max_prompt_tokens = 64000 }, supports = { streaming = true } },
    supported_endpoints = { route },
    billing = { token_prices = { default = { input_price = price, output_price = price } } },
  }
end
local paid = model('new-chat', 1, '/chat/completions')
local free = model('new-free', 0, '/responses')
local disabled = model('disabled', 0, '/responses')
disabled.policy = false
local catalog = { paid, free, disabled, { id = 'other', capabilities = { type = 'embeddings' } }, model('gpt-4o-mini-2024-07-18', 0, '/chat/completions') }
function http.send(_, url, headers, body, event, done)
  if url:find('copilot_internal', 1, true) then
    tokens = tokens + 1
    return done { token = 'fake', expires_at = os.time() + 1000 }
  end
  assert(headers.Authorization == 'Bearer fake')
  if url:match '/models$' then
    discovery = discovery + 1
    return done { data = catalog }
  end
  table.insert(attempts, body.model)
  if url:match '/chat/completions$' then
    assert(body.messages[1].content == 'test')
    if tokens == 1 then
      return done(nil, { kind = 'auth', status = 401 })
    end
    return done(nil, { kind = 'quota', status = 429 })
  end
  assert(url:match '/responses$' and body.input[1].content == 'test')
  event { type = 'response.output_text.delta', delta = 'complete' }
  event { type = 'response.completed', response = { model = 'new-free', usage = { output_tokens = 1 } } }
  done(true)
end
ai.setup {
  data_dir = root,
  legacy = root .. '/unused',
  cache = { persist = false },
  providers = { copilot = {} },
  defaults = { targets = {
    { provider = 'copilot', model = 'new-chat' },
    { provider = 'copilot', model = 'new-free' },
  } },
}
local function run()
  local result
  ai.request {
    consumer = 'test',
    prompt = 'test',
    on_complete = function(r)
      result = r
    end,
  }
  assert(vim.wait(1000, function()
    return result
  end))
  assert(result.text == 'complete' and result.meta.usage.output_tokens == 1, vim.inspect(result))
end
run()
run()
assert(tokens == 2 and discovery == 1 and table.concat(attempts, ',') == 'new-chat,new-chat,new-free,new-free')
local seen = {}
for _, m in ipairs(ai.catalog()) do
  seen[m.model] = m
end
assert(seen.other.reason and seen.disabled.reason and seen['copilot-utility-small'].actual)
assert(seen['new-free'].billing == 'free' and seen['new-chat'].billing == 'metered' and not seen['new-chat'].verified)
assert(seen['new-free'].limits.input == 64000)
vim.fn.delete(root, 'rf')
print 'ai-provider Copilot fixtures passed'
