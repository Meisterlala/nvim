-- nvim --headless -u NONE -l local/ai-provider/scripts/test.lua
vim.opt.rtp:append(vim.fn.getcwd() .. '/local/ai-provider')
local ai = require 'ai-provider'
local storage = require 'ai-provider.storage'
local tmp = vim.fn.tempname()
local function wait(fn)
  assert(vim.wait(2000, fn, 2), 'timeout')
end
local function target(id)
  return { provider = 'fake', model = id }
end
local paid, free, localmodel = target 'paid', target 'free', target 'local'
local discover, execute, auth_count, discoveries
local models = {
  paid = { model = 'paid', billing = 'metered', limits = { context = 32768, output = 4096 } },
  free = { model = 'free', billing = 'free', limits = { input = 8192, output = 1024 } },
  ['local'] = { model = 'local', billing = 'local', limits = { context = 4096 } },
  blocked = { model = 'blocked', reason = 'disabled by policy' },
}
local function adapter()
  return {
    discover = function(ctx, done)
      discoveries = discoveries + 1
      return discover(ctx, done)
    end,
    execute = function(ctx, done)
      execute(ctx, done)
    end,
    invalidate = function()
      auth_count = auth_count + 1
    end,
  }
end
local opts = {
  legacy = tmp .. '/unused',
  data_dir = tmp,
  cache_dir = tmp .. '/cache',
  cache = { persist = false },
  defaults = { targets = { paid, free, localmodel } },
  providers = { fake = { adapter = adapter } },
  consumers = { a = { name = 'Alpha' }, b = { name = 'Beta' } },
  routing = { timeout = 1000, max_cooldown = 50 },
}
local function setup()
  auth_count, discoveries = 0, 0
  discover = function(_, done)
    done(vim.deepcopy(models))
  end
  ai.setup(opts)
end
local function request(extra)
  local result
  local handle = ai.request(vim.tbl_extend('force', {
    consumer = 'a',
    prompt = 'hello',
    on_complete = function(r)
      assert(not result)
      result = r
    end,
  }, extra or {}))
  return function()
    wait(function()
      return result ~= nil
    end)
    return result
  end, handle
end
local function run(extra)
  local result = request(extra)
  return result()
end
local function routing()
  setup()
  local calls = {}
  execute = function(ctx, done)
    table.insert(calls, ctx.model.model)
    done 'ok'
    done 'duplicate'
  end
  assert(run().text == 'ok' and #calls == 1 and discoveries == 1)
  local budgets, events = {}, {}
  execute = function(ctx, done)
    if ctx.model.model == 'paid' then
      ctx.progress('generating', 'partial')
      vim.defer_fn(function()
        done(nil, { kind = 'quota', retry = 5000 })
      end, 50)
    else
      ctx.progress('generating', 'new')
      done 'new'
    end
  end
  local r = run {
    prepare = function(b)
      table.insert(budgets, b)
      return { prompt = 'text' }
    end,
    on_stream = function(e)
      table.insert(events, e.text or e.type)
    end,
  }
  assert(r.ok and #r.attempts == 2 and discoveries == 1)
  assert(budgets[1].input_bytes > budgets[2].input_bytes and budgets[2].input_tokens == math.floor((8192 - 64) * 0.8))
  assert(table.concat(events, ',') == 'reset,partial,reset,new', vim.inspect(events))
  assert(run().attempts[1].error.kind == 'cooldown')
  setup()
  execute = function(ctx, done)
    if auth_count == 0 then
      done(nil, { kind = 'auth' })
    else
      done 'authorized'
    end
  end
  assert(run().text == 'authorized' and auth_count == 1)
  setup()
  execute = function(_, done)
    done(nil, { kind = 'network' })
  end
  r = run()
  assert(not r.ok and #r.attempts == 3 and r.attempts[2].error.kind == 'cooldown')
  vim.wait(60)
  local probe
  execute = function(_, done)
    probe = done
  end
  local first = request()
  wait(function()
    return probe
  end)
  assert(not run().ok)
  probe 'recovered'
  assert(first().ok)
  execute = function(_, done)
    done 'back'
  end
  assert(#run().attempts == 1)
  setup()
  local pending
  discover = function(_, done)
    pending = done
  end
  local one, cancel = request()
  local two = request()
  wait(function()
    return pending
  end)
  cancel:cancel()
  pending(models)
  assert(one().error.kind == 'cancelled' and two().ok and discoveries == 1)
  local late
  execute = function(_, done)
    late = done
  end
  local get, abort = request()
  wait(function()
    return late
  end)
  abort:cancel()
  late 'ignored'
  assert(get().error.kind == 'cancelled')
  opts.routing.first = 10
  setup()
  execute = function(ctx, done)
    if ctx.model.model == 'free' then
      done 'after timeout'
    end
  end
  assert(run().text == 'after timeout')
  opts.routing.first = nil
  opts.routing.timeout = 30
  setup()
  execute = function() end
  assert(run().error.kind == 'deadline')
  opts.routing.timeout = 1000
  setup()
  assert(run({
    prepare = function()
      error 'bad consumer'
    end,
  }).error.kind == 'invalid_request')
  assert(run({ requirements = { vision = true } }).error.kind == 'unsupported')
end
local function preferences()
  local path = tmp .. '/old.json'
  local cfg = { legacy = path, data_dir = tmp .. '/migration', providers = {}, defaults = opts.defaults }
  storage.write(path, { default_provider = 'fake', fake = { model = 'paid' }, sources = { ['ai-commit-message'] = { provider = 'fake', model = 'default' } } })
  local store = storage.open(cfg)
  assert(store.get('ai-commit.message').targets[1].model == 'paid')
  local other = storage.open(cfg)
  store.set('a', { targets = { free } })
  assert(not pcall(other.set, 'b', { targets = { paid } }))
  assert(storage.open(cfg).get('a').targets[1].model == 'free')
  assert(not pcall(store.set, 'a', { targets = { free, free } }))
  -- An empty consumer override inherits the default and remains editable.
  storage.write(cfg.data_dir .. '/preferences.json', {
    version = 2,
    default = { targets = { paid } },
    consumers = { a = { targets = {} } },
  })
  local inherited = storage.open(cfg)
  assert(inherited.get('a').targets[1].model == 'paid')
  inherited.set('a', nil)
  assert(storage.open(cfg).get('a').targets[1].model == 'paid')
  vim.fn.writefile({ '{' }, cfg.data_dir .. '/preferences.json')
  assert(not pcall(storage.open, cfg))
end
local function dashboard()
  setup()
  ai.refresh()
  local api = vim.api
  local function line(pattern)
    for i, text in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
      if text:find(pattern, 1, true) then
        api.nvim_win_set_cursor(0, { i, 0 })
        return text
      end
    end
    error(pattern .. ' not found: ' .. vim.inspect(api.nvim_buf_get_lines(0, 0, -1, false)))
  end
  local function press(k)
    vim.fn.maparg(k, 'n', false, true).callback()
  end
  local tabs = #api.nvim_list_tabpages()
  ai.open { consumer = 'a' }
  ai.open { consumer = 'a' }
  assert(#api.nvim_list_tabpages() == tabs + 1)
  line 'Overrides (0)'
  line 'Global Default (2)'
  line 'Alpha'
  press '<CR>'
  press 'J'
  local function saved()
    return storage.read(tmp .. '/preferences.json')
  end
  assert(saved().consumers.a.targets[1].model == 'free' and saved().default.targets[1].model == 'paid')
  press 'u'
  press 'u'
  assert(not saved().consumers.a)
  press '<C-r>'
  line 'Alpha'
  press 'y'
  line 'Beta'
  press 'p'
  press 'd'
  line 'paid'
  press 'd'
  assert(#saved().consumers.a.targets == 2 and #saved().consumers.b.targets == 3)
  press 'a'
  line 'paid'
  press '<CR>'
  assert(#saved().consumers.a.targets == 3)
  press '2'
  line 'Alpha#'
  line 'paid'
  press '<CR>'
  line 'Compatibility'
  press '3'
  line 'Alpha'
  press 'e'
  line 'fallback '
  press '<CR>'
  assert(saved().consumers.a.fallback == false)
  press '4'
  line 'Available'
  press '5'
  line 'No requests'
  press 'q'
  assert(#api.nvim_list_tabpages() == tabs)
end
local function filters()
  setup()
  local ftmp = vim.fn.tempname()
  local fopts = vim.deepcopy(opts)
  fopts.data_dir, fopts.legacy, fopts.cache_dir = ftmp, ftmp .. '/unused', ftmp .. '/cache'
  fopts.defaults = { targets = { paid } }
  ai.setup(fopts)
  ai.refresh()
  ai.open { page = 'models' }
  local api = vim.api
  local function line(pattern)
    for i, text in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
      if text:find(pattern, 1, true) then
        api.nvim_win_set_cursor(0, { i, 0 })
        return text
      end
    end
    error(pattern .. ' not found: ' .. vim.inspect(api.nvim_buf_get_lines(0, 0, -1, false)))
  end
  local function press(k)
    vim.fn.maparg(k, 'n', false, true).callback()
  end
  line '4/4 entries'
  press 'f'
  line '4 of 4 models match'
  line 'Billing'
  line '○ free'
  press '<CR>'
  line '1 of 4 models match'
  press '<Esc>'
  line '1/4 entries · sort: provider · filter: billing: free'
  line 'free'
  press 'f'
  press 'c'
  line '4 of 4 models match'
  press '<Esc>'
  line '4/4 entries'
  line 'blocked'
  press 'f'
  line '○ Unsupported'
  press '<CR>'
  line '1 of 4 models match'
  press '<Esc>'
  line '1/4 entries · sort: provider · filter: status: unsupported'
  press '<Esc>'
  line '4/4 entries'
  line 'fake/free'
  press 'y'
  press '3'
  line 'Alpha'
  assert(vim.fn.maparg('P', 'n', false, true).callback == nil)
  press 'p'
  local saved = storage.read(ftmp .. '/preferences.json')
  assert(#saved.consumers.a.targets == 2 and saved.consumers.a.targets[2].model == 'free')
  press 'q'
  vim.fn.delete(ftmp, 'rf')
end

local function offline()
  setup()
  ai.setup { data_dir = tmp, legacy = tmp .. '/unused', cache = { persist = false }, providers = { ['llama-cpp'] = { adapter = adapter } } }
  ai.refresh()
  local online = discover
  discover = function(_, done)
    done(nil, { kind = 'network' })
  end
  local function rows()
    ai.open { page = 'models' }
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  end
  local offline_rows = rows()
  assert(not offline_rows:find('llama-cpp/', 1, true), offline_rows)
  discover = online
  assert(rows():find('llama-cpp/free', 1, true))
  vim.fn.maparg('q', 'n', false, true).callback()
end

local ok, err = xpcall(function()
  routing()
  preferences()
  dashboard()
  filters()
  offline()
end, debug.traceback)
vim.fn.delete(tmp, 'rf')
assert(ok, err)
print 'ai-provider tests passed'
