local M = {}

local DESCRIPTION_TARGET_MAX = 100
local DESCRIPTION_HARD_MAX = 120
local BODY_MAX = 80
local BODY_CHAR_HARD_MAX = 800
local BODY_LINE_HARD_MAX = 8

local function valid_footer(line)
  if line:match '^BREAKING CHANGE: .+$' then
    return true
  end
  return line:match '^[A-Za-z0-9-]+: .+$' ~= nil or line:match '^[A-Za-z0-9-]+ #%S.*$' ~= nil
end

local function looks_like_footer(line)
  return line:match '^[A-Z][A-Z ]*: ?' ~= nil or line:match '^[A-Za-z0-9-]+[:#]' ~= nil or line:match '^[A-Za-z0-9-]+ #%S*' ~= nil
end

local function wrap_line(line, limit)
  if #line <= limit or line:match '^%s*$' then
    return { line }
  end

  local wrapped = {}
  local current = ''
  for word in line:gmatch '%S+' do
    if current == '' then
      current = word
    elseif #current + 1 + #word <= limit then
      current = current .. ' ' .. word
    else
      table.insert(wrapped, current)
      current = word
    end
  end
  if current ~= '' then
    table.insert(wrapped, current)
  end
  return wrapped
end

local function split_one_line_message(message)
  local prefix, description = message:match '^([^:]+: )(.+)$'
  if not prefix or not description or #description <= DESCRIPTION_HARD_MAX then
    return message
  end

  local first_sentence, rest = description:match '^([^%.]+)%.%s+(.+)$'
  if not first_sentence or not rest then
    return message
  end

  return prefix .. first_sentence:gsub('%s+$', '') .. '\n\n' .. rest:gsub('%.%s*$', '')
end

local function parse_first_line(first_line)
  local prefix, description = first_line:match '^([^:]+): (.+)$'
  if not prefix or not description then
    return nil
  end

  local type_name, scope = prefix:match '^([%a][%w-]*)%(([^()]+)%)!?$'
  if type_name and scope then
    return { prefix = prefix, description = description }
  end

  type_name = prefix:match '^([%a][%w-]*)!?$'
  if type_name then
    return { prefix = prefix, description = description }
  end

  return nil
end

---@param failures string[]
---@param warnings string[]
---@param message string
---@param max_body integer
local function check_lines(failures, warnings, message, max_body)
  local lines = vim.split(message or '', '\n', { plain = true })
  local first_line = lines[1] or ''
  local parsed_first_line = parse_first_line(first_line)

  if first_line == '' then
    table.insert(failures, 'missing first line with <type>[optional scope]: <description>')
  elseif not parsed_first_line then
    table.insert(failures, 'first line must match Conventional Commits: <type>[optional scope][optional !]: <description>')
  end

  if parsed_first_line then
    local description = parsed_first_line.description
    if
      not description:find '%S'
      or vim.tbl_contains({ 'update files', 'update code', 'make changes', 'update stuff', 'fix bug', 'misc changes', 'various changes' }, description:lower())
    then
      table.insert(failures, 'describe the specific effect of the change')
    end
    local description_length_message = string.format('description is %d chars; max is %d', #description, DESCRIPTION_TARGET_MAX)
    if #description > DESCRIPTION_HARD_MAX then
      table.insert(failures, description_length_message)
    elseif #description > DESCRIPTION_TARGET_MAX then
      table.insert(warnings, description_length_message)
    end

    if description:match 'BREAKING CHANGE' then
      table.insert(failures, 'BREAKING CHANGE must be a separate footer, not part of the description')
    end
    if #description <= DESCRIPTION_HARD_MAX then
      if description:match '%.$' then
        table.insert(failures, 'description must not end with a period')
      end
      if description:match '^%u' then
        table.insert(failures, 'description should start lowercase')
      end
    end
  end

  if #lines > 1 then
    if lines[2] ~= '' then
      table.insert(failures, 'body or footer(s) must be separated from the first line by one blank line')
    end
    if #lines == 2 then
      table.insert(failures, 'message must not end with a dangling blank line')
    end
    if lines[3] == '' then
      table.insert(failures, 'message must not contain multiple blank lines after the first line')
    end
  end

  local blank_run = 0
  local possible_footer_block = #lines > 2 and lines[2] == ''
  local body_chars = 0
  local body_lines = 0
  local in_footer = false
  for idx = 3, #lines do
    local line = lines[idx]
    if #line > max_body then
      table.insert(failures, string.format('line %d is %d chars; max is %d', idx, #line, max_body))
    end
    if line == '' then
      blank_run = blank_run + 1
      if blank_run > 1 then
        table.insert(failures, 'message must not contain repeated blank lines')
      end
      possible_footer_block = true
    else
      blank_run = 0
      if line:lower():match '^breaking[ %-]change:' and not line:match '^BREAKING[ %-]CHANGE: .+' then
        table.insert(failures, 'use uppercase BREAKING CHANGE: or BREAKING-CHANGE: followed by a description')
      end
      if possible_footer_block and valid_footer(line) then
        in_footer = true
        possible_footer_block = true
      elseif possible_footer_block and looks_like_footer(line) then
        table.insert(failures, string.format('line %d looks like an invalid footer', idx))
        possible_footer_block = false
      else
        possible_footer_block = false
      end
      if line:match '^%s*[-*+]%s+' then
        table.insert(failures, string.format('line %d must not use markdown list formatting', idx))
      end
      if not in_footer then
        body_chars = body_chars + #line
        body_lines = body_lines + 1
      end
    end
  end
  if body_chars > BODY_CHAR_HARD_MAX then
    table.insert(failures, string.format('body is %d chars; max is %d', body_chars, BODY_CHAR_HARD_MAX))
  end
  if body_lines > BODY_LINE_HARD_MAX then
    table.insert(failures, string.format('body is %d lines; max is %d', body_lines, BODY_LINE_HARD_MAX))
  end
end

---@param message string|nil
---@return table
function M.validate(message, ctx)
  local failures = {}
  local warnings = {}
  if type(message) ~= 'string' or message:match '^%s*$' then
    return { valid = false, failures = { 'message is empty' }, warnings = warnings }
  end

  if message:find '```' then
    table.insert(failures, 'message must not include markdown code fences')
  end
  if message:find '^%s' or message:find '%s$' then
    table.insert(failures, 'message must not have leading or trailing whitespace')
  end

  check_lines(failures, warnings, message, BODY_MAX)
  if ctx then
    local subject = message:match '^[^\n]+' or ''
    local kind = subject:lower():match '^([%a][%w-]*)'
    if (ctx.only == 'test' or ctx.only == 'docs') and (kind == 'feat' or kind == 'perf') then
      table.insert(failures, 'only ' .. ctx.only .. ' files changed; describe their purpose, not a new runtime capability')
    end
    if ctx.history and ctx.history[subject:lower()] then
      table.insert(failures, 'do not repeat an earlier commit; describe this staged change')
    end
    if message:find '#%d' then
      local refs = {}
      local function collect(text)
        for ref in (text or ''):gmatch '#%d+' do
          refs[ref] = true
        end
      end
      collect(ctx.branch)
      for _, file in ipairs(ctx.files) do
        for _, hunk in ipairs(file.hunks or {}) do
          collect(hunk.compact)
        end
      end
      for ref in message:gmatch '#%d+' do
        if not refs[ref] and not (ctx.user_refs and ctx.user_refs[ref]) then
          table.insert(failures, 'omit issue references not supported by the staged evidence')
          break
        end
      end
    end
    local changed = false
    for _, file in ipairs(ctx.files) do
      if file.status ~= 'A' then
        changed = true
      end
    end
    local breaking = message:match '^[^\n:]+!:' or message:find '\nBREAKING[ %-]CHANGE: '
    if breaking and not changed then
      table.insert(failures, 'no evidence for an incompatible public change; omit breaking markers')
    end
  end
  return { valid = #failures == 0, failures = failures, warnings = warnings }
end

---@param message string|nil
---@return string|nil
function M.normalize(message)
  if type(message) ~= 'string' then
    return nil
  end

  local trimmed = vim.trim(message:gsub('\r\n', '\n'))
  if not trimmed:find('\n', 1, true) then
    trimmed = split_one_line_message(trimmed)
  end

  local lines = vim.split(trimmed, '\n', { plain = true })
  local subject = vim.trim(lines[1]):gsub('%.+$', ''):gsub('%s+', ' ')
  subject = subject:gsub('^`([^`]+)`$', '%1'):gsub('^%*%*([^*]+)%*%*$', '%1')
  subject = subject:gsub('^([%a][%w%-]*%b()!?)%s*:%s*', '%1: '):gsub('^([%a][%w%-]*!?)%s*:%s*', '%1: ')
  subject = subject:gsub('^(%a+)', string.lower):gsub('^([^:]+: )(%u)', function(prefix, initial)
    return prefix .. initial:lower()
  end)
  local normalized, paragraph = { subject }, {}
  local function flush()
    if #paragraph == 0 then
      return
    end
    normalized[#normalized + 1] = ''
    vim.list_extend(normalized, wrap_line(table.concat(paragraph, ' '), BODY_MAX))
    paragraph = {}
  end
  local footer, blank, repeats = false, true, 0
  for idx = 2, #lines do
    local line = vim.trim(lines[idx]):gsub('^[-*+]%s+', '')
    if line:lower():match '^breaking[ %-]change:%s*%S' then
      line = 'BREAKING CHANGE: ' .. line:gsub('^[^:]+:%s*', '')
      -- Display an already-declared break in one-line logs, too. Validation
      -- still accepts either Conventional Commits representation on its own.
      normalized[1] = normalized[1]:gsub('^([%a][%w%-]*%b()): ', '%1!: '):gsub('^([%a][%w%-]*): ', '%1!: ')
    end
    if line == '' then
      flush()
      blank = true
    elseif footer or valid_footer(line) then
      flush()
      if not footer or blank then
        normalized[#normalized + 1] = ''
      end
      footer, blank = true, false
      vim.list_extend(normalized, wrap_line(line, BODY_MAX))
    else
      -- Reflow complete paragraphs, not each already-wrapped input line.
      -- Repeated identical lines are model loops, not additional rationale.
      if paragraph[#paragraph] == line then
        repeats = repeats + 1
      else
        paragraph[#paragraph + 1] = line
      end
      blank = false
    end
  end
  if not footer and #normalized == 1 and #paragraph == 1 and repeats >= BODY_LINE_HARD_MAX then
    return subject
  end
  flush()
  return table.concat(normalized, '\n')
end

---@param result table
---@return string
function M.format_failures(result)
  if not result or not result.failures or #result.failures == 0 then
    return 'No heuristic failures.'
  end

  local lines = {}
  for _, failure in ipairs(result.failures) do
    table.insert(lines, '- ' .. failure)
  end
  for _, warning in ipairs(result.warnings or {}) do
    table.insert(lines, '- warning: ' .. warning)
  end
  return table.concat(lines, '\n')
end

return M
