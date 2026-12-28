local config = require 'ai-commit.config'
local M = {}

-- Exact aliases, never substrings. The vendor namespace or model family is
-- more useful than the gateway (OpenRouter, Bedrock, llama.cpp, etc.).
local addresses = {}
local function register(address, aliases)
  for alias in aliases:gmatch '%S+' do
    addresses[alias] = address
  end
end

-- Commit identities used by the vendors' coding tools.
register('noreply@openai.com', 'openai openai-codex gpt chatgpt codex astra')
register('noreply@anthropic.com', 'anthropic claude')
register('vibe@mistral.ai', 'mistralai mistral ministral mixtral codestral devstral magistral pixtral voxtral')
register('qwen-coder@alibabacloud.com', 'qwen qwq qvq qwenlm alibaba dashscope')

-- Inferred conventions, NOT necessarily verified GitHub accounts. Only
-- derive from known vendor domains, never an arbitrary session/provider ID.
local domains = {
  ['deepseek.com'] = 'deepseek deepseek-ai',
  ['google.com'] = 'google google-vertex google-ai-ultra gemini gemma codegemma paligemma',
  ['meta.com'] = 'meta meta-llama llama codellama muse',
  ['moonshot.ai'] = 'moonshot moonshotai moonshotai-cn kimi kimi-coding',
  ['z.ai'] = 'zai z-ai zai-coding-cn zhipuai thudm glm chatglm codegeex',
  ['x.ai'] = 'xai x-ai grok',
  ['minimax.io'] = 'minimax minimaxai minimax-cn',
  ['xiaomi.com'] = 'xiaomi mimo',
  ['microsoft.com'] = 'microsoft phi mai',
  ['nvidia.com'] = 'nvidia nemotron',
  ['amazon.com'] = 'amazon amazon-fmr nova ergo',
  ['cohere.com'] = 'cohere coherelabs cohereforai command aya',
  ['perplexity.ai'] = 'perplexity pplx sonar',
  ['bytedance.com'] = 'bytedance bytedance-seed seed doubao',
  ['tencent.com'] = 'tencent hunyuan hy4',
  ['baidu.com'] = 'baidu ernie',
  ['stepfun.com'] = 'stepfun stepfun-ai step',
  ['openbmb.cn'] = 'openbmb minicpm',
  ['antgroup.com'] = 'ant-ling inclusionai antdigital ling ring',
  ['ai2.org'] = 'allenai olmo tulu',
  ['huggingface.co'] = 'huggingfacetb smollm bigcode starcoder',
  ['liquid.ai'] = 'liquid liquidai lfm',
  ['nousresearch.com'] = 'nousresearch hermes',
  ['upstage.ai'] = 'upstage solar',
  ['ibm.com'] = 'ibm ibm-granite granite',
  ['databricks.com'] = 'databricks dbrx',
  ['01.ai'] = '01-ai yi',
  ['ai21.com'] = 'ai21 jamba',
  ['poolside.ai'] = 'poolside laguna',
  ['thinkingmachines.ai'] = 'thinkingmachines inkling',
  ['sambanova.ai'] = 'sambanova-ai',
  ['reka.ai'] = 'rekaai reka',
  ['morphllm.com'] = 'morph',
  ['sakana.ai'] = 'sakana sakanaai',
  ['subq.ai'] = 'subquadratic subq',
  ['nomic.ai'] = 'nomic nomic-ai',
  ['cloudflare.com'] = 'cloudflare clef',
  ['writer.com'] = 'writer palmyra',
  ['meituan.com'] = 'meituan longcat',
  ['inceptionlabs.ai'] = 'inception mercury',
  ['primeintellect.ai'] = 'prime-intellect primeintellect intellect',
  ['reflection.ai'] = 'reflection beam',
  ['langchain.com'] = 'langchain',
  ['relace.ai'] = 'relace',
  ['mixedbread.ai'] = 'mixedbread',
  ['parallel.ai'] = 'parallel',
  ['respan.ai'] = 'respan',
  ['heygen.com'] = 'heygen',
  ['daily.co'] = 'daily-co',
  ['prismml.com'] = 'prism-ml',
  ['quiver.ai'] = 'quiverai',
  ['kt.com'] = 'kt midm',
  ['callstack.com'] = 'callstack',
}
for domain, aliases in pairs(domains) do
  register('noreply@' .. domain, aliases)
end

-- A hosting platform alone isn't evidence that it developed the model.
local namespace_only = { baseten = 'noreply@baseten.co' }

-- Pi records the preset, not the underlying GGUF. Read only model identifiers
-- from the local preset file; never ask a live server what is loaded now.
local cache = {}
local function preset(alias, path)
  if not path or path == '' then
    return
  end
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= 'file' or stat.size > 1024 * 1024 then
    return
  end
  if cache.path ~= path or not vim.deep_equal(cache.mtime, stat.mtime) then
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
      return
    end
    cache = { path = path, mtime = stat.mtime, ids = {} }
    local section
    for _, line in ipairs(lines) do
      if line:match '^%s*%[' then
        section = line:match '^%s*%[([^%]]+)%]'
      elseif section then
        local key, value = line:match '^%s*([%w%-]+)%s*=%s*"?([^%s";#]+)'
        if key == 'hf-repo' or key == 'model' then
          cache.ids[section] = value
        end
      end
    end
  end
  return cache.ids[alias]
end

local brands = {
  gpt = 'GPT',
  openai = 'OpenAI',
  deepseek = 'DeepSeek',
  minicpm = 'MiniCPM',
  minimax = 'MiniMax',
  glm = 'GLM',
  chatglm = 'ChatGLM',
  llama = 'Llama',
  codellama = 'Code Llama',
  mimo = 'MiMo',
  nemotron = 'Nemotron',
  nvidia = 'NVIDIA',
  mai = 'MAI',
  oss = 'OSS',
  vl = 'VL',
  it = 'IT',
  lfm = 'LFM',
  olmo = 'OLMo',
  qwq = 'QwQ',
  qvq = 'QVQ',
  smollm = 'SmolLM',
  starcoder = 'StarCoder',
}
local function display_name(id)
  id = id:gsub('^(claude%-%a+)%-(%d+)%-(%d+)', '%1-%2.%3')
  id = id:gsub('^qwen(%d)(%d)%-', 'qwen%1.%2-'):gsub('^qwen(%d)(%d)$', 'qwen%1.%2')
  id = id:gsub('^(%a+)(%d)', function(word, digit)
    return word .. (word == 'o' and '' or ' ') .. digit
  end)
  id = id:gsub('[-_]+', ' '):gsub('^gpt (%d)', 'gpt-%1')
  return (
    id:gsub('[%w.]+', function(word)
      if word:match '^o%d' then
        return word
      end
      if word:match '^%a?[%d.]+[bm]$' or word:match '^%d+x%d+b$' then
        return word:upper()
      end
      return brands[word] or word:gsub('^%l', string.upper)
    end)
  )
end

local function parse(raw)
  local path = raw:lower():gsub('\\', '/'):gsub('%.gguf$', '')
  local namespace, id = path:match '([^/]+)/([^/]+)$'
  id = id or path
  -- Bedrock region/vendor prefixes, OpenRouter routing tags, dated releases.
  if namespace then
    namespace = namespace:gsub('^~', '')
  end
  local vendor, base = id:match '^[%a%-]+%.([%a%-]+)%.(.+)$'
  if not vendor then
    vendor, base = id:match '^([%a%-]+)%.(%a.+)$'
  end
  local bedrock = vendor and addresses[vendor]
  if bedrock then
    namespace, id = vendor, base
  end
  id = id:gsub(':(%d[%d.]*[bm])$', '-%1'):gsub(':.*$', '')
  if bedrock then
    id = id:gsub('%-v%d+$', '')
    if vendor == 'deepseek' and id:match '^v%d' then
      id = 'deepseek-' .. id
    end
  end
  id = id:gsub('[@%-]20%d%d%-?%d%d%-?%d%d$', ''):gsub('%-free$', '')
  -- Drop GGUF shard and quantization labels, but keep parameter counts.
  id = id:gsub('%-%d+%-of%-%d+$', ''):gsub('[%.%-_]ud%-i?q%d.*$', ''):gsub('[%.%-_]i?q%d[_%w]*$', ''):gsub('%-gguf$', '')
  id = id:gsub('^qwen_qwen', 'qwen'):gsub('^google_gemma', 'gemma'):gsub('^meta%-llama', 'llama')
  return namespace, id
end

function M.identity(provider, model)
  if type(model) ~= 'string' or model:find '[%c<>]' then
    return
  end
  local opts = config.values.attribution
  provider = type(provider) == 'string' and provider:lower() or ''
  local local_server = provider == 'llama-cpp' or provider == 'llama.cpp' or provider == 'llama_cpp'
  local raw = local_server and preset(model, opts.llama_cpp_presets) or model
  local namespace, id = parse(raw)
  if not id:match '^[%w][%w%s.%-_]*$' or id == 'auto' or id == 'unknown' or id == 'default' or id:match '^llama[._%-]cpp$' then
    return
  end
  local family = id:match '^%a+'
  if id:match '^o%d' then
    family = 'openai'
  end
  if id:match '^hy4' then
    family = 'hy4'
  end
  local overrides = opts.identities
  local custom = overrides[model] or overrides[id] or overrides[family] or overrides[namespace] or overrides[provider] or {}
  local email = custom.email or namespace_only[namespace] or addresses[namespace] or addresses[family] or addresses[provider]
  if not email then
    return
  end
  local name = custom.name or display_name(id)
  if name:find '%S' and not name:find '[%c<>/]' and email:match '^[^%s<>@]+@[^%s<>@]+$' then
    return name .. ' <' .. email .. '>'
  end
end
return M
