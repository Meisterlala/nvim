local M = {}

function M.read(path)
  if vim.fn.filereadable(path) == 0 then
    return
  end
  local ok, value = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), '\n'), { luanil = { object = true } })
  end)
  if ok and type(value) == 'table' then
    return value
  end
  return false
end

function M.write(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), 'p', 448)
  local tmp = path .. '.' .. vim.fn.getpid() .. '.tmp'
  assert(vim.fn.writefile({ vim.json.encode(data) }, tmp, 'b') == 0)
  assert(vim.uv.fs_chmod(tmp, 384))
  assert(vim.uv.fs_rename(tmp, path))
end

local function valid(list)
  assert(type(list) == 'table' and vim.islist(list.targets), 'Expected ordered targets')
  local seen = {}
  for _, t in ipairs(list.targets) do
    assert(type(t.provider) == 'string' and t.provider ~= '' and type(t.model) == 'string' and t.model ~= '')
    assert(not t.preset or type(t.preset) == 'string')
    local key = M.key(t)
    assert(not seen[key], 'Duplicate target')
    seen[key] = true
  end
  for _, k in ipairs { 'stream', 'fallback', 'recovery' } do
    assert(list[k] == nil or type(list[k]) == 'boolean', 'Invalid ' .. k)
  end
  for _, k in ipairs { 'timeout', 'first', 'idle', 'max_attempts' } do
    if list[k] ~= nil then
      assert(type(list[k]) == 'number' and list[k] > 0 and list[k] % 1 == 0, 'Invalid ' .. k)
    end
  end
end

function M.key(t)
  return table.concat({ t.provider, t.model, t.preset or '' }, '\0')
end

local function validate(data)
  assert(data.version == 2 and type(data.consumers) == 'table', 'Invalid AI Provider preferences')
  valid(data.default)
  for _, list in pairs(data.consumers) do
    valid(list)
  end
  return data
end

local function migrate(old, opts)
  local data = { version = 2, default = vim.deepcopy(opts.defaults), consumers = {} }
  local function resolve(provider, model)
    local cfg = opts.providers[provider] or {}
    if not model or model == 'default' then
      model = (old[provider] or {}).model
    end
    if not model or model == 'default' then
      model = cfg.default_model
    end
    local target = { provider = provider, model = model }
    for id, presets in pairs(cfg.presets or {}) do
      for name in pairs(presets) do
        if id .. ' ' .. name == model then
          target.model, target.preset = id, name
        end
      end
    end
    return { targets = { target } }
  end
  if old.default_provider then
    data.default = resolve(old.default_provider)
  end
  local names = { ['ai-commit-message'] = 'ai-commit.message', ['ai-commit-summarize'] = 'ai-commit.summary', ['ai-commit-refine'] = 'ai-commit.refine' }
  for id, source in pairs(old.sources or {}) do
    data.consumers[names[id] or id] = resolve(source.provider, source.model)
  end
  return validate(data)
end

-- The old file remains untouched as the backup. Only the new file is ever written.
function M.open(opts)
  local path = opts.data_dir .. '/preferences.json'
  local base = M.read(path)
  local store = { undo = {}, redo = {} }
  local function commit(next_data)
    validate(next_data)
    local lock = path .. '.lock'
    vim.fn.mkdir(opts.data_dir, 'p', 448)
    local fd = assert(vim.uv.fs_open(lock, 'wx', 384), 'Preferences locked: ' .. lock)
    vim.uv.fs_close(fd)
    local ok, err = pcall(function()
      assert(vim.deep_equal(M.read(path), base), 'Preferences changed in another instance; reopen Neovim before editing')
      M.write(path, next_data)
      store.data, base = next_data, vim.deepcopy(next_data)
    end)
    vim.uv.fs_unlink(lock)
    if not ok then
      error(err)
    end
  end
  if base == nil then
    local old = M.read(opts.legacy)
    assert(old ~= false, 'Unreadable legacy AI Provider preferences')
    store.data = migrate(old or {}, opts)
    if old then
      commit(store.data)
    end
  else
    assert(pcall(validate, base), 'Invalid preferences; restore or move ' .. path .. ' and restart Neovim')
    store.data = vim.deepcopy(base)
  end
  -- An empty consumer list means inheritance, not a configured override.
  for id, list in pairs(store.data.consumers) do
    if #list.targets == 0 then
      store.data.consumers[id] = nil
    end
  end
  function store.get(id)
    local list = store.data.consumers[id]
    if list and #list.targets > 0 then
      return list
    end
    return store.data.default
  end
  function store.set(id, list)
    local prev, next_data = store.data, vim.deepcopy(store.data)
    if id == 'default' then
      next_data.default = list or vim.deepcopy(opts.defaults)
    else
      next_data.consumers[id] = list
    end
    commit(next_data)
    table.insert(store.undo, prev)
    if #store.undo > 100 then
      table.remove(store.undo, 1)
    end
    store.redo = {}
  end
  function store.history(redo)
    local from, to = store.undo, store.redo
    if redo then
      from, to = to, from
    end
    if not from[1] then
      return
    end
    local prev = store.data
    commit(from[#from])
    table.remove(from)
    table.insert(to, prev)
  end
  return store
end
return M
