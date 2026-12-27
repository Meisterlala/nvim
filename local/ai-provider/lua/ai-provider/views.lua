local key = require('ai-provider.storage').key
local catalog = require 'ai-provider.catalog'
local M = {}
local function sorted(t)
  local ids = vim.tbl_keys(t)
  table.sort(ids)
  return ids
end
local function tokens(n)
  if not n then
    return '—'
  end
  return n >= 1024 and ('%gk'):format(math.floor(n / 1024 * 10) / 10) or tostring(n)
end
local function name(m)
  return m.model .. (m.preset and ' · ' .. m.preset or '')
end
local function badge(m)
  if m.reason then
    return '×'
  elseif m.cool then
    return '◷'
  elseif m.loaded then
    return '◆'
  else
    return '●'
  end
end
local function style(m)
  if m.reason then
    return 'Comment'
  elseif m.cool then
    return 'DiagnosticWarn'
  elseif m.loaded then
    return 'DiagnosticOk'
  end
end
local function consumer(s, id)
  if id == 'default' then
    return 'Global default'
  end
  local info = s.consumers[id] or {}
  return (info.group and info.group .. ' / ' or '') .. (info.name or id)
end
local function cell(str, width)
  local n = vim.fn.strdisplaywidth(str)
  if n > width then
    return vim.fn.strcharpart(str, 0, width - 1) .. '…'
  end
  return str .. string.rep(' ', width - n)
end
local function readable(v)
  if v == nil then
    return 'unknown'
  end
  if type(v) == 'boolean' then
    return v and 'yes' or 'no'
  end
  return tostring(v)
end

local function provider_issue(p)
  if not p then
    return 'Provider not configured'
  elseif p.pending.discover or not p.checked then
    return 'Awaiting provider check'
  elseif p.error then
    return 'Provider unavailable: ' .. p.error.kind
  end
end

local function inventory(s)
  local list = catalog.list(s)
  local map = {}
  local clock = vim.uv.hrtime() / 1e6
  for _, m in ipairs(list) do
    local id = key(m)
    map[id] = m
    m.provider_issue = provider_issue(s.providers[m.provider])
    m.reason = m.provider_issue or m.reason
    m.users = {}
    m.calls = 0
    m.ok = 0
    m.ms = 0
    for _, scope in ipairs { m.provider, id, m.provider .. ':billing:' .. m.billing } do
      local h = s.health[scope]
      if h and (h.owner or h.until_ms > clock) then
        m.cool = h.kind
      end
    end
  end
  local ids = sorted(s.consumers)
  table.insert(ids, 'default')
  for _, id in ipairs(ids) do
    for i, t in ipairs(s.store.get(id).targets) do
      local m = map[key(t)]
      if m then
        table.insert(m.users, { id = id, index = i, label = (s.consumers[id] or {}).name or id })
      end
    end
  end
  for _, event in ipairs(s.activity) do
    for _, a in ipairs(event.attempts) do
      local m = map[key(a)]
      if m and (not a.error or a.error.kind ~= 'cooldown') then
        m.calls = m.calls + 1
        m.ms = m.ms + a.ms
        m.last = m.last or event.time
        if not a.error then
          m.ok = m.ok + 1
        end
      end
    end
  end
  -- Keep failure details in the consumer map, never in the Copilot picker.
  local visible = vim.tbl_filter(function(m)
    return not m.provider_issue and not m.hidden and (m.provider ~= 'copilot' or not m.reason)
  end, list)
  return visible, map, ids
end

local function section(v, add, id, title, count)
  local uid = 'section:' .. id
  local folded = v.fold[uid]
  local suffix = count ~= nil and (' (%d)'):format(count) or ''
  add(('  %s %s%s'):format(folded and '▸' or '▾', title, suffix), 'AIProviderSection', { uid = uid, section = true, toggle = uid })
  return folded
end

local function providers(v, add, compact)
  local s = v.s
  local names = sorted(s.providers)
  if section(v, add, 'providers', 'Providers', #names) then
    return
  end
  for _, id in ipairs(names) do
    local p = s.providers[id]
    local count = 0
    for _, m in pairs(not provider_issue(p) and p.models or {}) do
      if not m.hidden and (id ~= 'copilot' or not m.reason) then
        count = count + 1
      end
    end
    local status = p.pending.discover and 'Refreshing…'
      or p.error and ('Failed: ' .. p.error.kind)
      or p.checked and 'Available'
      or p.updated and 'Cached'
      or 'Unchecked'
    local fold = 'provider:' .. id
    local folded = v.fold[fold]
    local row = { uid = 'provider:' .. id, provider = id, toggle = fold }
    local marker = p.error and '×' or p.checked and '●' or '○'
    local prefix = compact and ('  ' .. marker) or ('  ' .. (folded and '▸' or '▾') .. ' ' .. marker)
    add(
      ('%s %-12s  %3d models   %-19s %s'):format(prefix, id, count, status, p.latency and ('%.0f ms'):format(p.latency) or ''),
      p.error and 'DiagnosticWarn' or 'Normal',
      row
    )
    if not compact and not folded then
      add('      Catalog    ' .. (p.updated and os.date('%Y-%m-%d %H:%M:%S', p.updated) or 'Not cached'), 'Comment', row)
      add(('      Resolution %d cache hits · %d misses'):format(p.hits, p.misses), 'Comment', row)
      if p.loaded and os.time() - p.loaded_at < p.loaded_ttl then
        add('      Loaded     ' .. table.concat(sorted(p.loaded), ', '), 'Comment', row)
      end
      if id == 'copilot' then
        add(
          '      Auth       '
            .. (p.error and p.error.kind == 'auth' and 'Check GitHub Copilot sign-in' or p.checked and not p.error and 'Authenticated' or 'Not confirmed'),
          'Comment',
          row
        )
      end
      for scope, h in pairs(s.health) do
        if scope == id or vim.startswith(scope, id .. '\0') or vim.startswith(scope, id .. ':billing:') then
          local seconds = math.max(0, math.ceil((h.until_ms - vim.uv.hrtime() / 1e6) / 1000))
          add(
            ('      %s · %s · %s'):format(scope:gsub('%z', ' '), h.kind, seconds > 0 and seconds .. 's cooldown' or 'probe on next request'),
            'DiagnosticWarn',
            row
          )
        end
      end
      add ''
    end
  end
end

local fields = { 'fallback', 'timeout', 'first', 'idle', 'recovery', 'stream', 'max_attempts' }
local function consumers(v, add, compact, map, ids)
  local s = v.s
  if v.choosing then
    add('  Assign ' .. name(v.choosing) .. ' · Enter inserts before a target or appends on a heading · Esc cancels', 'DiagnosticInfo')
  end
  if compact then
    if section(v, add, 'consumers', 'Consumers', #ids) then
      return
    end
    for _, id in ipairs(ids) do
      local list = s.store.get(id)
      local label = consumer(s, id)
      local row = { uid = 'consumer:' .. id, id = id }
      local t = list.targets[1]
      local primary = t and (t.provider .. '/' .. name(t)) or 'No targets'
      local inherited = id ~= 'default' and not s.store.data.consumers[id]
      local left = '  ' .. cell(label, math.min(34, math.floor(v.width * 0.43))) .. '  '
      local label_span = { 2, 2 + #label, 'Function' }
      if inherited then
        add(left .. 'Default', nil, row, { label_span, { #left, #left + 7, 'Comment' } })
      else
        add(left .. primary .. (#list.targets > 1 and '   +' .. (#list.targets - 1) or ''), nil, row, { label_span })
      end
    end
    return
  end
  local overrides, inherited = {}, {}
  for _, id in ipairs(ids) do
    if id ~= 'default' then
      if s.store.data.consumers[id] then
        table.insert(overrides, id)
      else
        table.insert(inherited, id)
      end
    end
  end
  local function add_targets(id, list, uid)
    for i, t in ipairs(list.targets) do
      local m = map[key(t)]
      local info = m and (m.reason or m.cool or (tokens(m.window or m.limits.input) .. '  ' .. m.billing)) or 'Missing'
      local label = t.provider .. '/' .. name(t)
      local text = ('     %d  %s %s   %s'):format(i, m and badge(m) or '×', cell(label, math.max(20, math.min(44, v.width - 34))), info)
      add(text, m and style(m), { uid = uid .. ':' .. i, id = id, index = i, model = m })
    end
    add('     +  Add ' .. (#list.targets == 0 and 'primary' or 'fallback'), 'Special', { uid = uid .. ':add', id = id, add = true })
  end
  local function add_fields(id, list, uid)
    if v.settings ~= id then
      return
    end
    for _, k in ipairs(fields) do
      local value = list[k]
      local fallback = s.opts.routing[k]
      local text = value ~= nil and readable(value)
        or 'inherit · ' .. (fallback ~= nil and readable(fallback) or k == 'max_attempts' and 'all' or 'provider')
      add(('        %-15s %s'):format(k, text), 'Type', { uid = uid .. ':' .. k, id = id, field = k })
    end
  end
  if not section(v, add, 'consumers:overrides', 'Overrides', #overrides) then
    for _, id in ipairs(overrides) do
      local list = s.store.data.consumers[id]
      local label = consumer(s, id)
      local uid = 'consumer:' .. id
      add(
        '  ' .. (v.fold[uid] and '▸ ' or '▾ ') .. label .. (list.fallback == false and '  · primary only' or ''),
        'Function',
        { uid = uid, id = id, toggle = uid }
      )
      if not v.fold[uid] then
        add_targets(id, list, uid)
        add_fields(id, list, uid)
      end
      add ''
    end
  end
  if #overrides == 0 or v.fold['section:consumers:overrides'] then
    add ''
  end
  local default_uid = 'consumer:default'
  local default_list = s.store.data.default
  local heading = '  ' .. (v.fold[default_uid] and '▸ ' or '▾ ') .. 'Global Default (' .. #inherited .. ')'
  local suffix = #inherited > 0 and '  · used by:' or ''
  add(
    heading .. suffix,
    'AIProviderSection',
    { uid = default_uid, section = true, toggle = default_uid, id = 'default' },
    suffix ~= '' and { { #heading + 2, #heading + #suffix, 'Comment' } } or nil
  )
  if not v.fold[default_uid] then
    for _, id in ipairs(inherited) do
      add('  ▸ ' .. consumer(s, id), 'Function', { uid = 'consumer:' .. id, id = id, inherit = true })
    end
    add_targets('default', default_list, default_uid)
    add_fields('default', default_list, default_uid)
  end
end

local status_options = {
  { 'available', 'Available' },
  { 'loaded', 'Loaded' },
  { 'cooling', 'Cooling down' },
  { 'unsupported', 'Unsupported' },
  { 'used', 'Assigned' },
  { 'unused', 'Unassigned' },
}
local context_options = {
  { 0, 'Any context' },
  { 32768, '≥ 32k' },
  { 65536, '≥ 64k' },
  { 131072, '≥ 128k' },
  { 262144, '≥ 256k' },
}
local capability_options = {
  { 'stream', 'Streaming' },
  { 'reasoning', 'Reasoning' },
  { 'vision', 'Vision' },
  { 'tools', 'Tools' },
}
local function filter_status(m, status)
  if status == 'available' then
    return not m.reason and not m.cool
  elseif status == 'loaded' then
    return m.loaded
  elseif status == 'cooling' then
    return m.cool
  elseif status == 'unsupported' then
    return m.reason ~= nil
  elseif status == 'used' then
    return #m.users > 0
  elseif status == 'unused' then
    return #m.users == 0
  end
  return true
end
local function matches(m, filter)
  if filter.provider and m.provider ~= filter.provider then
    return false
  end
  if filter.billing and m.billing ~= filter.billing then
    return false
  end
  if filter.status and not filter_status(m, filter.status) then
    return false
  end
  if filter.context and (m.window or m.limits.input or 0) < filter.context then
    return false
  end
  for cap, enabled in pairs(filter.capabilities or {}) do
    if enabled and not m.capabilities[cap] then
      return false
    end
  end
  return true
end
local function filter_summary(filter)
  local parts = {}
  if filter.provider then
    table.insert(parts, 'provider: ' .. filter.provider)
  end
  if filter.billing then
    table.insert(parts, 'billing: ' .. filter.billing)
  end
  if filter.status then
    table.insert(parts, 'status: ' .. filter.status)
  end
  if filter.context then
    table.insert(parts, '≥ ' .. tokens(filter.context))
  end
  for _, cap in ipairs(capability_options) do
    if (filter.capabilities or {})[cap[1]] then
      table.insert(parts, cap[1])
    end
  end
  return #parts > 0 and table.concat(parts, ', ') or 'all'
end
local function filter_page(v, add, list)
  local filter = v.filter
  local count = 0
  for _, m in ipairs(list) do
    if matches(m, filter) then
      count = count + 1
    end
  end
  add(('  %d of %d models match'):format(count, #list), 'Comment')
  add ''
  local function option(field, value, label)
    local selected
    if field == 'capabilities' then
      selected = (filter.capabilities or {})[value] == true
    elseif field == 'context' then
      selected = value == 0 and not filter.context or filter.context == value
    else
      selected = filter[field] == value or (value == nil and not filter[field])
    end
    add(
      ('    %s %s'):format(selected and '●' or '○', label),
      selected and 'DiagnosticOk' or nil,
      { uid = 'filter:' .. field .. ':' .. tostring(value), filter_field = field, filter_value = value }
    )
  end
  local providers = {}
  for id in pairs(v.s.providers) do
    providers[id] = true
  end
  for _, m in ipairs(list) do
    providers[m.provider] = true
  end
  if not section(v, add, 'filter:provider', 'Provider') then
    option('provider', nil, 'All providers')
    for _, id in ipairs(sorted(providers)) do
      option('provider', id, id)
    end
    add ''
  end
  local billings = {}
  for _, m in ipairs(list) do
    if m.billing then
      billings[m.billing] = true
    end
  end
  if not section(v, add, 'filter:billing', 'Billing') then
    option('billing', nil, 'All billing modes')
    for _, id in ipairs(sorted(billings)) do
      option('billing', id, id)
    end
    add ''
  end
  if not section(v, add, 'filter:status', 'Availability') then
    option('status', nil, 'Any status')
    for _, opt in ipairs(status_options) do
      option('status', opt[1], opt[2])
    end
    add ''
  end
  if not section(v, add, 'filter:capabilities', 'Capabilities') then
    for _, opt in ipairs(capability_options) do
      option('capabilities', opt[1], opt[2])
    end
    add ''
  end
  if not section(v, add, 'filter:context', 'Minimum context') then
    for _, opt in ipairs(context_options) do
      option('context', opt[1], opt[2])
    end
    add ''
  end
  add('    Clear all filters', 'Special', { uid = 'filter:clear', clear_filter = true })
  add('    ← Back to models', 'Special', { uid = 'filter:back', filter_back = true })
end

local function models(v, add, list)
  local s = v.s
  local width = math.max(15, math.min(42, v.width - 56))
  if v.assign then
    add('  Assign to ' .. consumer(s, v.assign.id) .. '   # ' .. v.assign.index .. '    <Esc> Cancel', 'DiagnosticInfo')
  end
  local filtered = {}
  for _, m in ipairs(list) do
    if matches(m, v.filter) then
      table.insert(filtered, m)
    end
  end
  add(('  %d/%d entries · sort: %s · filter: %s'):format(#filtered, #list, v.sort, filter_summary(v.filter)), 'Comment')
  if #filtered == 0 then
    add(#list == 0 and '  No models available. See Providers for status.' or '  No matches. Press f to change filters or Esc to clear them.', 'Comment')
  end
  add('    ' .. cell('Model', width) .. '  Context   Output   Billing    Used by', 'Title')
  local function value(m)
    if v.sort == 'context' then
      return -(m.window or m.limits.input or 0)
    end
    if v.sort == 'usage' then
      return -#m.users
    end
    if v.sort == 'latency' then
      return m.calls > 0 and m.ms / m.calls or math.huge
    end
    if v.sort == 'availability' then
      return m.reason and 2 or m.cool and 1 or 0
    end
    if v.sort == 'name' then
      return name(m)
    end
    return m.provider
  end
  table.sort(filtered, function(a, b)
    local x, y = value(a), value(b)
    if x == y then
      return key(a) < key(b)
    end
    return x < y
  end)
  local group
  for _, m in ipairs(filtered) do
    if v.sort == 'provider' and group ~= m.provider then
      group = m.provider
      local uid = 'group:' .. group
      add('  ' .. (v.fold[uid] and '▸ ' or '▾ ') .. group, 'Function', { uid = uid, group = group, toggle = uid })
    end
    if not group or not v.fold['group:' .. group] then
      local uid = 'model:' .. key(m)
      local row = { uid = uid, model = m }
      local uses = {}
      for _, u in ipairs(m.users) do
        local info = s.consumers[u.id] or {}
        local label = v.width < 120 and info.short or u.label
        table.insert(uses, label .. '#' .. u.index)
      end
      local label = m.provider .. '/' .. name(m)
      if m.tier then
        label = m.provider .. '/Auto · ' .. m.tier
      end
      local window = m.window and tokens(m.window) or m.limits.input and tokens(m.limits.input) .. ' in' or '—'
      add(
        '  '
          .. badge(m)
          .. ' '
          .. cell(label, width)
          .. '  '
          .. cell(window, 10)
          .. cell(tokens(m.limits.output), 9)
          .. cell(m.billing, 11)
          .. table.concat(uses, '  '),
        style(m),
        row
      )
      if v.detail == uid then
        local function detail(label_, value_)
          add(('      %-16s %s'):format(label_, value_), 'Comment', row)
        end
        detail('Target', m.provider .. '/' .. name(m) .. (m.actual and ' → ' .. m.actual or ''))
        if m.name and m.name ~= m.model then
          detail('Name', m.name)
        end
        detail('Compatibility', m.reason or m.cool or (m.loaded and 'loaded' or 'available'))
        detail(
          'Context',
          ('advertised %s · configured %s · runtime %s'):format(
            tokens(m.limits.context),
            tokens(m.configured),
            tokens(m.limits.runtime or tonumber(m.loaded))
          )
        )
        detail('Token limits', ('input %s · output %s'):format(tokens(m.limits.input), tokens(m.limits.output)))
        local caps = {}
        for _, k in ipairs { 'stream', 'reasoning', 'vision', 'tools' } do
          table.insert(caps, k .. ': ' .. readable(m.capabilities[k]))
        end
        detail('Capabilities', table.concat(caps, '  '))
        if m.think ~= nil then
          detail('Thinking', readable(m.think))
        end
        if m.calls > 0 then
          detail('Recent attempts', ('%s · %d/%d successful · %.0f ms avg'):format(m.last, m.ok, m.calls, m.ms / m.calls))
        end
        for _, u in ipairs(m.users) do
          add('      ↳ ' .. consumer(s, u.id) .. '  #' .. u.index, 'Special', { uid = uid .. u.id, jump = u })
        end
      end
    end
  end
end

local function activity(v, add, compact)
  if section(v, add, 'activity', 'Recent activity', #v.s.activity) then
    return
  end
  if #v.s.activity == 0 then
    add('  No requests in this session.', 'Comment')
  end
  for i, e in ipairs(v.s.activity) do
    if compact and i > 5 then
      break
    end
    local last = e.attempts[#e.attempts]
    local result = e.error and e.error.kind or last and last.position > 1 and '↳ fallback' or #e.attempts > 1 and '↳ retried' or '✓'
    local row = { uid = e, event = e, toggle = e }
    local settled = last and (last.provider .. '/' .. name(last)) or '—'
    add(('  %s  %s   %s   %.0f ms   %s'):format(e.time, e.consumer, settled, e.ms, result), e.error and 'DiagnosticWarn' or nil, row)
    if v.event == e and not compact then
      for _, a in ipairs(e.attempts) do
        local meta = a.meta or {}
        local usage = meta.usage or {}
        add(
          ('      #%d %s/%s   %.0f ms   %s'):format(
            a.position,
            a.provider,
            name(a),
            a.ms,
            a.error and (a.error.kind .. ' ' .. (a.error.status or '')) or 'success'
          ),
          'Special',
          row
        )
        if meta.model then
          add('         Resolved: ' .. meta.model, 'Comment', row)
        end
        local speed = meta.tokens_per_second or (a.first_ms and usage.completion_tokens and usage.completion_tokens * 1000 / math.max(1, a.ms - a.first_ms))
        add(
          ('         first %s ms · load %s ms · tokens %s in / %s out · %s t/s'):format(
            a.first_ms and math.floor(a.first_ms) or '—',
            meta.load_ms and math.floor(meta.load_ms) or '—',
            usage.input_tokens or usage.prompt_tokens or '—',
            usage.output_tokens or usage.completion_tokens or '—',
            speed and math.floor(speed) or '—'
          ),
          'Comment',
          row
        )
      end
    end
  end
end

-- Each button keeps its own natural width; selection only changes highlight.
local function clip(label, width)
  if width <= 0 then
    return ''
  end
  if vim.fn.strdisplaywidth(label) > width then
    return vim.fn.strcharpart(label, 0, width - 1) .. '…'
  end
  return label
end

function M.tabs(v)
  local specs = {}
  for i, page in ipairs(v.pages) do
    table.insert(specs, { index = i, key = tostring(i), label = page:sub(1, 1):upper() .. page:sub(2), page = page })
  end
  if v.page == 'help' then
    table.insert(specs, { index = 6, key = '?', label = 'Help' })
  end
  local function total(cap, with_title)
    local sum = with_title and 13 or 0
    for _, spec in ipairs(specs) do
      if cap > 0 then
        sum = sum + 4 + math.min(vim.fn.strdisplaywidth(spec.label), cap)
      else
        sum = sum + 3
      end
    end
    return sum
  end
  local max_cap = 0
  for _, spec in ipairs(specs) do
    max_cap = math.max(max_cap, vim.fn.strdisplaywidth(spec.label))
  end
  local show_title = v.width >= total(max_cap, true)
  local cap = max_cap
  while cap > 0 and total(cap, show_title) > v.width do
    cap = cap - 1
  end
  local entries = {}
  for _, spec in ipairs(specs) do
    local label = clip(spec.label, cap)
    local text = cap > 0 and (' %s %s '):format(spec.key, label) or (' %s '):format(spec.key)
    local active = spec.page == v.page or (spec.page == 'models' and v.page == 'filter') or (spec.index == 6 and v.page == 'help')
    table.insert(entries, {
      index = spec.index,
      text = text,
      width = vim.fn.strdisplaywidth(text),
      group = active and 'AIProviderActiveTab' or 'AIProviderTab',
    })
  end
  return show_title, entries
end

function M.winbar(v)
  local show_title, entries = M.tabs(v)
  local tabs = { show_title and '%#AIProviderTitle# AI Provider ' or '' }
  for _, entry in ipairs(entries) do
    table.insert(tabs, ('%%#%s#%s'):format(entry.group, entry.text))
  end
  return table.concat(tabs) .. '%#WinBar#'
end

function M.hint(v)
  local hints = {
    overview = { '<CR> open', '<Tab>/za toggle', 'r refresh', '1-5 pages', '? help', 'q close' },
    models = { '<CR>/i inspect', 'a assign', 'y copy', 'f filter', 's sort', 'r refresh', '<Tab>/za toggle', '? help' },
    consumers = {
      '<CR> toggle',
      'a add',
      'c change',
      'd remove',
      'K/J move',
      'e settings',
      'y/p copy/paste',
      'u undo',
      '? help',
    },
    providers = { '<CR> models', '<Tab>/za toggle', 'r check', 'A auth', 'R reset', '? help' },
    activity = { '<CR> inspect', '<Tab>/za toggle', '? help' },
    help = { 'q/Esc back', '1-5 pages', '? close' },
    filter = { '<CR> select', 'c clear', '<Esc>/f back', '? help' },
  }
  if v.choosing then
    hints.consumers = { '<CR> assign', '<Esc> cancel', '? help' }
  end
  if v.assign then
    hints.models = { '<CR> assign', 'i inspect', 'f filter', '<Esc> cancel', '? help' }
  end
  local text = ' Hint: '
  local spans = { { 1, 6, 'AIProviderHint' } }
  for i, item in ipairs(hints[v.page] or {}) do
    local sep = i > 1 and ' | ' or ''
    if vim.fn.strdisplaywidth(text .. sep .. item) > v.width then
      break
    end
    if sep ~= '' then
      table.insert(spans, { #text, #text + #sep, 'AIProviderHint' })
    end
    text = text .. sep
    local key, action = item:match '^(%S+)%s+(.*)$'
    key, action = key or item, action or ''
    table.insert(spans, { #text, #text + #key, 'AIProviderHintKey' })
    text = text .. key
    if action ~= '' then
      text = text .. ' ' .. action
    end
  end
  return text, spans
end

local help_tags = {
  overview = 'ai-provider-keys',
  models = 'ai-provider-models',
  filter = 'ai-provider-models',
  consumers = 'ai-provider-routing',
  providers = 'ai-provider-providers',
  activity = 'ai-provider-activity',
}
function M.help_tag(page)
  return help_tags[page] or help_tags.overview
end

function M.render(v, add)
  local hint, spans = M.hint(v)
  add(hint, nil, nil, spans)
  add ''
  if v.page == 'filter' then
    local list = inventory(v.s)
    filter_page(v, add, list)
    return
  end
  if v.page == 'overview' or v.page == 'providers' then
    providers(v, add, v.page == 'overview')
    add ''
  end
  if v.page == 'models' or v.page == 'consumers' or v.page == 'overview' then
    local list, map, ids = inventory(v.s)
    if v.page == 'models' then
      models(v, add, list)
    else
      consumers(v, add, v.page == 'overview', map, ids)
    end
  end
  if v.page == 'activity' or v.page == 'overview' then
    add ''
    activity(v, add, v.page == 'overview')
  end
end
return M
