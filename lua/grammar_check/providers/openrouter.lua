local prompt = require("grammar_check.prompt")
local gemini = require("grammar_check.providers.gemini")

local M = {}

--- Build HTTP request specification for OpenRouter.
---@param text string
---@param filetype string
---@param api_key string
---@param pcfg table
---@return table
function M.build_request(text, filetype, api_key, pcfg)
  local base = (pcfg.base_url or "https://openrouter.ai/api/v1"):gsub("/+$", "")
  local url = base .. "/chat/completions"

  local headers = {
    "Content-Type: application/json",
    "Authorization: Bearer " .. api_key,
  }
  if type(pcfg.site_url) == "string" and pcfg.site_url ~= "" then
    headers[#headers + 1] = "HTTP-Referer: " .. pcfg.site_url
  end
  if type(pcfg.app_name) == "string" and pcfg.app_name ~= "" then
    headers[#headers + 1] = "X-Title: " .. pcfg.app_name
  end

  local body = {
    model = pcfg.model,
    temperature = pcfg.temperature ~= nil and pcfg.temperature or 0,
    messages = {
      { role = "system", content = prompt.SYSTEM_PROMPT },
      { role = "user", content = prompt.build_user_prompt(text, filetype) },
    },
    response_format = {
      type = "json_schema",
      json_schema = {
        name = "grammar_check",
        strict = true,
        schema = prompt.OPENROUTER_SCHEMA,
      },
    },
  }

  if type(pcfg.top_p) == "number" then
    body.top_p = pcfg.top_p
  end
  if type(pcfg.max_tokens) == "number" then
    body.max_tokens = pcfg.max_tokens
  end
  if type(pcfg.reasoning) == "table" then
    body.reasoning = pcfg.reasoning
  end

  return {
    url = url,
    headers = headers,
    body = body,
  }
end

--- Parse OpenRouter HTTP response body into a list of raw issues.
---@param status_code integer
---@param body_str string
---@return table[]?, string?
function M.parse_response(status_code, body_str)
  local ok, data = pcall(vim.json.decode, body_str or "")
  if status_code < 200 or status_code >= 300 then
    local api_msg = (ok and type(data) == "table" and data.error and data.error.message) or body_str or ""
    if status_code == 429 then
      return nil, "OpenRouter rate limit hit (429): " .. tostring(api_msg)
    elseif status_code == 401 or status_code == 403 then
      return nil, "OpenRouter auth error (" .. status_code .. "): " .. tostring(api_msg)
    end
    return nil, string.format("OpenRouter HTTP %d: %s", status_code, tostring(api_msg))
  end

  if not ok or type(data) ~= "table" then
    return nil, "Invalid JSON response from OpenRouter"
  end

  local choices = data.choices
  if type(choices) ~= "table" or #choices == 0 then
    return nil, "OpenRouter returned no choices"
  end

  local msg = choices[1].message
  local content = msg and msg.content
  if type(content) ~= "string" or content == "" then
    return nil, "OpenRouter returned empty message content"
  end

  return gemini.decode_issues_text(content)
end

return M
