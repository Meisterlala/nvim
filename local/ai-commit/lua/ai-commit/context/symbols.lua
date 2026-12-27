local M = {}

local function declaration(node)
  local kind = node:type()
  return kind:find 'function' or kind:find 'method' or kind:find 'class' or kind:find 'interface' or kind:find 'struct_item' or kind == 'impl_item'
end

-- Compare declaration headers, not bodies. An unmatched name is evidence of
-- an addition/removal, not proof of an API break (it could have moved).
local function inspect(text, lang, hunks, side)
  local names = {}
  if text == '' then
    return names
  end
  local parser = vim.treesitter.get_string_parser(text, lang)
  local root = parser:parse(true)[1]:root()
  local lines = vim.split(text, '\n', { plain = true })
  -- Map syntax nodes back to changed lines only. A condition elsewhere in
  -- the enclosing function is not evidence that the condition changed.
  local changed = {}
  for _, hunk in ipairs(hunks) do
    for i, row in ipairs(hunk.rows) do
      if hunk.changes[i]:sub(1, 1) == (side == 'old' and '-' or '+') then
        changed[row] = { hunk, i }
      end
    end
  end
  local function visit(node)
    local kind = node:type()
    local entry = changed[node:start() + 1]
    if entry then
      local role
      if kind:match '^if_' or kind:match '^guard_' or kind:match '^match_' or kind:match '^switch_' or kind:match '^conditional_' then
        role = 'condition'
      elseif kind:match '^return' or kind:match '^throw' or kind:match '^raise' or kind:match '^yield' then
        role = 'outcome'
      end
      if role then
        local hunk = entry[1]
        hunk.behavior = hunk.behavior or {}
        hunk.behavior[entry[2]] = role
      end
    end
    if declaration(node) then
      local name = node:field('name')[1]
      if name then
        local key = vim.treesitter.get_node_text(name, text)
        local row = node:start()
        local body = node:field('body')[1]
        local header = vim.trim(lines[row + 1] or '')
        if body then
          local _, _, start = node:start()
          local _, _, stop = body:start()
          if stop > start and stop - start <= 512 then
            header = vim.trim(text:sub(start + 1, stop):gsub('%s+', ' '))
          end
        end
        if #key <= 80 and #header <= 180 then
          -- Overloads and repeated method names are ambiguous.
          if names[key] ~= nil then
            names[key] = false
          else
            names[key] = header
          end
        end
      end
    end
    for child in node:iter_children() do
      if child:named() and child:child_count() > 0 then
        visit(child)
      end
    end
  end
  visit(root)
  for _, hunk in ipairs(hunks) do
    local row = hunk[side]
    if row and row > 0 and lines[row] then
      local col = (lines[row]:find '%S' or 1) - 1
      local node = root:named_descendant_for_range(row - 1, col, row - 1, col)
      while node do
        if declaration(node) then
          local name = node:field('name')[1]
          if name then
            local key = vim.treesitter.get_node_text(name, text)
            if hunk.owner == nil then
              hunk.owner = key
            elseif hunk.owner ~= key then
              hunk.owner = false
            end
          end
          local line = vim.trim(lines[node:start() + 1] or '')
          if #line > 0 and #line <= 180 and not vim.tbl_contains(hunk.symbols, line) then
            table.insert(hunk.symbols, line)
          end
          break
        end
        node = node:parent()
      end
    end
  end
  parser:destroy()
  return names
end

function M.enrich(file, old, new)
  if math.max(#old, #new) > 160000 then
    return 0
  end
  local ft = vim.filetype.match { filename = file.path }
  local lang = ft == 'cs' and 'c_sharp' or ft and vim.treesitter.language.get_lang(ft)
  if not lang or not vim.treesitter.language.add(lang) then
    return 0
  end
  local before = inspect(old, lang, file.hunks, 'old')
  local after = inspect(new, lang, file.hunks, 'new')
  local changes = {}
  for name, header in pairs(before) do
    if header and after[name] == nil then
      changes[#changes + 1] = '-' .. name
    elseif header and after[name] and header ~= after[name] then
      changes[#changes + 1] = '~' .. name
    end
  end
  for name, header in pairs(after) do
    if header and before[name] == nil then
      changes[#changes + 1] = '+' .. name
    end
  end
  table.sort(changes)
  if #changes > 0 then
    file.declaration_changes = changes
    file.declarations = table.concat(changes, ', ', 1, math.min(12, #changes))
  end
  return #changes
end

return M
