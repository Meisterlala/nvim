local M = {}

local sensitive = { '^%.env', '^%.netrc$', '^%.npmrc$', '^id_rsa', '^id_ed25519', '%.pem$', '%.p12$', '%.key$', 'credentials%.', 'secrets?%.' }
local function matches(name, patterns)
  for _, pattern in ipairs(patterns) do
    if name:match(pattern) then
      return true
    end
  end
end

function M.classify(file)
  local path = '/' .. file.path:lower()
  local name = vim.fs.basename(path)
  if matches(name, sensitive) or (file.from and matches(vim.fs.basename(file.from:lower()), sensitive)) then
    file.category, file.omit = 'sensitive', true
  elseif file.before == '160000' or file.after == '160000' then
    file.category, file.omit = 'submodule', true
  elseif file.binary then
    file.category, file.omit = 'binary', true
  elseif name:match '%.lock$' or name:match 'lock%.json$' or name:match '%-lock%.yaml$' or name == 'go.sum' then
    file.category = 'lock'
  elseif matches(path, { '/dist/', '/vendor/', '/node_modules/', '/generated/', '%.generated%.', '%.min%.', '%.map$', '%.pb%.go$' }) then
    file.category, file.omit = 'generated', true
  elseif matches(path, { '/tests?/', '/__tests__/', '/spec/', '[._%-]test%.', '[._%-]spec%.', '/test_' }) then
    file.category = 'test'
  elseif path:match '/docs?/' or name:match '%.mdx?$' or name:match '%.rst$' then
    file.category = 'docs'
  elseif name == 'package.json' or name == 'go.mod' or name == 'cargo.toml' or name == 'pyproject.toml' then
    file.category = 'dependencies'
  elseif path:match '/%.github/workflows/' then
    file.category = 'ci'
  elseif matches(name, { '%.toml$', '%.json$', '%.ya?ml$', '%.ini$', '^%.' }) then
    file.category = 'config'
  else
    file.category = 'source'
  end
end

-- Best-effort second line of defense for all evidence, including transcripts.
-- Run before splitting into hunks so multiline private keys stay redacted.
function M.clean(text)
  text = text:gsub('%-%-%-%-%-BEGIN [^\n]-PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [^\n]-PRIVATE KEY%-%-%-%-%-', '[redacted]')
  text = text:gsub('gh[opusr]_[%w_]+', '[redacted]'):gsub('github_pat_[%w_]+', '[redacted]')
  text = text:gsub('AKIA[%u%d]+', '[redacted]'):gsub('sk%-[%w_%-]+', function(s)
    return #s > 20 and '[redacted]' or s
  end)
  text = text:gsub('(https?://)[^/%s]+@', '%1[redacted]@')
  return (
    text:gsub('[^\n]+', function(line)
      local lower = line:lower()
      if lower:match 'bearer%s+[%w%.%-%_]+' or lower:match 'private key%-%-%-%-%-' then
        return '[redacted]'
      end
      for _, key in ipairs { 'password', 'passwd', 'secret', 'token', 'api[_%-]?key', 'authorization' } do
        if lower:match(key .. [=[['"]?%s*[:=]%s*[^%s]]=]) then
          return '[redacted]'
        end
      end
    end)
  )
end

return M
