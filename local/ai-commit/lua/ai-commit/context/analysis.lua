local log = require('ai-commit.log').get
local M = {}

local weight = { source = 5, config = 4, ci = 4, dependencies = 3, docs = 2, test = 2, lock = 1 }
local function rank(file)
  if file.omit then
    return 0
  end
  if file.note == 'whitespace changes only' or file.old == file.new then
    return 1
  end
  return weight[file.category] or 2
end

-- Highlight regression names and explanations that can otherwise disappear
-- when a large hunk is sampled. Only quote newly staged lines, never tool text.
local function clues(files)
  local found, seen = {}, {}
  for i, file in ipairs(files) do
    local count = 0
    for _, hunk in ipairs(file.hunks) do
      for line in hunk.compact:gmatch '[^\n]+' do
        local text = line:match '^%+%s*(%S.*)'
        if text and #text < 160 and not seen[text] then
          local comment = file.category == 'source' and (text:match '^//+%s+(.+)' or text:match '^%-%-+%s+(.+)' or text:match '^#%s+(.+)')
          local test = file.category == 'test' and (text:match 'Test[%u_][%w_]+' or text:match 'test_[%w_]+' or text:match [=[^%w+%(['"]([^'"]+)]=])
          if test or (comment and #comment > 18) then
            seen[text] = true
            found[#found + 1] = ('File %d: %s'):format(i, test and test:gsub('(%l)(%u)', '%1 %2'):gsub('_', ' ') or comment)
            count = count + 1
            if #found == 8 then
              return table.concat(found, '\n')
            end
            if count == 3 then
              break
            end
          end
        end
      end
      if count == 3 then
        break
      end
    end
  end
  return table.concat(found, '\n')
end

-- Keep IDs stable: rank the evidence, not the underlying Git records.
function M.analyze(ctx)
  local best = 0
  local groups, repeated = {}, {}
  for i, file in ipairs(ctx.files) do
    local score = rank(file)
    best = math.max(best, score)
    groups[score] = groups[score] or {}
    table.insert(groups[score], i)
    for _, hunk in ipairs(file.hunks) do
      local text = hunk.compact
      if #text >= 80 and not text:find('[redacted]', 1, true) then
        local original = repeated[text]
        if original and original ~= i then
          hunk.same_as = original
        end
        repeated[text] = original or i
      end
    end
  end
  ctx.clues = clues(ctx.files)
  ctx.primary = groups[best]
  for _, i in ipairs(ctx.primary) do
    ctx.files[i].primary = true
  end
  local category = ctx.files[ctx.primary[1]].category
  local same = vim.iter(ctx.files):all(function(file)
    return file.category == category
  end)
  if same and category == 'docs' then
    ctx.focus = 'Only documentation changed. Describe the updated information, not a feature implementation.'
  elseif same and category == 'test' then
    ctx.focus = 'Only tests changed. Describe the covered behavior, not a production change.'
  elseif best >= 3 and #ctx.primary < #ctx.files then
    ctx.focus = 'Start with files '
      .. table.concat(ctx.primary, ', ', 1, math.min(10, #ctx.primary))
      .. '. Use related tests and documentation to explain their effect.'
  end
  log().debug(('Analysis: main candidates=%d supporting=%d'):format(#ctx.primary, #ctx.files - #ctx.primary))
end

local function label(file)
  local name = vim.fs.basename(file.path)
  if not file.omit and name:match '^[%w_%.%-]+$' and #name <= 60 and not name:match '%.$' then
    return name
  end
  return file.category .. ' file'
end

-- Local-only, deliberately conservative: no invented feature, fix or break.
function M.fallback(ctx)
  if not ctx.files or #ctx.files == 0 then
    return
  end
  local indices = ctx.primary or { 1 }
  local first = ctx.files[indices[1]]
  local category = first.category
  local verb = ({ A = 'add', D = 'remove', R = 'rename', C = 'copy' })[first.status] or 'update'
  local dirs = {}
  for _, index in ipairs(indices) do
    local file = ctx.files[index]
    if file.status ~= first.status then
      verb = 'update'
    end
    if file.category ~= category then
      category = 'mixed'
    end
    local dir = vim.fs.basename(vim.fs.dirname(file.path))
    if dir:match '^[%w_%-]+$' and #dir <= 24 and not file.omit then
      dirs[dir] = true
    end
  end
  local kind = ({ docs = 'docs', test = 'test', ci = 'ci', lock = 'build', dependencies = 'build' })[category] or 'chore'
  local target = label(first)
  if #indices == 2 and #target + #label(ctx.files[indices[2]]) < 80 then
    target = target .. ' and ' .. label(ctx.files[indices[2]])
  elseif #indices > 1 then
    local areas = vim.tbl_keys(dirs)
    table.sort(areas)
    local names = { docs = 'documentation', test = 'tests', config = 'configuration', ci = 'workflows', dependencies = 'dependencies', lock = 'lockfiles' }
    if #areas > 0 and #areas <= 2 then
      target = table.concat(areas, ' and ') .. ' ' .. (names[category] or 'files')
    else
      target = names[category] or (#indices .. ' ' .. category .. ' files')
    end
  end
  return kind .. ': ' .. verb .. ' ' .. target
end

return M
