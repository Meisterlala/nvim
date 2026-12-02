local M = {}

local upstream = 'https://github.com/jcreinhold/lean-fmt.git'
local join = vim.fs.joinpath
local cache = join(vim.fn.stdpath 'data', 'lean-fmt')
local toolchain_origin = 'leanprover/lean4:'
local running, attempted, fallback = {}, {}, {}
local releases, release_waiters

local function lean_version(value)
  local version = value:gsub('^v', '')
  if version:match '^%d+%.%d+%.%d+$' or version:match '^%d+%.%d+%.%d+%-rc%d+$' then
    return 'v' .. version
  end
end

local function root(buf)
  return vim.fs.root(buf, { 'lakefile.lean', 'lakefile.toml' })
end

local function notify(message, level)
  vim.notify(message, level, { title = 'lean-fmt' })
end

local function busy()
  notify('A formatter operation is already in progress.', vim.log.levels.WARN)
end

local function start_progress(message)
  local ok, handle = pcall(require, 'fidget.progress.handle')
  if ok then
    return handle.create { message = message, lsp_client = { name = 'lean-fmt' } }
  end
  notify(message)
end

local function finish_progress(progress, message, level)
  if progress then
    progress:finish()
  end
  if message then
    notify(message, level)
  end
end

local function formatter_revision(tag, version)
  if tag == version then
    return 0
  end
  if vim.startswith(tag, version) then
    return tonumber(tag:sub(#version + 1):match '^%-fmt%.(%d+)$')
  end
end

local function subdirs(dir)
  local paths = {}
  if vim.fn.isdirectory(dir) == 1 then
    for name, kind in vim.fs.dir(dir) do
      if kind == 'directory' then
        paths[name] = join(dir, name)
      end
    end
  end
  return paths
end

local function cached_builds(version)
  local builds = {}
  for tag, dir in pairs(subdirs(join(cache, version))) do
    local revision = formatter_revision(tag, version)
    if revision then
      builds[dir] = revision
    end
  end
  return builds
end

local function installed(version)
  local best, command = -1, nil
  for dir, revision in pairs(cached_builds(version)) do
    local candidate = join(dir, 'lean-fmt')
    if revision > best and vim.fn.executable(candidate) == 1 then
      best, command = revision, candidate
    end
  end
  return command or fallback[version], best
end

local function run(argv, cwd, callback, on_line, env)
  local opts = { cwd = cwd, text = true, env = env }
  local output = {}
  local function emit(line)
    if line == '' then
      return
    end
    output[#output + 1] = line
    if #output > 4 then
      table.remove(output, 1)
    end
    vim.schedule(function()
      on_line(line)
    end)
  end
  local function stream()
    local pending = ''
    return function(err, chunk)
      local text = pending .. (chunk or err or '')
      local start = 1
      for line, next_start in text:gmatch '([^\r\n]*)[\r\n]()' do
        emit(line)
        start = next_start
      end
      pending = text:sub(start)
      if not chunk then
        emit(pending)
      end
    end
  end
  if on_line then
    opts.stdout, opts.stderr = stream(), stream()
  end
  local ok, result = pcall(
    vim.system,
    argv,
    opts,
    vim.schedule_wrap(function(result)
      if on_line then
        result.stderr = table.concat(output, '\n')
      end
      callback(result)
    end)
  )
  if not ok then
    callback { code = 1, stderr = result }
  end
end

local function remove_paths(paths, callback)
  -- vim.fs.rm is synchronous, so run recursive cleanup off the editor thread.
  local work = vim.uv.new_work(function(...)
    for i = 1, select('#', ...) do
      local path = select(i, ...)
      local ok, err = pcall(vim.fs.rm, path, { recursive = true, force = true })
      if not ok then
        return tostring(err)
      end
    end
    return ''
  end, vim.schedule_wrap(callback))
  local ok, err = work:queue(unpack(paths))
  if not ok then
    callback(tostring(err))
  end
end

local function query_releases(callback)
  if release_waiters then
    release_waiters[#release_waiters + 1] = callback
    return
  end
  release_waiters = { callback }
  run({ 'git', 'ls-remote', '--tags', '--refs', upstream, 'refs/tags/v*' }, nil, function(result)
    if result.code == 0 then
      releases = {}
      for tag in result.stdout:gmatch 'refs/tags/([^%s]+)' do
        local base = tag:gsub('%-fmt%.%d+$', '')
        local version = lean_version(base)
        if version and tonumber(version:match '^v(%d+)') >= 4 then
          local revision = formatter_revision(tag, version)
          if revision and (not releases[version] or revision > releases[version].revision) then
            releases[version] = { tag = tag, revision = revision }
          end
        end
      end
    end
    local waiters = release_waiters
    release_waiters = nil
    for _, waiter in ipairs(waiters) do
      waiter(result)
    end
  end)
end

-- Rebuilds leave the working formatter in place until the replacement is ready.
local function publish(work, destination, force)
  local backup
  if force and vim.uv.fs_stat(destination) then
    backup = join(work, 'previous')
    local moved, err = vim.uv.fs_rename(destination, backup)
    if not moved then
      return 'Could not back up the formatter: ' .. tostring(err)
    end
  end

  local moved, err = vim.uv.fs_rename(join(work, 'bin'), destination)
  if moved or vim.fn.executable(join(destination, 'lean-fmt')) == 1 then
    return
  end
  if backup and not vim.uv.fs_rename(backup, destination) then
    return 'Could not publish the formatter. Previous build: ' .. backup, true
  end
  return 'Could not publish the formatter: ' .. tostring(err)
end

local function use_path_formatter(version, callback)
  local path = vim.fn.exepath 'lean-fmt'
  if path == '' then
    return callback 'No formatter release matches this Lean version.'
  end
  run({ path, '--version' }, nil, function(result)
    local built_for = result.code == 0 and result.stdout:match '%(Lean ([^)]+)%)'
    if not built_for or lean_version(built_for) ~= version then
      return callback 'No formatter release or installed build matches this Lean version.'
    end
    fallback[version] = path
    callback()
  end)
end

local function build_env()
  if vim.env.LEAN_NUM_THREADS == nil then
    local threads = math.max(1, math.floor(vim.uv.available_parallelism() * 0.8))
    return { LEAN_NUM_THREADS = tostring(threads) }
  end
end

local function build_release(version, tag, force, report, done)
  local dir = join(cache, version)
  vim.fn.mkdir(dir, 'p')
  local work, err = vim.uv.fs_mkdtemp(join(dir, '.build-XXXXXX'))
  if not work then
    return done('Could not create build directory: ' .. tostring(err))
  end

  local function finish(message, result, preserve_work)
    if not preserve_work then
      remove_paths({ work }, function() end)
    end
    done(message, result)
  end

  report 'Downloading formatter'
  run({ 'git', 'clone', '--progress', '--depth=1', '--branch', tag, upstream, work }, nil, function(clone)
    if clone.code ~= 0 then
      return finish('Could not download ' .. tag .. '.', clone)
    end
    report 'Building formatter from source'
    local bin = join(work, 'bin')
    run({ 'elan', 'run', '--install', toolchain_origin .. version, 'make', 'install', 'BINDIR=' .. bin }, work, function(build)
      if build.code ~= 0 or vim.fn.executable(join(bin, 'lean-fmt')) ~= 1 then
        return finish('Could not build ' .. tag .. '.', build)
      end
      local publish_error, preserve_work = publish(work, join(dir, tag), force)
      finish(publish_error, nil, preserve_work)
    end, function(line)
      local done_count, total = line:match '%[(%d+)/(%d+)%]'
      if done_count then
        report(('Building formatter (%s/%s tasks)'):format(done_count, total), true)
      end
    end, build_env())
  end, function(line)
    local percent = line:match 'Receiving objects:%s*(%d+)%%'
    if percent then
      report(('Downloading formatter (%s%%)'):format(percent), true)
    end
  end)
end

local function install(version, force)
  local current, current_revision = installed(version)
  if running[version] then
    if force then
      busy()
    end
    return
  end
  if not force and attempted[version] then
    return
  end
  running[version], attempted[version] = true, true
  local progress, last_message
  local function report(message, update_only)
    if message == last_message then
      return
    end
    last_message = message
    if progress then
      progress:report { message = message }
    elseif not update_only then
      progress = start_progress(message)
    end
  end
  local function finish(message, level)
    running[version] = nil
    finish_progress(progress, message, level)
  end
  local function fail(message, result)
    local detail = result and vim.trim((result.stderr or '') .. '\n' .. (result.stdout or '')) or ''
    if detail ~= '' then
      local lines = vim.split(detail, '\n')
      message = message .. '\n' .. table.concat(lines, '\n', math.max(1, #lines - 3))
    end
    if current and not force then
      finish('Update check failed; keeping the installed formatter.', vim.log.levels.WARN)
    else
      finish(message .. '\nRetry with :LeanFmtInstall.', vim.log.levels.ERROR)
    end
  end

  query_releases(function(result)
    if result.code ~= 0 then
      return fail('Could not query releases.', result)
    end
    local release = releases[version]
    if not release then
      -- Some Lean releases have no upstream formatter tag. An existing build can still match.
      return use_path_formatter(version, function(err)
        if err then
          return fail(err)
        end
        finish()
      end)
    end
    if not force and release.revision <= current_revision then
      return finish()
    end
    build_release(version, release.tag, force, report, function(err, build)
      if err then
        return fail(err, build)
      end
      finish()
    end)
  end)
end

local function buffer_dir(buf)
  local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(buf))
  return dir and vim.fn.isdirectory(dir) == 1 and dir or vim.uv.cwd()
end

-- lean-fmt expects a Lake workspace even for stdin. Use a private, dependency-free one
-- for loose files, so they can be formatted without creating files next to them.
local function scratch_root(version)
  return join(cache, version, 'scratch')
end

local function prepare_scratch(version)
  local dir = scratch_root(version)
  vim.fn.mkdir(dir, 'p')
  for name, contents in pairs {
    ['lean-toolchain'] = toolchain_origin .. version,
    ['lakefile.toml'] = 'name = "lean_fmt_scratch"',
  } do
    local path = join(dir, name)
    if vim.fn.filereadable(path) == 0 then
      vim.fn.writefile({ contents }, path)
    end
  end
end

function M.prepare(buf, force)
  local project = root(buf)
  local cwd = project or buffer_dir(buf)
  run({ 'lean', '--version' }, cwd, function(result)
    if not vim.api.nvim_buf_is_valid(buf) or (root(buf) or buffer_dir(buf)) ~= cwd then
      return
    end
    local resolved = result.code == 0 and result.stdout:match '^Lean %(version ([%w.%-]+),'
    local version = resolved and lean_version(resolved)
    if not version then
      notify('Could not resolve a supported Lean release in ' .. cwd, vim.log.levels.WARN)
      return
    end
    if not project then
      local ok, err = pcall(prepare_scratch, version)
      if not ok then
        return notify('Could not set up a workspace for standalone files: ' .. tostring(err), vim.log.levels.ERROR)
      end
    end
    vim.b[buf].lean_fmt_version = version
    install(version, force)
  end)
end

local function cached_versions()
  local versions = {}
  for version in pairs(subdirs(cache)) do
    if version == lean_version(version) and next(cached_builds(version)) then
      versions[version] = true
    end
  end
  return versions
end

local function complete(versions, lead)
  local matches = {}
  for version in pairs(versions) do
    local candidate = lead:match '^%d' and version:sub(2) or version
    if vim.startswith(candidate, lead) then
      matches[#matches + 1] = candidate
    end
  end
  table.sort(matches)
  return matches
end

local function uninstall(versions)
  local paths = {}
  for version in pairs(versions) do
    if running[version] then
      return busy()
    end
    vim.list_extend(paths, vim.tbl_keys(cached_builds(version)))
  end
  if #paths == 0 then
    return notify('No Neovim-managed formatter builds to remove.', vim.log.levels.INFO)
  end
  for version in pairs(versions) do
    running[version], attempted[version] = true, true
  end
  local progress = start_progress 'Removing cached formatter builds'
  remove_paths(paths, function(err)
    for version in pairs(versions) do
      running[version] = nil
    end
    if err == '' then
      finish_progress(progress, 'Removed the cached formatter builds.', vim.log.levels.INFO)
    else
      finish_progress(progress, 'Could not remove the cached formatter builds: ' .. err, vim.log.levels.ERROR)
    end
  end)
end

function M.setup_commands()
  local function parse(value)
    local version = lean_version(value)
    if not version then
      notify('Expected a Lean version such as v4.35.0.', vim.log.levels.ERROR)
    end
    return version
  end
  vim.api.nvim_create_user_command('LeanFmtInstall', function(opts)
    if opts.args == '' then
      M.prepare(vim.api.nvim_get_current_buf(), true)
    else
      local version = parse(opts.args)
      if version then
        install(version, true)
      end
    end
  end, {
    nargs = '?',
    desc = 'Rebuild lean-fmt for the given or active Lean version',
    complete = function(lead)
      if not releases and not release_waiters then
        query_releases(function() end)
      end
      local versions = vim.tbl_extend('force', cached_versions(), releases or {})
      local active = vim.b.lean_fmt_version
      if active then
        versions[active] = true
      end
      return complete(versions, lead)
    end,
  })
  vim.api.nvim_create_user_command('LeanFmtUninstall', function(opts)
    local version = parse(opts.args)
    if version then
      uninstall { [version] = true }
    end
  end, {
    nargs = 1,
    desc = 'Remove Neovim-managed lean-fmt builds for a Lean version',
    complete = function(lead)
      return complete(cached_versions(), lead)
    end,
  })
  vim.api.nvim_create_user_command('LeanFmtUninstallAll', function()
    if next(running) then
      busy()
    else
      uninstall(cached_versions())
    end
  end, { desc = 'Remove all Neovim-managed lean-fmt builds' })
end

function M.formatter()
  return {
    command = function(_, ctx)
      local version = vim.b[ctx.buf].lean_fmt_version
      return (version and installed(version)) or join(cache, 'not-installed')
    end,
    args = function(_, ctx)
      return { 'format', '-', '--stdin-filename', root(ctx.buf) and '$FILENAME' or 'Scratch.lean' }
    end,
    cwd = function(_, ctx)
      local version = vim.b[ctx.buf].lean_fmt_version
      return root(ctx.buf) or (version and scratch_root(version))
    end,
    require_cwd = true,
  }
end

return M
