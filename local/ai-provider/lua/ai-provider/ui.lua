local api = vim.api
local views = require 'ai-provider.views'
local key = require('ai-provider.storage').key
local ns = api.nvim_create_namespace 'ai-provider'
local M = {}
local current
local function win_valid(v)
  return api.nvim_win_is_valid(v.win)
end
local function valid(v)
  return win_valid(v) and api.nvim_win_get_buf(v.win) == v.buf
end
local function selected(v)
  return v.rows[api.nvim_win_get_cursor(v.win)[1]] or {}
end
local function empty_filter()
  return { capabilities = {} }
end
local function filter_active(filter)
  return filter.provider ~= nil or filter.billing ~= nil or filter.status ~= nil or filter.context ~= nil or next(filter.capabilities or {}) ~= nil
end
local function apply_filter(v, row)
  local filter = v.filter
  local field, value = row.filter_field, row.filter_value
  if field == 'capabilities' then
    filter.capabilities = filter.capabilities or {}
    filter.capabilities[value] = not filter.capabilities[value] or nil
  elseif field == 'context' then
    if value == 0 or filter.context == value then
      filter.context = nil
    else
      filter.context = value
    end
  elseif value == nil or filter[field] == value then
    filter[field] = nil
  else
    filter[field] = value
  end
end
local function render(v, focus)
  if not valid(v) then
    return
  end
  local view = not focus and api.nvim_win_call(v.win, vim.fn.winsaveview)
  local old = api.nvim_win_get_cursor(v.win)[1]
  local uid = focus or selected(v).uid
  v.width = api.nvim_win_get_width(v.win)
  vim.wo[v.win].winbar = views.winbar(v)
  vim.wo[v.win].wrap = v.page == 'help'
  vim.wo[v.win].linebreak = v.page == 'help'
  local lines, rows, colors, spans = {}, {}, {}, {}
  local target, first
  views.render(v, function(text, color, row, inline)
    local i = #lines + 1
    lines[i] = text:gsub('[%c]', ' ')
    colors[i] = color
    spans[i] = inline
    if row then
      rows[i] = row
      first = first or i
      if row.uid == uid and (not target or (not focus and i == old)) then
        target = i
      end
    end
  end)
  v.rows = rows
  vim.bo[v.buf].modifiable = true
  api.nvim_buf_set_lines(v.buf, 0, -1, false, lines)
  api.nvim_buf_clear_namespace(v.buf, ns, 0, -1)
  for i, color in pairs(colors) do
    if color then
      api.nvim_buf_set_extmark(v.buf, ns, i - 1, 0, { line_hl_group = color, priority = 90 })
    end
  end
  for i, inline in pairs(spans) do
    for _, span in ipairs(inline) do
      api.nvim_buf_set_extmark(v.buf, ns, i - 1, span[1], {
        end_col = span[2],
        hl_group = span[3],
        priority = 95,
      })
    end
  end
  vim.bo[v.buf].modifiable = false
  local dest = target or (focus and first) or math.min(old, #lines)
  if v.page == 'help' and focus then
    api.nvim_win_set_cursor(v.win, { dest, 0 })
    api.nvim_win_call(v.win, function()
      local saved = vim.fn.winsaveview()
      saved.lnum = dest
      saved.topline = math.max(1, dest - 1)
      vim.fn.winrestview(saved)
    end)
  elseif view then
    view.topline = math.max(1, view.topline + dest - old)
    view.lnum = dest
    api.nvim_win_call(v.win, function()
      vim.fn.winrestview(view)
    end)
  else
    api.nvim_win_set_cursor(v.win, { dest, 0 })
  end
end
local function show(v, page, focus)
  assert(page == 'help' or page == 'filter' or vim.tbl_contains(v.pages, page), 'Unknown AI Provider page: ' .. page)
  local transient = page == 'help' or page == 'filter' or (page == 'models' and (v.page == 'filter' or v.page == 'help'))
  v.page = page
  if not transient then
    v.assign, v.choosing = nil, nil
  end
  render(v, focus or true)
end
local function jump(v, id, i)
  local uid = 'consumer:' .. id
  v.fold[uid] = false
  show(v, 'consumers', uid .. (i and ':' .. i or ''))
end
local function assign(v, id, i)
  v.filter, v.fold = empty_filter(), {}
  show(v, 'models')
  v.assign = { id = id, index = i }
  render(v, true)
end
local function put(v, id, list, index)
  v.s.store.set(id, list)
  jump(v, id, index)
end
local function model_action(v, row, k)
  if k == 'f' then
    return show(v, 'filter')
  elseif k == 's' then
    local sorts = { 'provider', 'name', 'context', 'usage', 'latency', 'availability' }
    v.sort = sorts[vim.fn.index(sorts, v.sort) + 2] or sorts[1]
  elseif row.jump and k == '<CR>' then
    return jump(v, row.jump.id, row.jump.index)
  elseif row.group and k == '<CR>' then
    v.fold[row.uid] = not v.fold[row.uid]
  elseif row.model then
    local m = row.model
    if k == 'y' then
      v.clipboard = { kind = 'model', value = { provider = m.provider, model = m.model, preset = m.preset } }
      vim.notify('AI Provider: copied ' .. m.provider .. '/' .. m.model .. (m.preset and ' · ' .. m.preset or ''))
      return render(v)
    elseif k == 'i' or (k == '<CR>' and not v.assign) then
      v.detail = v.detail ~= row.uid and row.uid or nil
    elseif k == 'a' or k == '<CR>' then
      assert(not m.reason, m.reason)
      local t = { provider = m.provider, model = m.model, preset = m.preset }
      if not v.assign then
        show(v, 'consumers')
        v.choosing = t
      else
        local id, i = v.assign.id, v.assign.index
        local list = vim.deepcopy(v.s.store.get(id))
        list.targets[i] = t
        return put(v, id, list, i)
      end
    end
  end
  render(v)
end
local function consumer_action(v, row, k)
  local id, i = row.id, row.index
  if not id then
    return
  end
  local list = vim.deepcopy(v.s.store.get(id))
  local targets = list.targets
  if row.inherit then
    if k == '<CR>' then
      if #targets == 0 then
        return assign(v, id, 1)
      end
      v.s.store.set(id, list)
      return jump(v, id, 1)
    elseif k == 'e' then
      return
    end
  end
  if v.choosing then
    if k == '<CR>' then
      local idx = i or #targets + 1
      table.insert(targets, idx, v.choosing)
      put(v, id, list, idx)
    end
    return
  end
  if k == 'e' then
    v.settings = v.settings ~= id and id or nil
    v.fold['consumer:' .. id] = false
    return render(v, 'consumer:' .. id .. (v.settings and ':fallback' or ''))
  elseif k == 'y' then
    v.clipboard = { kind = 'list', value = list }
    vim.notify('AI Provider: copied list ' .. id)
    return
  elseif k == 'p' then
    local copied = assert(v.clipboard, 'Copy a model or list first')
    if copied.kind == 'model' then
      local idx = i or #targets + 1
      table.insert(targets, idx, vim.deepcopy(copied.value))
      return put(v, id, list, idx)
    end
    return put(v, id, vim.deepcopy(copied.value))
  elseif k == 'D' then
    return put(v, id, nil)
  elseif k == 'a' or (row.add and k == '<CR>') then
    return assign(v, id, row.override and 1 or #targets + 1)
  elseif row.field and (k == '<CR>' or k == 'h') then
    local field = row.field
    if k == 'h' then
      list[field] = nil
    elseif field == 'fallback' or field == 'stream' or field == 'recovery' then
      local value = list[field]
      if value == nil then
        value = v.s.opts.routing[field]
      end
      list[field] = not value
    else
      local input = vim.fn.input(field .. (field == 'max_attempts' and '' or ' (ms)') .. ': ', tostring(list[field] or ''))
      if input == '' then
        return
      end
      list[field] = assert(tonumber(input), 'Expected a positive integer')
    end
    v.s.store.set(id, list)
    return render(v)
  elseif i then
    if k == 'c' or k == '<CR>' then
      return assign(v, id, i)
    end
    if k == 'i' then
      v.filter = empty_filter()
      v.detail = 'model:' .. key(targets[i])
      v.fold = {}
      return show(v, 'models', v.detail)
    end
    local dest = ({ K = i - 1, J = i + 1 })[k]
    if k == 'd' then
      table.remove(targets, i)
      if #targets == 0 then
        return put(v, id, nil)
      end
      i = math.min(i, #targets)
    elseif dest and targets[dest] then
      table.insert(targets, dest, table.remove(targets, i))
      i = dest
    else
      return
    end
    return put(v, id, list, i > 0 and i or nil)
  elseif k == '<CR>' then
    v.fold[row.uid] = not v.fold[row.uid]
    render(v)
  end
end

local function toggle_row(v, row)
  if not row or not row.toggle then
    return false
  end
  if row.event then
    v.event = v.event ~= row.event and row.event or nil
  else
    v.fold[row.toggle] = not v.fold[row.toggle]
  end
  render(v, row.uid)
  return true
end

local function feed(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), 'n', false)
end

local function restore_help(v)
  if not v.help_buf or not win_valid(v) then
    return
  end
  local help_buf = v.help_buf
  for _, key in ipairs { 'q', '<Esc>', '?' } do
    pcall(vim.keymap.del, 'n', key, { buffer = help_buf })
  end
  api.nvim_set_current_win(v.win)
  vim.wo[v.win].winfixbuf = false
  if api.nvim_win_get_buf(v.win) ~= v.buf then
    api.nvim_win_set_buf(v.win, v.buf)
  end
  vim.bo[v.buf].bufhidden = 'wipe'
  local wo = vim.wo[v.win]
  wo.number = false
  wo.relativenumber = false
  wo.cursorline = true
  wo.wrap = false
  wo.linebreak = false
  wo.conceallevel = 0
  wo.concealcursor = ''
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'
  wo.spell = false
  wo.list = false
  wo.winfixbuf = true
  v.help_buf = nil
  v.page = v.help_back or 'overview'
  v.help_back = nil
  render(v, true)
end

local function open_help(v)
  local tag = views.help_tag(v.page)
  local doc = api.nvim_get_runtime_file('doc/ai-provider.txt', false)[1]
  if not doc then
    vim.notify('AI Provider: documentation not found', vim.log.levels.WARN)
    return
  end
  local docdir = vim.fs.dirname(doc)
  local tags = docdir .. '/tags'
  local found = false
  if vim.fn.filereadable(tags) == 1 then
    for _, line in ipairs(vim.fn.readfile(tags)) do
      if line:match('^' .. vim.pesc(tag) .. '\t') then
        found = true
        break
      end
    end
  end
  if not found then
    local ok = pcall(api.nvim_cmd, { cmd = 'helptags', args = { docdir } }, {})
    if not ok then
      vim.notify('AI Provider: could not generate help tags', vim.log.levels.WARN)
      return
    end
  end
  local back = v.page
  v.page = 'help'
  v.help_back = back
  vim.bo[v.buf].bufhidden = 'hide'
  local ok, err = pcall(vim.cmd, 'silent noswapfile keepalt help ' .. tag)
  if not ok then
    vim.bo[v.buf].bufhidden = 'wipe'
    v.page = back
    v.help_back = nil
    vim.notify('AI Provider: ' .. tostring(err), vim.log.levels.WARN)
    return
  end
  local help_win = api.nvim_get_current_win()
  local help_buf = api.nvim_get_current_buf()
  -- Reuse Neovim's own help syntax and highlight groups even when global
  -- legacy syntax is disabled by the user's configuration.
  vim.bo[help_buf].syntax = 'help'
  api.nvim_buf_call(help_buf, function()
    if not vim.b.current_syntax then
      vim.cmd 'runtime! syntax/help.vim'
    end
  end)
  local opts = {}
  for _, name in ipairs { 'wrap', 'linebreak', 'conceallevel', 'concealcursor', 'list', 'spell' } do
    opts[name] = vim.wo[help_win][name]
  end
  local cursor = api.nvim_win_get_cursor(help_win)
  local saved_view = api.nvim_win_call(help_win, vim.fn.winsaveview)
  if help_win ~= v.win then
    vim.wo[v.win].winfixbuf = false
    api.nvim_win_set_buf(v.win, help_buf)
    api.nvim_win_close(help_win, true)
  end
  api.nvim_set_current_win(v.win)
  for name, value in pairs(opts) do
    vim.wo[v.win][name] = value
  end
  vim.wo[v.win].wrap = true
  vim.wo[v.win].linebreak = true
  vim.wo[v.win].conceallevel = 2
  vim.wo[v.win].concealcursor = 'nc'
  vim.wo[v.win].number = false
  vim.wo[v.win].relativenumber = false
  vim.wo[v.win].cursorline = false
  vim.wo[v.win].winfixbuf = true
  api.nvim_win_set_cursor(v.win, cursor)
  api.nvim_win_call(v.win, function()
    vim.fn.winrestview(saved_view)
  end)
  v.help_buf = help_buf
  vim.wo[v.win].winbar = views.winbar(v)
  local function map(key, fallback)
    vim.keymap.set('n', key, function()
      if v.help_buf == help_buf and win_valid(v) and api.nvim_get_current_win() == v.win and api.nvim_get_current_buf() == help_buf then
        restore_help(v)
      elseif fallback then
        feed(fallback)
      end
    end, { buffer = help_buf, nowait = true, silent = true })
  end
  map('q', ':quit<CR>')
  map('<Esc>', '<Esc>')
  map('?', '?')
end

local function action(v, k)
  local row = selected(v)
  if tonumber(k) then
    local page = v.pages[tonumber(k)]
    if page then
      return show(v, page)
    end
  end
  if v.page == 'filter' and (k == 'q' or k == '<Esc>' or k == 'f') then
    v.page = 'models'
    return render(v, true)
  end
  if k == 'q' then
    api.nvim_win_close(v.win, true)
    return
  end
  if k == '<Esc>' then
    if v.assign then
      return jump(v, v.assign.id)
    end
    if v.choosing then
      return show(v, 'models', 'model:' .. key(v.choosing))
    end
    if v.page == 'models' and filter_active(v.filter) then
      v.filter = empty_filter()
      return render(v, true)
    end
    return show(v, 'overview')
  end
  if k == '?' then
    return open_help(v)
  elseif k == '<Tab>' or k == 'za' then
    if row.model and not row.group then
      v.detail = v.detail ~= row.uid and row.uid or nil
      return render(v, row.uid)
    end
    return toggle_row(v, row)
  elseif k == 'u' or k == '<C-r>' then
    v.s.store.history(k == '<C-r>')
    v.assign, v.choosing = nil, nil
  elseif k == 'r' then
    require('ai-provider').refresh(row.provider)
  elseif k == 'R' and row.provider then
    v.s.reset(row.provider)
  elseif k == 'A' and row.provider then
    v.s.auth(row.provider)
  elseif v.page == 'filter' and k == 'c' then
    v.filter = empty_filter()
    return render(v, true)
  elseif v.page == 'filter' and k == '<CR>' and row.filter_field then
    apply_filter(v, row)
    return render(v, row.uid)
  elseif v.page == 'filter' and k == '<CR>' and row.clear_filter then
    v.filter = empty_filter()
    return render(v, true)
  elseif v.page == 'filter' and k == '<CR>' and row.filter_back then
    v.page = 'models'
    return render(v, true)
  elseif row.section and k == '<CR>' then
    return toggle_row(v, row)
  elseif row.provider and k == '<CR>' then
    v.filter = empty_filter()
    v.filter.provider = row.provider
    v.fold = {}
    return show(v, 'models')
  elseif row.event and k == '<CR>' then
    v.event = v.event ~= row.event and row.event or nil
    return show(v, 'activity', row.event)
  elseif v.page == 'overview' and row.id and k == '<CR>' then
    return jump(v, row.id)
  elseif v.page == 'models' then
    return model_action(v, row, k)
  elseif v.page == 'consumers' then
    return consumer_action(v, row, k)
  end
  render(v)
end

function M.click(index, _, button)
  local v = current
  if button ~= 'l' or not v or not valid(v) then
    return
  end
  api.nvim_set_current_win(v.win)
  if v.pages[index] then
    show(v, v.pages[index])
  elseif index == 6 and v.page == 'help' then
    restore_help(v)
  end
end

local function active_highlight()
  local function link(name, preferred, fallback)
    local target = vim.fn.hlexists(preferred) == 1 and preferred or fallback
    api.nvim_set_hl(0, name, { default = true, link = target })
  end
  api.nvim_set_hl(0, 'AIProviderActiveTab', { default = true, reverse = true, bold = true })
  api.nvim_set_hl(0, 'AIProviderTab', { default = true, link = 'Comment' })
  api.nvim_set_hl(0, 'AIProviderTitle', { default = true, link = 'Title' })
  link('AIProviderSection', 'NeogitSectionHeader', 'Title')
  link('AIProviderHint', 'NeogitSubtleText', 'Comment')
  link('AIProviderHintKey', 'NeogitPopupActionKey', 'Function')
end

local function create(s, pages, layout)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_name(buf, 'ai-provider://dashboard')
  active_highlight()
  local win
  if layout == 'float' then
    local w, h = math.max(1, math.floor(vim.o.columns * 0.9)), math.max(1, math.floor(vim.o.lines * 0.85))
    win = api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = math.floor((vim.o.lines - h) / 2),
      col = math.floor((vim.o.columns - w) / 2),
      width = w,
      height = h,
      style = 'minimal',
      border = 'rounded',
    })
  else
    if layout == 'split' then
      local height = math.max(1, math.floor((vim.o.lines - vim.o.cmdheight) / 2))
      vim.cmd(('botright %dsplit'):format(height))
    else
      vim.cmd 'tab split'
    end
    win = api.nvim_get_current_win()
    api.nvim_win_set_buf(win, buf)
  end
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'ai-provider'
  vim.bo[buf].swapfile = false
  vim.bo[buf].undolevels = -1
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.cursorline = true
  wo.wrap = false
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'
  wo.spell = false
  wo.list = false
  wo.winfixbuf = true

  local v = {
    win = win,
    buf = buf,
    s = s,
    layout = layout,
    pages = pages,
    rows = {},
    fold = {},
    sort = 'provider',
    filter = empty_filter(),
  }
  local function redraw()
    if v.pending then
      return
    end
    v.pending = true
    vim.defer_fn(function()
      v.pending = false
      if valid(v) then
        render(v)
      end
    end, 35)
  end
  s.redraw = redraw
  local resize = api.nvim_create_autocmd({ 'VimResized', 'WinResized' }, { callback = redraw })
  local colors = api.nvim_create_autocmd('ColorScheme', { callback = active_highlight })
  api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      api.nvim_del_autocmd(resize)
      api.nvim_del_autocmd(colors)
      if s.redraw == redraw then
        s.redraw = nil
      end
    end,
  })
  api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        if api.nvim_buf_is_valid(buf) then
          pcall(api.nvim_buf_delete, buf, { force = true })
        end
      end)
    end,
  })
  local function invoke(k)
    local ok, err = pcall(action, v, k)
    if not ok then
      vim.notify('AI Provider: ' .. tostring(err):gsub('^.-%.lua:%d+: ', ''), vim.log.levels.WARN)
    end
  end
  -- Handle winbar and row clicks on press. A double click emits 2-LeftMouse
  -- instead of LeftMouse, so both call the same handler.
  local function click_row()
    local pos = vim.fn.getmousepos()
    if pos.winid ~= win then
      return
    end
    if pos.winrow == 1 and pos.line == 0 then
      local show_title, entries = views.tabs(v)
      local left = api.nvim_win_get_position(win)[2]
      local col = pos.wincol - 1 - left
      local start = show_title and 13 or 0
      for _, entry in ipairs(entries) do
        if col >= start and col < start + entry.width then
          M.click(entry.index, nil, 'l')
          return
        end
        start = start + entry.width
      end
      return
    end
    if pos.line == 0 or not v.rows[pos.line] then
      return
    end
    api.nvim_set_current_win(win)
    api.nvim_win_set_cursor(win, { pos.line, 0 })
    invoke '<CR>'
  end
  vim.keymap.set('n', '<LeftMouse>', click_row, { buffer = buf, silent = true })
  vim.keymap.set('n', '<2-LeftMouse>', click_row, { buffer = buf, silent = true })
  vim.keymap.set('n', '<LeftRelease>', function() end, { buffer = buf, silent = true })
  vim.keymap.set('n', '<2-LeftRelease>', function() end, { buffer = buf, silent = true })
  for _, k in ipairs {
    '1',
    '2',
    '3',
    '4',
    '5',
    'a',
    'c',
    'd',
    'D',
    'K',
    'J',
    'y',
    'p',
    'e',
    'h',
    'i',
    'f',
    's',
    'r',
    'A',
    'R',
    'u',
    '<C-r>',
    '<CR>',
    '<Esc>',
    '?',
    'za',
    '<Tab>',
    'q',
  } do
    vim.keymap.set('n', k, function()
      invoke(k)
    end, { buffer = buf, nowait = true, silent = true })
  end
  return v
end
function M.open(s, opts, pages)
  local page = opts.page
  if current and win_valid(current) then
    if opts.toggle then
      return api.nvim_win_close(current.win, true)
    end
    if opts.layout then
      page = page or (current.page ~= 'help' and current.page or nil)
    end
    if current.s ~= s or (opts.layout and current.layout ~= opts.layout) or not valid(current) then
      api.nvim_win_close(current.win, true)
    end
  end
  if not current or not win_valid(current) then
    current = create(s, pages, opts.layout or s.opts.ui.layout)
  else
    api.nvim_set_current_win(current.win)
  end
  local v = current
  v.filter = empty_filter()
  if opts.consumer then
    jump(v, opts.consumer)
  else
    show(v, page or s.opts.ui.default_page)
  end
  vim.schedule(function()
    if valid(v) then
      require('ai-provider').refresh(nil, opts.force or false)
      render(v)
    end
  end)
end
return M
