local config = require 'ai-commit.config'
local M = {}

local models = require 'ai-commit.attribution.models'

local function meaningful(line)
  line = vim.trim(line)
  if line ~= '[long line omitted]' and #line <= 1000 and #line:gsub('[^%w]', '') >= 4 then
    return line
  end
end

-- Index adjacent meaningful additions within one file and one change block.
-- Repeated pairs and pairs claimed by different models are ambiguous.
local function sequence(visit)
  local previous
  return function(line)
    if not line then
      previous = nil
      return
    end
    local text = meaningful(line)
    if not text then
      return
    end
    visit(previous and previous .. '\0' .. text)
    previous = text
  end
end

function M.new(ctx, now)
  local opts = config.values.attribution
  if not opts.enabled or not ctx.root or ctx.root == '' then
    return
  end
  local files, total = {}, 0
  for _, file in ipairs(ctx.files) do
    if not file.omit and file.category ~= 'lock' and file.note ~= 'whitespace changes only' then
      if #file.hunks == 0 then
        total = total + file.added
      end
      local pairs_by_text = {}
      files[vim.fs.joinpath(ctx.root, file.path)] = pairs_by_text
      local add = sequence(function(key)
        total = total + 1
        if key then
          if pairs_by_text[key] == nil then
            pairs_by_text[key] = total
          else
            pairs_by_text[key] = false
          end
        end
      end)
      for _, hunk in ipairs(file.hunks) do
        add(nil)
        for line in hunk.full:gmatch '[^\n]+' do
          add(line:match '^%+(.*)')
        end
      end
    end
  end
  if total < opts.min_lines then
    return
  end
  local cutoff = (now or os.time()) - opts.lookback_hours * 3600
  local owners = {}
  local tracker = { since = cutoff * 1000, iso = os.date('!%Y-%m-%dT%H:%M:%S', cutoff) }
  function tracker.record(cwd, provider, model, path, text)
    if type(path) ~= 'string' or type(text) ~= 'string' or #text > config.values.max_blob_bytes then
      return
    end
    local index = files[vim.fs.normalize(path:sub(1, 1) == '/' and path or vim.fs.joinpath(cwd, path))]
    if not index then
      return
    end
    local author = models.identity(provider, model) or false
    local add = sequence(function(key)
      local i = index[key]
      if not i then
        return
      end
      for n = i - 1, i do
        if owners[n] == nil then
          owners[n] = author
        elseif owners[n] ~= author then
          owners[n] = false
        end
      end
    end)
    for line in text:gmatch '[^\n]+' do
      add(line)
    end
  end
  function tracker.edit(cwd, provider, model, path, old, new)
    if type(old) ~= 'string' or type(new) ~= 'string' or #old + #new > 2 * config.values.max_blob_bytes then
      return
    end
    -- Appending to an unterminated snippet must not claim its old last line.
    old, new = old:gsub('\n?$', '\n'), new:gsub('\n?$', '\n')
    local lines = vim.split(new, '\n', { plain = true })
    for _, span in ipairs(vim.text.diff(old, new, { result_type = 'indices' })) do
      if span[4] > 0 then
        tracker.record(cwd, provider, model, path, table.concat(lines, '\n', span[3], span[3] + span[4] - 1))
      end
    end
  end
  function tracker.authors()
    local counts, authors = {}, {}
    for _, author in pairs(owners) do
      if author then
        counts[author] = (counts[author] or 0) + 1
      end
    end
    for author, count in pairs(counts) do
      if count >= opts.min_lines and count / total >= opts.min_contribution then
        table.insert(authors, author)
      end
    end
    table.sort(authors, function(a, b)
      if counts[a] == counts[b] then
        return a < b
      end
      return counts[a] > counts[b]
    end)
    if not opts.multiple_models and #authors > 1 then
      return { authors[1] }
    end
    return authors
  end
  return tracker
end

return M
