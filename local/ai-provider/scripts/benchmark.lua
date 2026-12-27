-- nvim --headless -u NONE -l local/ai-provider/scripts/benchmark.lua
vim.opt.rtp:append(vim.fn.getcwd() .. '/local/ai-provider')
local function clock()
  return vim.uv.hrtime() / 1e6
end
local models = {}
for i = 1, 500 do
  local id = 'fixture-' .. i
  models[id] = { model = id, billing = 'local', limits = { context = 32768, output = 1024 } }
end
local opts = {
  legacy = vim.fn.tempname(),
  data_dir = vim.fn.tempname(),
  cache = { persist = false },
  defaults = { targets = { { provider = 'fake', model = 'fixture-1' } } },
  providers = {
    fake = {
      adapter = function()
        return {
          discover = function(_, done)
            done(models)
          end,
          execute = function(_, done)
            done 'ok'
          end,
        }
      end,
    },
  },
}
local start = clock()
local ai = require 'ai-provider'
ai.setup(opts)
local setup = clock() - start
ai.refresh()
local function request()
  local done
  ai.request {
    consumer = 'test',
    prompt = 'hi',
    on_complete = function(result)
      assert(result.ok)
      done = true
    end,
  }
  assert(vim.wait(100, function()
    return done
  end, 1))
end
request()
start = clock()
for _ = 1, 100 do
  request()
end
local route = (clock() - start) / 100
start = clock()
ai.open()
local initial = clock() - start
local function press(k)
  vim.fn.maparg(k, 'n', false, true).callback()
end
press '2'
local input = vim.fn.input
vim.fn.input = function()
  return 'fixture- #available'
end
start = clock()
for _ = 1, 20 do
  press 'f'
end
local filter = (clock() - start) / 20
vim.fn.input = input
press 'q'
print(('setup %.2fms | cached request %.3fms | overview %.2fms | filter 500 models %.2fms'):format(setup, route, initial, filter))
