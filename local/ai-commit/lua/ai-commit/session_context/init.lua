local config = require 'ai-commit.config'
local log = require('ai-commit.log').get
local filter = require 'ai-commit.context.filter'
local M = {}

local ignored = {
  ['local'] = true,
  ['function'] = true,
  ['return'] = true,
  ['init'] = true,
  ['config'] = true,
  ['index'] = true,
  ['test'] = true,
  ['main'] = true,
  ['true'] = true,
  ['false'] = true,
  ['string'] = true,
  ['context'] = true,
  ['json'] = true,
  ['yaml'] = true,
  ['plugins'] = true,
  ['scripts'] = true,
  ['tests'] = true,
  ['this'] = true,
  ['self'] = true,
}
local function terms(ctx)
  local weights = {}
  local function add(text, weight)
    for term in text:lower():gmatch '[%w_]+' do
      if #term >= 4 and not ignored[term] then
        weights[term] = math.max(weights[term] or 0, weight)
      end
    end
  end
  add(ctx.branch or '', 1)
  for _, file in ipairs(ctx.files) do
    if not file.omit then
      add(file.path:gsub('%.[^.]+$', ''), 2)
      for _, hunk in ipairs(file.hunks) do
        for _, name in ipairs(hunk.symbols) do
          add(name, 3)
        end
      end
    end
  end
  return weights
end

-- Session readers already constrain candidates to this project and time window.
-- Keep matching turns, not tool logs, compaction summaries or unrelated requests.
function M.rank(ctx, candidates)
  local weights = terms(ctx)
  local best
  for _, session in ipairs(candidates) do
    local turns, seen, score = {}, {}, 0
    for label, body in ('\n' .. session.transcript):gmatch '\n([^\n:]+):\n```\n(.-)\n```' do
      local user = label:find('user message', 1, true)
      if user or label:find('assistant response', 1, true) then
        local hits, points = {}, 0
        for term in body:lower():gmatch '[%w_]+' do
          if weights[term] and not hits[term] then
            points, hits[term] = points + weights[term], true
          end
        end
        if points >= 2 and not seen[body] then
          seen[body] = true
          turns[#turns + 1] = { score = points + (user and 3 or 0), text = (user and 'User: ' or 'Assistant: ') .. body, index = #turns + 1 }
          score = score + turns[#turns].score
        end
      end
    end
    local overlap = 0
    if session.edited and ctx.root then
      for _, file in ipairs(ctx.files) do
        if not file.omit and session.edited[vim.fs.joinpath(ctx.root, file.path)] then
          overlap = overlap + 1
        end
      end
    end
    if score > 0 then
      score = score + 10 * math.min(5, overlap)
    end
    log().debug(('Session relevance: provider=%s score=%d matching_turns=%d edited_files=%d'):format(session.provider, score, #turns, overlap))
    if score > 0 and (not best or score > best.score or (score == best.score and session.updated_at > best.updated_at)) then
      table.sort(turns, function(a, b)
        if a.score == b.score then
          return a.index > b.index
        end
        return a.score > b.score
      end)
      local selected, size = {}, 0
      for _, turn in ipairs(turns) do
        if size + #turn.text <= 8000 then
          size = size + #turn.text
          selected[#selected + 1] = turn
        end
      end
      table.sort(selected, function(a, b)
        return a.index < b.index
      end)
      local refs = {}
      local transcript = vim.tbl_map(function(turn)
        if turn.text:match '^User: ' then
          for ref in turn.text:gmatch '#%d+' do
            refs[ref] = true
          end
        end
        return filter.clean(turn.text)
      end, selected)
      best = { score = score, updated_at = session.updated_at, transcript = table.concat(transcript, '\n'), label = session.label, refs = refs }
    end
  end
  return best
end

function M.collect(ctx, await)
  local candidates = {}
  local tracker = require('ai-commit.attribution').new(ctx)
  for _, name in ipairs { 'pi', 'claude', 'opencode' } do
    if config.values.context[name] and ctx.cwd == vim.fn.getcwd() then
      local source = require('ai-commit.session_context.' .. name)
      if tracker and source.collect_edits then
        pcall(source.collect_edits, tracker, await, ctx.cwd)
      end
      local session = await(name, 1800, function(done)
        source.get_recent(done, nil, tracker)
      end)
      if session then
        vim.list_extend(candidates, name == 'pi' and session or { session })
      end
    end
  end
  if tracker then
    ctx.authors = tracker.authors()
  end
  return M.rank(ctx, candidates)
end

return M
