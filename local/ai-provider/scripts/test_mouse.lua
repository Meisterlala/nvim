-- Exercise winbar hit testing, buffer mouse actions, help, and untouched statusline.
local tags = vim.fn.getcwd() .. '/local/ai-provider/doc/tags'
local had_tags = vim.fn.filereadable(tags) == 1
local child = vim.fn.jobstart({ vim.v.progpath, '--embed', '--headless', '-u', 'NONE' }, { rpc = true })
local function rpc(method, ...)
  return vim.rpcrequest(child, 'nvim_' .. method, ...)
end
rpc('command', 'set columns=110 lines=36')
rpc(
  'exec_lua',
  [[
  vim.opt.rtp:append(vim.fn.getcwd()..'/local/ai-provider')
  vim.o.mouse='a'
  vim.o.statusline='OriginalStatus'
  vim.o.laststatus=3
  local spec=dofile('lua/plugins/ai-provider.lua')
  require('ai-provider').setup({legacy=vim.fn.tempname(),data_dir=vim.fn.tempname(),ui=spec.opts.ui,consumers=spec.opts.consumers})
  vim.keymap.set('n',spec.keys[1][1],spec.keys[1][2])
]],
  {}
)
local function get(cmd)
  return rpc('exec_lua', cmd, {})
end
local function bar()
  rpc('command', 'redraw!')
  return get [[return vim.api.nvim_eval_statusline(vim.wo.winbar,{use_winbar=true}).str]]
end
local function active_tab()
  return get [[
    local raw=vim.wo.winbar
    return raw:match('%%#AIProviderActiveTab#(.-)%%#') or ''
  ]]
end
local function click(row, col)
  rpc('command', 'redraw!')
  local pos = rpc('win_get_position', 0)
  local offset = row == 0 and 0 or (rpc('win_get_config', 0).relative ~= '' and 1 or 0)
  for _, event in ipairs { 'press', 'release' } do
    rpc('input_mouse', 'left', event, '', 0, pos[1] + offset + row, pos[2] + offset + col)
  end
  vim.wait(40)
end
local function toggle()
  rpc('input', '\\pp')
  vim.wait(40)
end
local function check_chrome(layout)
  assert(rpc('get_option_value', 'statusline', { scope = 'global' }) == 'OriginalStatus')
  assert(rpc('get_option_value', 'laststatus', { scope = 'global' }) == 3)
  local lines = rpc('buf_get_lines', 0, 0, 2, false)
  assert(lines[1]:match '^ Hint: ', lines[1])
  local windows = rpc 'list_wins'
  for _, win in ipairs(windows) do
    local cfg = rpc('win_get_config', win)
    assert(cfg.relative ~= 'win', 'an overlay window covers the statusline')
    local status = rpc('get_option_value', 'statusline', { scope = 'local', win = win })
    assert(not status:find('Special', 1, true) and not status:find('AIProvider', 1, true), status)
  end
end
local original = rpc 'get_current_win'
toggle()
assert(rpc('win_get_config', 0).relative == '' and rpc('win_get_height', 0) == 17)
for _, layout in ipairs { 'float', 'split', 'tab' } do
  rpc('command', 'AIProvider ' .. layout .. ' overview')
  check_chrome(layout)
  local header = bar()
  assert(active_tab():find('1 Overview', 1, true), active_tab())
  assert(not header:find('Help', 1, true), header)
  local before_width, before_consumers = #header, assert(header:find('Consumers', 1, true))
  click(0, before_consumers + 2)
  local after = bar()
  assert(active_tab():find('3 Consumers', 1, true), active_tab() .. ' ' .. rpc('command_output', 'messages'))
  assert(#after == before_width and after:find('Consumers', 1, true) == before_consumers, 'tab buttons shifted')
  local count = #rpc 'list_wins'
  local dashboard = rpc 'get_current_win'
  -- ? opens the in-dashboard docs, scrolled to the current page chapter.
  rpc('input', '?')
  vim.wait(40)
  assert(#rpc 'list_wins' == count and rpc 'get_current_win' == dashboard)
  assert(active_tab():find('Help', 1, true), active_tab())
  assert(bar():find('Help', 1, true))
  assert(get [[return vim.bo.filetype]] == 'help')
  assert(get [[return vim.bo.buftype]] == 'help')
  assert(get [[return vim.bo.syntax]] == 'help', get [[return vim.bo.syntax]])
  assert(get([[return vim.api.nvim_get_current_line()]]):find('CONSUMERS & ROUTING', 1, true))
  assert(get([[return table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),'\n')]]):find('LUA API', 1, true))
  rpc('input', 'q')
  vim.wait(40)
  assert(active_tab():find('3 Consumers', 1, true), active_tab())
  assert(not bar():find('Help', 1, true))
  rpc('input', '2')
  vim.wait(40)
  rpc('input', '?')
  vim.wait(40)
  assert(get([[return vim.api.nvim_get_current_line()]]):find('MODELS', 1, true))
  rpc('input', '?')
  vim.wait(40)
  assert(active_tab():find('2 Models', 1, true), active_tab())
  rpc('input', '3')
  vim.wait(40)
  -- Section headings are interactive and fold their body.
  local section = get [[return vim.fn.search('\\VConsumers (', 'wn')]]
  assert(section > 0)
  click(section, 2)
  assert(get [[return vim.fn.search('AI Commit / Commit Message', 'wn')]] == 0)
  click(section, 2)
  assert(get [[return vim.fn.search('AI Commit / Commit Message', 'wn')]] > 0)
  -- Rows still using mouse.
  local line = get [[return vim.fn.search('Add primary', 'wn')]]
  assert(line > 0)
  click(line, 9)
  assert(active_tab():find('2 Models', 1, true), active_tab() .. ' ' .. rpc('command_output', 'messages'))
  toggle()
  assert(rpc 'get_current_win' == original and #rpc 'list_wins' == 1)
end
vim.fn.jobstop(child)
if not had_tags then
  vim.fn.delete(tags)
end
print 'ai-provider mouse and layout tests passed'
