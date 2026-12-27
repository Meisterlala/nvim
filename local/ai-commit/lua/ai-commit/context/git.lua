local log = require('ai-commit.log').get
local M = {}

function M.comment_char()
  local result = vim.fn.system({ 'git', 'config', 'core.commentChar' }):gsub('%s+$', '')
  return (vim.v.shell_error ~= 0 or result == '' or result == 'auto') and '#' or result
end

-- Read raw records and numstat together. With -z paths (including tabs and
-- newlines) are literal, and renames have two separate path fields.
function M.parse(raw)
  local fields = vim.split(raw, '\0', { plain = true })
  local i, files = 1, {}
  local function take()
    i = i + 1
    return assert(fields[i - 1], 'incomplete Git index record')
  end
  while fields[i] and fields[i]:sub(1, 1) == ':' do
    local before, after, old, new, status = take():match '^:(%d+) (%d+) (%x+) (%x+) (%u)'
    assert(status and status ~= 'U', 'unmerged or unreadable Git index')
    local file = { status = status, old = old, new = new, path = take(), before = before, after = after, hunks = {} }
    if status == 'R' or status == 'C' then
      file.from, file.path = file.path, take()
    end
    files[#files + 1] = file
  end
  for _, file in ipairs(files) do
    local added, removed, path = take():match '^([^\t]+)\t([^\t]+)\t(.*)$'
    if path == '' then
      take()
      path = take()
    end
    assert(path == file.path, 'Git inventory and numstat disagree')
    file.binary = added == '-'
    file.added, file.removed = tonumber(added) or 0, tonumber(removed) or 0
  end
  return files
end

-- All content reads use object IDs from this snapshot. No checkout or
-- working-tree reads, even when only part of a file has been staged.
function M.snapshot(git)
  return git { 'diff', '--cached', '--raw', '--numstat', '-z', '--no-abbrev', '--no-ext-diff', '--no-textconv', '--find-renames' }
end

-- Use the index version of .gitattributes. An ignored path never reaches
-- the model, including through the inventory or rename source.
function M.exclude(git, files)
  local paths = {}
  for _, file in ipairs(files) do
    paths[#paths + 1] = file.path
    if file.from then
      paths[#paths + 1] = file.from
    end
  end
  local data = git({ 'check-attr', '--cached', '-z', '--stdin', 'ai-commit-ignore' }, table.concat(paths, '\0') .. '\0')
  if not data then
    return {}
  end
  local fields, excluded = vim.split(data, '\0', { plain = true }), {}
  for i = 1, #fields - 2, 3 do
    local value = fields[i + 2]
    excluded[fields[i]] = value == 'set' or value == 'true'
  end
  return vim.tbl_filter(function(file)
    return not excluded[file.path] and not excluded[file.from]
  end, files)
end

function M.metadata(await, ctx, history)
  local jobs = { root = { 'rev-parse', '--show-toplevel' }, branch = { 'branch', '--show-current' } }
  if history then
    jobs.email = { 'config', 'user.email' }
    jobs.recent = { 'log', '-40', '--no-merges', '--format=%ae%x09%s' }
  end
  ctx.history = {}
  local personal, repo, related = {}, {}, {}
  local args = { 'log', '-12', '--no-merges', '--format=%s', '--' }
  for _, file in ipairs(ctx.files) do
    if not file.omit and file.category ~= 'lock' then
      local path = file.from or file.path
      local target = file.status == 'A' and vim.fs.dirname(path) or path
      if target ~= '.' then
        args[#args + 1] = ':(top,literal)' .. target
      end
      if #args == 17 then
        break
      end
    end
  end
  if history and #args > 5 then
    jobs.related = args
  end
  -- Metadata is optional and independent of blob reads. Bound slow history
  -- walks so a large repository cannot stall the whole request.
  local results = {}
  await('git metadata', 1200, function(done)
    local pending = vim.tbl_count(jobs)
    for key, command in pairs(jobs) do
      vim.system(vim.list_extend({ 'git' }, command), { cwd = ctx.cwd, timeout = 1000 }, function(result)
        if result.code == 0 then
          results[key] = result.stdout
        end
        pending = pending - 1
        if pending == 0 then
          done(true)
        end
      end)
    end
  end)
  ctx.root = vim.trim(results.root or '')
  ctx.repository = vim.fs.basename(ctx.root)
  ctx.branch = vim.trim(results.branch or '')
  if not history then
    return
  end
  local email = vim.trim(results.email or '')
  for subject in (results.related or ''):gmatch '[^\n]+' do
    related[#related + 1] = subject
  end
  for author, subject in (results.recent or ''):gmatch '([^\t\n]+)\t([^\n]+)' do
    repo[#repo + 1] = subject
    if author == email then
      personal[#personal + 1] = subject
    end
  end
  local examples, seen = {}, {}
  local function take(subjects, count)
    for _, subject in ipairs(subjects) do
      local key = subject:lower()
      ctx.history[key] = true
      if count > 0 and not seen[key] and #subject <= 180 then
        seen[key] = true
        examples[#examples + 1] = '- ' .. subject
        count = count - 1
      end
    end
  end
  take(related, 3)
  take(personal, 2)
  take(repo, 5 - #examples)
  ctx.style = table.concat(examples, '\n')
end

function M.blobs(git, files, options)
  local ids, seen = {}, {}
  for _, file in ipairs(files) do
    if not file.omit and file.old ~= file.new then
      for _, id in ipairs { file.old, file.new } do
        if not seen[id] and not id:match '^0+$' then
          ids[#ids + 1], seen[id] = id, true
        end
      end
    end
  end
  if #ids == 0 then
    return {}
  end
  local function batch(flag, list)
    return git({ 'cat-file', flag }, table.concat(list, '\n') .. '\n') or ''
  end
  local sizes = {}
  for id, size in batch('--batch-check', ids):gmatch '(%x+) blob (%d+)\n' do
    sizes[id] = tonumber(size)
  end
  local selected, total = {}, 0
  for _, id in ipairs(ids) do
    local size = sizes[id]
    if size and size <= options.max_blob_bytes and total + size <= options.max_snapshot_bytes then
      selected[#selected + 1] = id
      total = total + size
    end
  end
  log().debug(('Snapshot: blobs=%d selected=%d bytes=%d'):format(#ids, #selected, total))
  if #selected == 0 then
    return {}
  end
  local data, blobs, pos = batch('--batch', selected), {}, 1
  for _, id in ipairs(selected) do
    local end_header = data:find('\n', pos, true)
    if not end_header or data:sub(pos, end_header - 1) ~= id .. ' blob ' .. sizes[id] then
      break
    end
    blobs[id] = data:sub(end_header + 1, end_header + sizes[id])
    pos = end_header + sizes[id] + 2
  end
  return blobs
end

return M
