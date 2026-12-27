local filter = require 'ai-commit.context.filter'
local symbols = require 'ai-commit.context.symbols'
local log = require('ai-commit.log').get
local M = {}

local function versions(text, path)
  local result = {}
  if path:match 'go%.sum$' then
    for name, version in text:gmatch '(%S+) (v[^/%s]+) h1:' do
      result[name] = version
    end
    return result
  elseif path:match 'Cargo%.lock$' or path:match 'poetry%.lock$' or path:match 'uv%.lock$' then
    for name, version in text:gmatch 'name = "([^"\n]+)"\r?\nversion = "([^"\n]+)"' do
      result[name] = version
    end
    return result
  elseif not path:match 'lock%.json$' then
    return result
  end
  local data = text == '' and {} or vim.json.decode(text)
  if path:match 'package%-lock%.json$' then
    for name, value in pairs(data.packages or {}) do
      local package = name:match '^node_modules/(.+)$'
      if package and not package:find('/node_modules/', 1, true) then
        result[package] = value.version
      end
    end
  else
    for name, value in pairs(data) do
      if type(value) == 'table' and type(value.commit) == 'string' then
        result[name] = value.commit:sub(1, 10)
      end
    end
  end
  return result
end

local function lock_delta(file, old, new)
  local a, b = versions(old, file.path), versions(new, file.path)
  local changes = {}
  for _, name in ipairs(vim.tbl_keys(vim.tbl_extend('force', a, b))) do
    if a[name] ~= b[name] then
      changes[#changes + 1] = ('%s: %s -> %s'):format(name, a[name] or 'absent', b[name] or 'absent')
    end
  end
  table.sort(changes)
  if #changes > 0 then
    file.note = ('%d package changes: %s'):format(#changes, table.concat(changes, ', ', 1, math.min(12, #changes)))
  end
end

local function content(blobs, id)
  if id:match '^0+$' then
    return ''
  end
  return blobs[id]
end

function M.process(file, blobs)
  if file.omit or file.old == file.new then
    return
  end
  local old, new = content(blobs, file.old), content(blobs, file.new)
  if not old or not new then
    file.note = 'content unavailable or exceeds local size limit'
    return
  end
  if old:find('\0', 1, true) or new:find('\0', 1, true) then
    file.category = 'binary'
    return
  end
  -- Never split a private key across diff hunks, including edits to its middle.
  if old:find '%-%-%-%-%-BEGIN [^\n]-PRIVATE KEY%-%-%-%-%-' or new:find '%-%-%-%-%-BEGIN [^\n]-PRIVATE KEY%-%-%-%-%-' then
    file.category, file.omit = 'sensitive', true
    return
  end
  if file.category == 'lock' then
    lock_delta(file, old, new)
    return
  end
  if file.added + file.removed > 20000 then
    file.note = 'bulk change; content omitted'
    return
  end
  local patch = vim.text.diff(old, new, { algorithm = 'histogram', ctxlen = 3, result_type = 'unified' })
  local removed, added = {}, {}
  local hunk, plus, minus
  for line in patch:gmatch '[^\n]+' do
    local left, right = line:match '^@@ %-(%d+)[,%d]* %+(%d+)'
    if left then
      minus, plus = tonumber(left), tonumber(right)
      hunk = { header = line, lines = {}, changes = {}, symbols = {}, rows = {} }
      file.hunks[#file.hunks + 1] = hunk
    elseif hunk then
      local sign = line:sub(1, 1)
      if sign == ' ' then
        minus, plus = minus + 1, plus + 1
      elseif sign == '+' then
        hunk.new, plus = hunk.new or plus, plus + 1
      elseif sign == '-' then
        hunk.old, minus = hunk.old or minus, minus + 1
      end
      if #line > 1200 then
        line = sign .. '[long line omitted]'
      end
      hunk.lines[#hunk.lines + 1] = line
      if sign == '+' or sign == '-' then
        hunk.changes[#hunk.changes + 1] = line
        local side = sign == '+' and added or removed
        side[#side + 1] = line:sub(2)
        if file.category == 'source' and #hunk.changes <= 2000 then
          hunk.rows[#hunk.changes] = sign == '+' and plus - 1 or minus - 1
        end
      end
    end
  end
  if #removed > 0 and #added > 0 and table.concat(removed):gsub('%s+', '') == table.concat(added):gsub('%s+', '') then
    file.note = 'whitespace changes only'
  end
  if file.category == 'docs' or file.path:match '%.txt$' then
    -- Preserve the enclosing heading or paragraph even when it begins
    -- outside Git's three lines of context. No language parser required.
    local headings, paragraph, heading = {}, nil, nil
    for i, line in ipairs(vim.split(new, '\n', { plain = true })) do
      if line:match '^#+%s' then
        heading = line
      end
      if not line:find '%S' then
        paragraph = nil
      else
        paragraph = paragraph or line
      end
      headings[i] = heading or paragraph
    end
    for _, item in ipairs(file.hunks) do
      local title = headings[item.new]
      if title and #title <= 160 and not item.changes[1]:find(title, 1, true) then
        item.symbols[1] = title
      end
    end
  elseif (file.category == 'source' or file.category == 'test') and #file.hunks <= 100 then
    local ok, count = pcall(symbols.enrich, file, old, new)
    if ok then
      log().debug(('Tree-sitter: hunks=%d declaration_changes=%d'):format(#file.hunks, count))
    else
      log().debug 'Tree-sitter unavailable; using diff context'
    end
  end
  for _, item in ipairs(file.hunks) do
    item.compact = filter.clean(table.concat(item.changes, '\n'))
    if #item.lines ~= #item.changes and #item.compact < 4000 then
      item.full = filter.clean(table.concat(item.lines, '\n'))
    else
      item.full = item.compact
    end
    item.lines, item.changes, item.rows = nil, nil, nil
  end
end

return M
