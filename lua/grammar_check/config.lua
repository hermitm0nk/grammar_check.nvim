local M = {}

local DEFAULTS = {
  provider = "gemini", -- "gemini" | "openrouter" | "groq"
  keys_file = "~/private/nvim-grammar-check-api-keys", -- dotenv format (KEY=VALUE)
  gemini = {
    api_key = nil, -- optional string | fun():string?
    bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
    model = "gemini-2.5-flash-lite",
    base_url = "https://generativelanguage.googleapis.com/v1beta",
    temperature = 0,
    top_p = nil,
    max_tokens = nil,
  },
  openrouter = {
    api_key = nil, -- optional string | fun():string?
    bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
    model = "openrouter/free",
    base_url = "https://openrouter.ai/api/v1",
    site_url = nil,
    app_name = "grammar_check.nvim",
    temperature = 0,
    top_p = 0.95,
    max_tokens = 4096, -- leave headroom when reasoning is enabled
    reasoning = nil, -- e.g. { enabled = false } | { effort = "low" } | { max_tokens = 400 }
  },
  groq = {
    api_key = nil, -- optional string | fun():string?
    bws_secret_id = nil, -- optional Bitwarden Secrets Manager UUID
    model = "qwen/qwen3.8-27b",
    base_url = "https://api.groq.com/openai/v1",
    temperature = 0,
    top_p = nil,
    max_tokens = 4096,
    reasoning_effort = "low", -- "low" | "medium" | "high" | false (omit for non-reasoning models)
  },
  severity_filter = "all", -- "all" | "error"
  auto_review = false,
  timeout_ms = 30000,
  max_retries = 2, -- retries on transient 429/502/503/504 errors
  retry_base_ms = 1000, -- exponential backoff base (1s -> 2s -> ...)
  max_chars = 32000,
  keymaps = true, -- true | false | table of overrides
}

local ENV_NAMES = {
  gemini = "GEMINI_API_KEY",
  openrouter = "OPENROUTER_API_KEY",
  groq = "GROQ_API_KEY",
}

local state = vim.deepcopy(DEFAULTS)
local key_cache = {}

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function unquote(s)
  s = trim(s)
  if (#s >= 2) and ((s:sub(1, 1) == '"' and s:sub(-1) == '"') or (s:sub(1, 1) == "'" and s:sub(-1) == "'")) then
    return s:sub(2, -2)
  end
  return s
end

--- Parse a dotenv-format API keys file (KEY=VALUE, optional `export`, `#` comments).
---@param path string
---@return table<string, string>?
function M.parse_keys_file(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local expanded = vim.fn.expand(path)
  if vim.fn.filereadable(expanded) ~= 1 then
    return nil
  end

  local lines = vim.fn.readfile(expanded)
  if not lines or #lines == 0 then
    return nil
  end

  local out = {}
  for _, line in ipairs(lines) do
    local cleaned = trim(line)
    if cleaned ~= "" and cleaned:sub(1, 1) ~= "#" then
      cleaned = cleaned:gsub("^export%s+", "")
      local k, v = cleaned:match("^([%w_%-]+)%s*=%s*(.+)$")
      if k and v then
        local first = trim(v):sub(1, 1)
        if first ~= '"' and first ~= "'" then
          v = v:gsub("%s+#.*$", "")
        end
        local val = unquote(v)
        if val ~= "" then
          out[k] = val
        end
      end
    end
  end
  return out
end

--- Fetch a secret value from Bitwarden Secrets Manager (`bws`).
---@param secret_id string
---@return string?, string?
function M.fetch_bws_secret(secret_id)
  if vim.fn.executable("bws") ~= 1 then
    return nil, "`bws` executable not found in PATH"
  end

  local res = vim.system({ "bws", "secret", "get", secret_id }, { text = true }):wait()
  if res.code ~= 0 then
    local err = trim(res.stderr or res.stdout or "")
    return nil, "bws secret get failed: " .. (err ~= "" and err or ("exit code " .. tostring(res.code)))
  end

  local ok, decoded = pcall(vim.json.decode, res.stdout or "")
  if not ok or type(decoded) ~= "table" or type(decoded.value) ~= "string" then
    return nil, "Unexpected JSON output from `bws secret get`"
  end

  local val = trim(decoded.value)
  if val == "" then
    return nil, "Empty secret value returned by `bws`"
  end
  return val, nil
end

function M.setup(user_opts)
  state = vim.tbl_deep_extend("force", vim.deepcopy(DEFAULTS), user_opts or {})
  -- Never deep-merge mutually exclusive OpenRouter `reasoning` keys (enabled/effort/max_tokens)
  if user_opts and user_opts.openrouter and user_opts.openrouter.reasoning ~= nil then
    state.openrouter.reasoning = vim.deepcopy(user_opts.openrouter.reasoning)
  end
  key_cache = {}
  return state
end

function M.get()
  return state
end

function M.clear_key_cache()
  key_cache = {}
end

function M.set_provider(provider)
  if provider ~= "gemini" and provider ~= "openrouter" and provider ~= "groq" then
    return false, "Invalid provider: " .. tostring(provider) .. " (expected 'gemini', 'openrouter', or 'groq')"
  end
  state.provider = provider
  return true
end

function M.set_model(model, provider)
  local target = provider or state.provider
  if not state[target] then
    return false, "Unknown provider: " .. tostring(target)
  end
  if type(model) ~= "string" or trim(model) == "" then
    return false, "Model ID must be a non-empty string"
  end
  state[target].model = trim(model)
  return true
end

--- Lazily resolve and cache the API key for a provider.
--- Resolution order:
---   1. In-memory session cache
---   2. `api_key` (string or lazy function)
---   3. `bws_secret_id` (via `bws secret get <uuid>`)
---   4. Environment variable (`GEMINI_API_KEY` / `OPENROUTER_API_KEY` / `GROQ_API_KEY`)
---   5. Dotenv `keys_file` (default `~/private/nvim-grammar-check-api-keys`)
---@param provider string
---@return string?, string?
function M.resolve_api_key(provider)
  provider = provider or state.provider
  if key_cache[provider] and key_cache[provider] ~= "" then
    return key_cache[provider], nil
  end

  local pcfg = state[provider]
  if not pcfg then
    return nil, "Unknown provider: " .. tostring(provider)
  end

  -- 1. Configured string or lazy function
  local configured = pcfg.api_key
  if type(configured) == "function" then
    local ok, val = pcall(configured)
    if not ok then
      return nil, "Failed to resolve " .. provider .. " API key via function: " .. tostring(val)
    end
    val = trim(val)
    if val ~= "" then
      key_cache[provider] = val
      return val, nil
    end
  elseif type(configured) == "string" then
    local val = trim(configured)
    if val ~= "" then
      key_cache[provider] = val
      return val, nil
    end
  end

  -- 2. Bitwarden Secrets Manager (`bws_secret_id`)
  if type(pcfg.bws_secret_id) == "string" and trim(pcfg.bws_secret_id) ~= "" then
    local val, err = M.fetch_bws_secret(trim(pcfg.bws_secret_id))
    if not val then
      return nil, err
    end
    key_cache[provider] = val
    return val, nil
  end

  -- 3. Environment variable
  local env_name = ENV_NAMES[provider]
  if env_name then
    local env_val = trim(vim.env[env_name])
    if env_val ~= "" then
      key_cache[provider] = env_val
      return env_val, nil
    end
  end

  -- 4. Dotenv keys file fallback
  if type(state.keys_file) == "string" and state.keys_file ~= "" then
    local map = M.parse_keys_file(state.keys_file)
    if map and env_name and map[env_name] and map[env_name] ~= "" then
      key_cache[provider] = map[env_name]
      return map[env_name], nil
    end
  end

  local hint = string.format(
    "No API key found for '%s'. Set %s, configure %s.bws_secret_id / api_key, or add %s to %s.",
    provider,
    env_name or "API key",
    provider,
    env_name or "the key",
    tostring(state.keys_file or "keys_file")
  )
  return nil, hint
end

return M
