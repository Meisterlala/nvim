local config = require 'ai-commit.config'
local log = require('ai-commit.log').get
local pipeline = require 'ai-commit.pipeline'
local git = require 'ai-commit.context.git'
local spinner_ui = require 'ai-commit.spinner'
local state = require 'ai-commit.state'

local M = {}

local buffers = {}

-- Only the message goes to the model. Git's verbose patch below the
-- scissors marker may contain unfiltered, even unstaged, changes.
local function message_region(bufnr)
  local comment = git.comment_char()
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local first, last
  for i, line in ipairs(lines) do
    if vim.startswith(line, comment) then
      if line:sub(#comment + 1):match '^%s*%-+ >8 %-+%s*$' then
        break
      end
    elseif line:match '%S' then
      first, last = first or i, i
    end
  end
  local region = { start = 0, stop = 0, comments = {} }
  if first then
    region.start, region.stop = first - 1, last
    local text = {}
    for i = first, last do
      local target = vim.startswith(lines[i], comment) and region.comments or text
      target[#target + 1] = lines[i]
    end
    region.previous = table.concat(text, '\n')
  end
  return region
end

---@param spinner table
---@param stage_text string
---@param diff_meta table|nil
---@param last_status_line string|nil
---@return string
local function set_stage_status(spinner, stage_text, diff_meta, last_status_line)
  local suffix = diff_meta and diff_meta.truncated and ' [truncated]' or ''
  local status_line = stage_text .. suffix
  local status_chunks = { { status_line, 'Comment' } }
  local active_prefix, active_model, active_suffix = stage_text:match '^(.- with )(.+)( %(.-%))$'
  if not active_prefix then
    active_prefix, active_model = stage_text:match '^(.- with )(.+)$'
  end

  if active_prefix and active_model then
    status_chunks = {
      { active_prefix, 'Comment' },
      { active_model, config.values.model_highlight_group },
    }
    if active_suffix then
      local suffix_group = active_suffix:find 't/s' and 'Number' or 'Comment'
      table.insert(status_chunks, { active_suffix, suffix_group })
    end
  end
  if suffix ~= '' and #status_chunks > 1 then
    table.insert(status_chunks, { suffix, 'Comment' })
  end

  spinner_ui.set_status(spinner, status_line, status_chunks)
  if status_line ~= last_status_line then
    log().debug('Status: ' .. status_line)
  end
  return status_line
end

local function generate(bufnr, buffer, region, feedback)
  local logger = log()

  buffer.tick = vim.api.nvim_buf_get_changedtick(bufnr)
  state.in_flight_buffers[bufnr] = true
  local spinner = spinner_ui.start(bufnr)
  local done = false
  local last_status_line = nil
  local context = {}

  local function status(text)
    if done then
      return
    end
    last_status_line = set_stage_status(spinner, text, context.diff_meta, last_status_line)
  end

  local request_context = {
    cache = buffer.cache,
    previous = region.previous,
    feedback = feedback,
    status = status,
    on_context = function(collected)
      context = collected
    end,
    is_cancelled = function()
      return done
    end,
    on_reset = function()
      if not done then
        spinner_ui.reset_stream(spinner)
      end
    end,
    on_chunk = function(chunk)
      if not done then
        spinner_ui.append_stream(spinner, chunk)
      end
    end,
  }

  local function finalize(message)
    if done then
      return
    end
    status(message and 'Inserting message' or 'Generation failed')
    done = true
    spinner_ui.stop(bufnr, spinner)
    buffer.abort = nil
    state.in_flight_buffers[bufnr] = nil

    if not message then
      return
    end

    if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modifiable and vim.api.nvim_buf_get_changedtick(bufnr) == buffer.tick then
      local lines = vim.list_extend(vim.split(message, '\n'), region.comments)
      -- Close the prior undo block even when a provider finishes synchronously.
      vim.bo[bufnr].undolevels = vim.bo[bufnr].undolevels
      vim.api.nvim_buf_set_lines(bufnr, region.start, region.stop, false, lines)
      buffer.inserted_tick = vim.api.nvim_buf_get_changedtick(bufnr)
      logger.info 'Successfully inserted commit message'
    else
      logger.info 'Commit buffer changed while generating; preserving user edits'
    end
  end

  local function abort_generation(reason)
    if done then
      return
    end
    done = true
    buffer.abort = nil
    if request_context.handle then
      request_context.handle:cancel()
    end
    spinner_ui.stop(bufnr, spinner)
    state.in_flight_buffers[bufnr] = nil
    logger.info(string.format('Aborted AI commit message generation for buffer %d (%s)', bufnr, reason or 'unknown'))
  end

  buffer.abort = abort_generation
  pipeline.run(request_context, finalize)
end

function M.insert(manual)
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].filetype ~= 'gitcommit' or not vim.bo[buf].modifiable then
    return
  end
  local region = message_region(buf)
  local buffer = buffers[buf]
  if not buffer then
    buffer = { cache = {} }
    buffers[buf] = buffer
    local group = vim.api.nvim_create_augroup('AICommitBuffer' .. buf, { clear = true })
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufHidden', 'BufUnload', 'BufWipeout' }, {
      buffer = buf,
      group = group,
      callback = function(event)
        if buffer.abort and (not vim.startswith(event.event, 'TextChanged') or buffer.tick ~= vim.api.nvim_buf_get_changedtick(buf)) then
          buffer.abort(event.event)
        end
        if event.event == 'BufUnload' or event.event == 'BufWipeout' then
          buffers[buf] = nil
          vim.api.nvim_del_augroup_by_id(group)
        end
      end,
    })
  end
  if buffer.asking then
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  if not region.previous and not buffer.abort then
    generate(buf, buffer, region)
  elseif manual then
    buffer.asking = true
    local cwd = vim.fn.getcwd()
    local active = buffer.abort
    vim.ui.input({ prompt = 'Regenerate commit (optional instructions, Enter to retry): ' }, function(answer)
      buffer.asking = false
      if answer == nil or buffers[buf] ~= buffer or vim.api.nvim_get_current_buf() ~= buf or vim.fn.getcwd() ~= cwd then
        return
      end
      -- The original request may have finished while the input was open.
      -- Only accept its own insertion, never an intervening user edit.
      local current = vim.api.nvim_buf_get_changedtick(buf)
      if current ~= tick then
        if not active or current ~= buffer.inserted_tick then
          return
        end
        region = message_region(buf)
      end
      if buffer.abort then
        buffer.abort 'regenerating'
      end
      generate(buf, buffer, region, vim.trim(answer))
    end)
  end
end

return M
