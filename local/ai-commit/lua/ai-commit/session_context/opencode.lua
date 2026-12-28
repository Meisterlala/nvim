local config = require 'ai-commit.config'
local log = require('ai-commit.log').get
local util = require 'ai-commit.util'

local M = {}

---@param value string
---@return string
local function sql_quote(value)
  return "'" .. tostring(value):gsub("'", "''") .. "'"
end

---@param message table
---@return string
local function message_text(message)
  local parts = {}
  for _, part in ipairs(message.parts or {}) do
    if type(part) == 'string' and part ~= '' then
      table.insert(parts, part)
    end
  end
  return util.strip_ignored_context_blocks(util.strip_relevant_memories(table.concat(parts, '\n')))
end

---@param selected table[]
---@param seen table
---@param message table|nil
local function add_selected(selected, seen, message)
  if not message or seen[message.id] then
    return
  end
  seen[message.id] = true
  table.insert(selected, { message = message })
end

---@param item table
---@param max_message_chars integer
---@param label string
---@return string|nil
local function format_message(item, max_message_chars, label)
  local text = vim.trim(util.truncate_text(message_text(item.message), max_message_chars))
  if text == '' then
    return nil
  end
  text = vim.trim(text:gsub('```', ''))
  if text == '' then
    return nil
  end

  return string.format('%s:\n```\n%s\n```', label, text)
end

---@param messages table[]
---@return string|nil
local function build_transcript(messages)
  local logger = log()
  local opts = config.values.opencode_context or {}
  local max_message_chars = opts.max_message_chars or 5000
  local max_transcript_chars = opts.max_transcript_chars or 30000
  local user_limit = opts.recent_user_messages or 4

  local first_user = nil
  local final_assistant = nil
  local usable_messages = {}
  local user_indexes = {}

  for index, message in ipairs(messages) do
    local text = message_text(message)
    if text ~= '' then
      table.insert(usable_messages, message)
      if message.role == 'user' then
        first_user = first_user or message
        table.insert(user_indexes, index)
      elseif message.role == 'assistant' then
        final_assistant = message
      end
    end
  end

  local selected = {}
  local seen = {}
  if first_user then
    add_selected(selected, seen, first_user)
  end

  local tail = {}

  local conversation_start = nil
  local wanted_user_count = 0
  for user_index = #user_indexes, 1, -1 do
    if not first_user or messages[user_indexes[user_index]] ~= first_user then
      conversation_start = user_indexes[user_index]
      wanted_user_count = wanted_user_count + 1
      if wanted_user_count >= user_limit then
        break
      end
    end
  end

  if conversation_start then
    for index, message in ipairs(messages) do
      if index >= conversation_start then
        if message ~= final_assistant and (message.role == 'user' or message.role == 'assistant') then
          add_selected(tail, seen, message)
        end
      end
    end
  end

  if final_assistant then
    add_selected(tail, seen, final_assistant)
  end

  if #selected == 0 then
    logger.debug('OpenCode transcript selection found no usable messages (messages=' .. tostring(#messages) .. ')')
    return nil
  end

  local lines = {}
  for _, item in ipairs(selected) do
    local formatted = format_message(item, max_message_chars, 'initial user message')
    if formatted then
      table.insert(lines, formatted)
    end
  end

  if #tail > 0 then
    table.insert(lines, 'Tail of the Session:')
    for _, item in ipairs(tail) do
      local label = item.message == final_assistant and 'final assistant response' or item.message.role == 'user' and 'user message' or 'assistant response'
      local formatted = format_message(item, max_message_chars, label)
      if formatted then
        table.insert(lines, formatted)
      end
    end
  end

  if #lines == 0 then
    logger.debug('OpenCode transcript selection was empty after formatting (messages=' .. tostring(#messages) .. ')')
    return nil
  end

  local transcript = util.truncate_text(table.concat(lines, '\n\n'), max_transcript_chars)
  logger.debug(
    string.format(
      'OpenCode transcript built (messages=%d usable=%d users=%d selected=%d chars=%d)',
      #messages,
      #usable_messages,
      #user_indexes,
      #selected,
      #transcript
    )
  )
  return transcript
end

---@param rows table[]
---@return table[]
local function parse_messages(rows)
  local logger = log()
  local messages = {}
  local by_id = {}
  local text_parts = 0

  for _, row in ipairs(rows) do
    local message = by_id[row.message_id]
    if not message then
      message = {
        id = row.message_id,
        role = row.message_role,
        time_created = row.message_time,
        parts = {},
      }
      by_id[row.message_id] = message
      table.insert(messages, message)
    end

    if type(row.part_text) == 'string' and row.part_text ~= '' then
      table.insert(message.parts, row.part_text)
      text_parts = text_parts + 1
    end
  end

  logger.debug(string.format('OpenCode parsed messages (rows=%d messages=%d text_parts=%d)', #rows, #messages, text_parts))
  return messages
end

---@param db_path string
---@param session table
---@param callback function(table|nil)
---@param status_callback function(string)|nil
local function read_session_messages(db_path, session, callback, status_callback)
  local logger = log()
  local Job = require 'plenary.job'
  local opts = config.values.opencode_context or {}
  local max_part_chars = math.max(1000, math.floor((opts.max_message_chars or 5000) * 1.2))
  if status_callback then
    status_callback 'OpenCode: Loading session context'
  end
  logger.debug('Reading OpenCode session messages for session=' .. tostring(session.id))
  local sql = table.concat({
    "select m.id as message_id, m.time_created as message_time, json_extract(m.data, '$.role') as message_role,",
    "p.id as part_id, p.time_created as part_time, substr(json_extract(p.data, '$.text'), 1, " .. tostring(max_part_chars) .. ') as part_text',
    "from message m left join part p on p.message_id = m.id and json_extract(p.data, '$.type') = 'text'",
    'where m.session_id = ' .. sql_quote(session.id),
    'order by m.time_created asc, p.time_created asc, p.id asc;',
  }, ' ')

  Job:new({
    command = 'sqlite3',
    args = { '-json', db_path, sql },
    on_exit = vim.schedule_wrap(function(job, code)
      if code ~= 0 then
        logger.debug('OpenCode message lookup failed: ' .. table.concat(job:stderr_result(), '\n'))
        callback(nil)
        return
      end

      local ok, rows = pcall(vim.json.decode, table.concat(job:result(), '\n'))
      if not ok or type(rows) ~= 'table' then
        logger.debug('OpenCode message lookup returned invalid JSON for session=' .. tostring(session.id))
        callback(nil)
        return
      end

      local transcript = build_transcript(parse_messages(rows))
      if not transcript then
        logger.debug('OpenCode session had no transcript after filtering session=' .. tostring(session.id))
        callback(nil)
        return
      end

      logger.debug(
        string.format('OpenCode session context ready (session=%s title=%s transcript_chars=%d)', tostring(session.id), tostring(session.title), #transcript)
      )
      callback {
        provider = 'opencode',
        label = 'OpenCode',
        title = session.title or session.id,
        directory = session.directory or vim.fn.getcwd(),
        transcript = transcript,
        updated_at = tonumber(session.time_updated),
      }
    end),
  }):start()
end

---@param callback function(table|nil)
---@param status_callback function(string)|nil
function M.get_recent(callback, status_callback)
  local opts = config.values.opencode_context or {}
  local logger = log()
  if config.values.context and config.values.context.opencode == false then
    logger.debug 'OpenCode context disabled'
    callback(nil)
    return
  end

  local db_path = opts.db_path
  if type(db_path) ~= 'string' or db_path == '' or not vim.uv.fs_stat(db_path) then
    logger.debug('OpenCode context DB unavailable: ' .. tostring(db_path))
    callback(nil)
    return
  end

  local Job = require 'plenary.job'
  local cwd = vim.fn.getcwd()
  local since_ms = math.floor(os.time() * 1000) - (opts.recent_ms or 60 * 60 * 1000)
  if status_callback then
    status_callback 'OpenCode: Loading session context'
  end
  logger.debug(
    string.format('Looking for recent OpenCode session (cwd=%s db=%s recent_ms=%s since_ms=%s)', cwd, db_path, tostring(opts.recent_ms), tostring(since_ms))
  )
  local sql = table.concat({
    'select id, title, directory, time_updated from session',
    'where directory = ' .. sql_quote(cwd),
    'and time_updated >= ' .. tostring(since_ms),
    'order by time_updated desc limit 1;',
  }, ' ')

  Job:new({
    command = 'sqlite3',
    args = { '-json', db_path, sql },
    on_exit = vim.schedule_wrap(function(job, code)
      if code ~= 0 then
        logger.debug('OpenCode session lookup failed: ' .. table.concat(job:stderr_result(), '\n'))
        callback(nil)
        return
      end

      local ok, sessions = pcall(vim.json.decode, table.concat(job:result(), '\n'))
      if not ok or type(sessions) ~= 'table' or not sessions[1] then
        logger.debug('No recent OpenCode session found for cwd=' .. cwd)
        callback(nil)
        return
      end

      logger.debug(
        string.format(
          'Recent OpenCode session found (id=%s title=%s updated=%s)',
          tostring(sessions[1].id),
          tostring(sessions[1].title),
          tostring(sessions[1].time_updated)
        )
      )
      read_session_messages(db_path, sessions[1], callback, status_callback)
    end),
  }):start()
end

-- Separate from transcript lookup: tool inputs never enter a prompt, and the
-- author may have worked in a different session from the latest conversation.
function M.collect_edits(tracker, await, cwd)
  local db = config.values.opencode_context.db_path
  if not vim.uv.fs_stat(db) then
    return
  end
  local sql = ([=[
    select json_extract(m.data,'$.modelID') model, json_extract(m.data,'$.providerID') provider,
           json_extract(p.data,'$.tool') tool, json_extract(p.data,'$.state.input') args
    from session s join message m on m.session_id=s.id join part p on p.message_id=m.id
    where s.directory=%s and s.time_updated >= %d and p.time_created >= %d
      and json_extract(m.data,'$.role')='assistant' and json_extract(p.data,'$.state.status')='completed'
      and json_extract(p.data,'$.tool') in ('edit','write','apply_patch')
    order by p.time_created desc limit 500
  ]=]):format(sql_quote(cwd), tracker.since, tracker.since)
  local result = await('OpenCode edits', 1800, function(done)
    vim.system({ 'sqlite3', '-readonly', '-json', db, sql }, { timeout = 1500 }, done)
  end)
  if not result or result.code ~= 0 or result.stdout == '' then
    return
  end
  for _, row in ipairs(vim.json.decode(result.stdout)) do
    local input = type(row.args) == 'string' and vim.json.decode(row.args) or row.args
    if type(input) == 'table' then
      if row.tool == 'write' then
        tracker.record(cwd, row.provider, row.model, input.filePath, input.content)
      elseif row.tool == 'edit' then
        tracker.edit(cwd, row.provider, row.model, input.filePath, input.oldString, input.newString)
      elseif type(input.patchText) == 'string' then
        local path, block = nil, {}
        for line in (input.patchText .. '\n*** End Patch'):gmatch '[^\n]+' do
          if line:sub(1, 1) == '+' then
            table.insert(block, line:sub(2))
          else
            if #block > 0 then
              tracker.record(cwd, row.provider, row.model, path, table.concat(block, '\n'))
              block = {}
            end
            if line:match '^%*%*%* ' then
              path = line:match '^%*%*%* %a+ File: (.+)' or line:match '^%*%*%* Move to: (.+)'
            end
          end
        end
      end
    end
  end
end

return M
