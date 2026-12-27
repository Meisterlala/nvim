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

-- Prefer changed decisions and outcomes over boilerplate. Keep both sides
-- in source order, even when one side is much larger than the other.
local function inspect(hunk)
  local large = #hunk.compact > 950
  if not large and not hunk.behavior then
    return
  end
  local keep, extra, edges = {}, {}, {}
  local n, count = 0, 0
  local function take(i, line)
    if not keep[i] and #line <= 180 and #line > 2 and count < 10 then
      keep[i], count = line, count + 1
    end
  end
  local sides, samples, settings = {}, {}, {}
  local position, stride = 0, math.ceil(#hunk.compact / 6)
  for line in hunk.compact:gmatch '[^\n]+' do
    n = n + 1
    local sign = line:sub(1, 1)
    if sign == '+' or sign == '-' then
      local role = hunk.behavior and hunk.behavior[n]
      if role then
        sides[sign] = true
        hunk[role] = true
      end
      if large and #line <= 180 and line:find '%w' then
        if not edges[sign] then
          edges[sign] = n
          take(n, line)
        end
        edges[sign .. 'last'] = { n, line }
        if position >= #samples * stride then
          samples[#samples + 1] = { n, line }
        end
        -- A changed top-level mapping or literal may be the only evidence
        -- of an option rename. Reserve a slot on each side before sampling.
        if not settings[sign] and line:match '^[+-]%a' and line:match [=[=%s*[{"']]=] then
          settings[sign] = true
          take(n, line)
        elseif role and (sides[sign .. 'count'] or 0) < 2 then
          take(n, line)
          sides[sign .. 'count'] = (sides[sign .. 'count'] or 0) + 1
        elseif
          #extra < 8 and (line:find 'assert' or line:find 'expect%(' or line:find '^[+-]%s*#' or line:find '^[+-]%s*[%w_]+%s*:' or line:find '[=!<>]=')
        then
          extra[#extra + 1] = { n, line }
        end
      end
    end
    position = position + #line + 1
  end
  hunk.replaced = sides['+'] and sides['-']
  if not large then
    return
  end
  for _, key in ipairs { '-last', '+last' } do
    if edges[key] then
      take(unpack(edges[key]))
    end
  end
  for _, pair in ipairs(extra) do
    take(unpack(pair))
  end
  for _, pair in ipairs(samples) do
    take(unpack(pair))
  end
  local indices, lines = vim.tbl_keys(keep), {}
  table.sort(indices)
  for _, i in ipairs(indices) do
    lines[#lines + 1] = keep[i]
  end
  if #lines > 0 then
    hunk.sample = table.concat(lines, '\n')
  end
end

local function evidence(ctx)
  local removed, added, hints = {}, {}, {}
  for i, file in ipairs(ctx.files) do
    for _, delta in ipairs(file.declaration_changes or {}) do
      local name, sign = delta:sub(2), delta:sub(1, 1)
      if sign == '-' then
        removed[name] = i
      elseif sign == '+' then
        added[name] = i
      end
    end
  end
  local names = vim.tbl_keys(removed)
  table.sort(names)
  for _, name in ipairs(names) do
    if added[name] and added[name] ~= removed[name] then
      hints[#hints + 1] = ('%s: possible move %d -> %d, not necessarily a new capability'):format(name, removed[name], added[name])
      if #hints == 3 then
        break
      end
    end
  end
  for _, i in ipairs(ctx.primary) do
    local file = ctx.files[i]
    local condition, outcome, replaced = false, false, false
    for _, hunk in ipairs(file.hunks) do
      condition = condition or hunk.condition
      outcome = outcome or hunk.outcome
      replaced = replaced or hunk.replaced
    end
    if file.status == 'M' and (condition or outcome) then
      hints[#hints + 1] = ('File %d: %s %s. Compare old and new behavior.'):format(
        i,
        replaced and 'replaced' or 'edited',
        condition and outcome and 'branches and outcomes' or condition and 'branches' or 'outcomes'
      )
    end
    if #hints >= 7 then
      break
    end
  end
  if #hints > 0 then
    ctx.behavior = table.concat(hints, '\n')
  end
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
      if not hunk.same_as then
        inspect(hunk)
      end
    end
  end
  ctx.clues = clues(ctx.files)
  ctx.primary = groups[best]
  for _, i in ipairs(ctx.primary) do
    ctx.files[i].primary = true
  end
  evidence(ctx)
  local category = ctx.files[ctx.primary[1]].category
  local same = vim.iter(ctx.files):all(function(file)
    return file.category == category
  end)
  if same then
    ctx.only = category
  end
  if vim.iter(ctx.files):all(function(file)
    return file.status == 'R' and file.old == file.new
  end) then
    ctx.focus = 'Only paths changed. Describe the move, not a new capability or a change to the contents.'
  elseif same and category == 'docs' then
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
  if #indices == 1 and not first.omit then
    local delta = first.declaration_changes or {}
    local name = #delta == 1 and delta[1]:sub(2)
    if #delta == 0 and first.hunks[1] then
      name = first.hunks[1].owner
      for _, hunk in ipairs(first.hunks) do
        if hunk.owner ~= name then
          name = nil
          break
        end
      end
    end
    if first.status == 'R' and first.from and first.old == first.new then
      local previous = vim.fs.basename(first.from)
      if previous:match '^[%w_.%-]+$' and #previous + #target < 80 and previous ~= target then
        target = previous .. ' to ' .. target
      elseif previous == target then
        verb = 'move'
      end
    elseif first.status == 'M' and name and name:match '^[%a_][%w_.]*$' and #name + #target <= 76 then
      if delta[1] then
        verb = ({ ['+'] = 'add', ['-'] = 'remove', ['~'] = 'update' })[delta[1]:sub(1, 1)]
      end
      target = name .. ' in ' .. target
    elseif first.old == first.new and first.before ~= first.after then
      target = 'file mode for ' .. target
    end
  elseif #indices == 2 and #target + #label(ctx.files[indices[2]]) < 80 then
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
