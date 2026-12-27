local log = require('ai-commit.log').get
local filter = require 'ai-commit.context.filter'
local M = {}

local function path(name)
  return vim.json.encode(name)
end

function M.inventory(files)
  local rows = {}
  for i, f in ipairs(files) do
    local name = f.from and (path(f.from) .. ' -> ' .. path(f.path)) or path(f.path)
    local mode = f.before ~= f.after and f.status ~= 'A' and f.status ~= 'D' and (' mode ' .. f.before .. ' -> ' .. f.after) or ''
    rows[i] = ('%d %s %s %s +%d -%d%s'):format(i, f.status, name, f.category, f.added, f.removed, mode)
  end
  return filter.clean(table.concat(rows, '\n'))
end

local function candidates(ctx)
  local items = {}
  local function add(priority, label, text, round, cleaned)
    if not text or text == '' then
      return
    end
    local item = {
      priority = priority,
      round = round or 0,
      order = #items + 1,
      label = label,
      text = '\n' .. label .. ':\n' .. (cleaned and text or filter.clean(text)) .. '\n',
    }
    items[#items + 1] = item
    return item
  end
  add(950, 'Staged inventory (file IDs)', M.inventory(ctx.files), nil, true)
  add(945, 'Project style', ctx.instructions)
  add(930, 'Structural evidence (not proof of intent)', ctx.behavior)
  add(940, 'Focus', ctx.focus)
  add(925, 'Possible motivation (not proof of changes)', ctx.intent)
  add(920, 'New test names and code comments (verify against the diff)', ctx.clues)
  for i, file in ipairs(ctx.files) do
    local label = 'File ' .. i
    add(905, label .. ' declaration hints (+added, -removed, ~header changed)', file.declarations)
    add(895, label .. ' details', file.note)
    local seen, strongest = {}, nil
    for j, hunk in ipairs(file.hunks) do
      local key = label .. ' ' .. hunk.header
      local priority = file.primary and 900 or file.category == 'test' and 880 or 820
      if hunk.same_as then
        priority = 805
      end
      local repeated = hunk.same_as and ('Same changed lines as file ' .. hunk.same_as)
      local item = add(priority, key, repeated or hunk.compact, j, true)
      if item then
        item.signal = hunk.replaced and 2 or hunk.behavior and 1 or 0
        if not repeated and (not strongest or item.signal > strongest.signal) then
          strongest = item
        end
        -- Buy changed lines first; only pay for surrounding context after coverage.
        if not repeated and hunk.full ~= hunk.compact and #hunk.full < 4000 then
          item.expanded = '\n' .. key .. ':\n' .. hunk.full .. '\n'
        end
        if not repeated and hunk.sample then
          item.short = '\n' .. key .. ' (sample only):\n' .. hunk.sample .. '\n'
        end
      end
      -- A short representation competes for space before any one file
      -- can spend the entire budget. Upgrade it after coverage and intent.
      if item and item.short and #item.short < #item.text then
        item.detail, item.text = item.text, item.short
      end
      for _, symbol in ipairs(hunk.symbols) do
        if not seen[symbol] then
          add(850, label .. ' enclosing context', symbol)
          seen[symbol] = true
        end
      end
    end
    -- One useful hunk per file before additional hunks from the same file.
    if strongest then
      strongest.coverage = true
    end
  end
  add(790, 'Recent titles (style only: vocabulary, scopes, detail; never copy content or breaking markers; the specification takes precedence)', ctx.style)
  add(700, 'Repository / branch', (ctx.repository or '') .. ' / ' .. (ctx.branch or ''))
  table.sort(items, function(a, b)
    if a.priority ~= b.priority then
      return a.priority > b.priority
    end
    if a.coverage ~= b.coverage then
      return a.coverage == true
    end
    if a.signal ~= b.signal and a.signal and b.signal then
      return a.signal > b.signal
    end
    if a.round ~= b.round then
      return a.round < b.round
    end
    return a.order < b.order
  end)
  return items
end

function M.pack(ctx, available)
  local items = candidates(ctx)
  local remaining, skipped, sampled = available, 0, 0
  local function expand()
    for _, level in ipairs { 'detail', 'expanded' } do
      for _, item in ipairs(items) do
        local upgrade = item[level]
        if item.selected and upgrade and #upgrade <= math.max(4000, available / 3) and #upgrade - #item.selected <= remaining then
          remaining = remaining + #item.selected - #upgrade
          item.selected = upgrade
        end
      end
    end
  end
  local expanded = false
  for _, item in ipairs(items) do
    if not expanded and item.priority < 800 then
      expand()
      expanded = true
    end
    if #item.text <= remaining then
      item.selected = item.text
    elseif item.priority == 950 then
      log().warn 'Inventory exceeds budget; using local subject instead of a partial inventory'
      return nil
    else
      skipped = skipped + 1
    end
    if item.selected then
      remaining = remaining - #item.selected
    end
  end
  if not expanded then
    expand()
  end
  local output, recap = {}, {}
  for i, item in ipairs(items) do
    if item.detail and item.selected == item.text then
      sampled = sampled + 1
    end
    if i <= 150 then
      log().debug(
        ('Context: %s priority=%d bytes=%d kept=%d'):format(
          item.label,
          item.priority,
          #(item.expanded or item.detail or item.text),
          item.selected and #item.selected or 0
        )
      )
    end
    if item.selected then
      if item.priority >= 920 and item.priority <= 940 then
        -- Keep the short intent recap adjacent to the final generation request.
        recap[#recap + 1] = item.selected
      else
        output[#output + 1] = item.selected
      end
    end
  end
  log().info(('Packed context: used=%d available=%d omitted=%d sampled=%d'):format(available - remaining, available, skipped, sampled))
  return table.concat(output) .. table.concat(recap), skipped + sampled > 0
end

return M
