local config = require("grammar_check.config")
local gemini = require("grammar_check.providers.gemini")
local groq = require("grammar_check.providers.groq")
local openrouter = require("grammar_check.providers.openrouter")

local M = {}

local ADAPTERS = {
  gemini = gemini,
  groq = groq,
  openrouter = openrouter,
}

local RETRYABLE_HTTP = {
  [429] = true,
  [502] = true,
  [503] = true,
  [504] = true,
}

local RETRYABLE_CURL = {
  [28] = true, -- Operation timeout
  [52] = true, -- Empty reply from server
  [56] = true, -- Failure in receiving network data
}

---@type table<integer, { handle: vim.SystemObj?, timer: uv.uv_timer_t?, cancelled: boolean }>
local in_flight = {}

local function escape_curl_config_value(s)
  return s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\r", ""):gsub("\n", "")
end

local function close_timer(timer)
  if timer then
    pcall(function()
      timer:stop()
      timer:close()
    end)
  end
end

--- Cancel any in-flight request or pending retry timer for `bufnr`.
---@param bufnr integer
function M.cancel(bufnr)
  local job = in_flight[bufnr]
  if job then
    job.cancelled = true
    close_timer(job.timer)
    job.timer = nil
    if job.handle then
      pcall(function()
        job.handle:kill(15)
      end)
      job.handle = nil
    end
    in_flight[bufnr] = nil
  end
end

--- Execute an asynchronous grammar check request for `bufnr`, with bounded
--- exponential backoff retries on transient HTTP 429/502/503/504 errors.
---@param bufnr integer
---@param text string
---@param filetype string
---@param callback fun(issues: table[]?, err: string?)
function M.check(bufnr, text, filetype, callback)
  local opts = config.get()
  local provider_name = opts.provider
  local adapter = ADAPTERS[provider_name]
  if not adapter then
    callback(nil, "Unknown provider: " .. tostring(provider_name))
    return
  end

  local api_key, key_err = config.resolve_api_key(provider_name)
  if not api_key then
    callback(nil, key_err)
    return
  end

  if vim.fn.executable("curl") ~= 1 then
    callback(nil, "`curl` executable not found in PATH")
    return
  end

  local req = adapter.build_request(text, filetype, api_key, opts[provider_name])
  local encoded_body = vim.json.encode(req.body)

  local timeout_sec = math.max(5, math.floor((opts.timeout_ms or 30000) / 1000))
  local max_retries = math.max(0, opts.max_retries or 2)
  local retry_base_ms = math.max(200, opts.retry_base_ms or 1000)

  M.cancel(bufnr)
  local entry = { handle = nil, timer = nil, cancelled = false }
  in_flight[bufnr] = entry

  local function finish(issues, err)
    if in_flight[bufnr] == entry then
      in_flight[bufnr] = nil
    end
    close_timer(entry.timer)
    entry.timer = nil
    entry.handle = nil
    if not entry.cancelled then
      callback(issues, err)
    end
  end

  local function run_attempt(attempt)
    if entry.cancelled then
      return
    end

    -- Write JSON body to a temp file so large buffers never hit OS ARG_MAX limits.
    -- API key headers are passed ONLY via stdin (`curl --config -`), never on disk or argv.
    local tmp_path = vim.fn.tempname()
    local f, f_err = io.open(tmp_path, "wb")
    if not f then
      finish(nil, "Failed to create temp payload file: " .. tostring(f_err))
      return
    end
    f:write(encoded_body)
    f:close()

    local cfg_lines = {
      'url = "' .. escape_curl_config_value(req.url) .. '"',
      'data-binary = "@' .. escape_curl_config_value(tmp_path) .. '"',
    }
    for _, h in ipairs(req.headers) do
      cfg_lines[#cfg_lines + 1] = 'header = "' .. escape_curl_config_value(h) .. '"'
    end
    local curl_stdin = table.concat(cfg_lines, "\n") .. "\n"

    local function schedule_retry(reason_label)
      local next_attempt = attempt + 1
      local delay_ms = retry_base_ms * (2 ^ (attempt - 1))
      vim.notify(
        string.format(
          "grammar_check: %s — retrying (%d/%d) in %.1fs...",
          reason_label,
          attempt,
          max_retries,
          delay_ms / 1000
        ),
        vim.log.levels.INFO
      )
      local timer = vim.uv.new_timer()
      entry.timer = timer
      timer:start(delay_ms, 0, function()
        close_timer(timer)
        entry.timer = nil
        vim.schedule(function()
          run_attempt(next_attempt)
        end)
      end)
    end

    entry.handle = vim.system({
      "curl",
      "--silent",
      "--show-error",
      "--request",
      "POST",
      "--max-time",
      tostring(timeout_sec),
      "--write-out",
      "\n%{http_code}",
      "--config",
      "-",
    }, {
      stdin = curl_stdin,
      text = true,
    }, function(result)
      pcall(os.remove, tmp_path)

      vim.schedule(function()
        entry.handle = nil
        if entry.cancelled then
          return
        end

        if result.code ~= 0 then
          if RETRYABLE_CURL[result.code] and attempt <= max_retries then
            schedule_retry("transient network error (curl " .. tostring(result.code) .. ")")
            return
          end
          local msg = (result.stderr and result.stderr ~= "")
              and result.stderr
            or ("curl exited with code " .. tostring(result.code))
          finish(nil, "Request failed: " .. vim.trim(msg))
          return
        end

        local stdout = result.stdout or ""
        local body_str, code_str = stdout:match("^(.*)\n(%d%d%d)%s*$")
        if not code_str then
          finish(nil, "Unexpected response format from curl")
          return
        end

        local status_code = tonumber(code_str) or 0
        if RETRYABLE_HTTP[status_code] and attempt <= max_retries then
          schedule_retry("HTTP " .. tostring(status_code))
          return
        end

        local issues, parse_err = adapter.parse_response(status_code, body_str)
        finish(issues, parse_err)
      end)
    end)
  end

  run_attempt(1)
end

return M
