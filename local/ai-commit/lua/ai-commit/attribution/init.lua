local M = {
  new = require('ai-commit.attribution.matcher').new,
  identity = require('ai-commit.attribution.models').identity,
}

-- Never trust model-generated credits. Restore manual ones only from the draft.
function M.finish(message, previous, authors, previous_auto)
  local lines, credits, seen = {}, {}, {}
  local function credit(value)
    if value and not seen[value:lower()] then
      seen[value:lower()] = true
      table.insert(credits, 'Co-authored-by: ' .. value)
    end
  end
  local pattern = '^%s*co[%- ]?authored[%- ]by%s*:'
  for line in (previous or ''):gmatch '[^\n]+' do
    if line:lower():match(pattern) then
      local value = vim.trim(line:match ':(.*)')
      if not vim.tbl_contains(previous_auto or {}, value) then
        credit(value)
      end
    end
  end
  for _, author in ipairs(authors or {}) do
    credit(author)
  end
  for line in vim.gsplit(message, '\n', { plain = true }) do
    if not line:lower():match(pattern) then
      table.insert(lines, line)
    end
  end
  local clean = table.concat(lines, '\n'):gsub('%s+$', '')
  if #credits == 0 then
    return clean
  end
  local sep = clean:match '\n[%w%-]+: %S[^\n]*$' and '\n' or '\n\n'
  return clean .. sep .. table.concat(credits, '\n')
end
return M
