local prompt = require("grammar_check.prompt")

local M = {}

--- Extract JSON object from model text, stripping markdown fences if present.
---@param text string
---@return table?, string?
function M.decode_issues_text(text)
  if type(text) ~= "string" or text == "" then
    return nil, "Model returned empty content"
  end

  -- Strip <think>...</think> reasoning blocks if a reasoning model emits them inline
  local cleaned = text:gsub("<think>.-</think>", "")
  local trimmed = cleaned:gsub("^%s+", ""):gsub("%s+$", "")

  -- 1. Direct JSON decode
  local ok, decoded = pcall(vim.json.decode, trimmed)
  if ok and type(decoded) == "table" then
    if type(decoded.issues) == "table" then
      return decoded.issues, nil
    end
  end

  -- 2. Strip markdown ```json ... ``` fences
  local unfenced = trimmed:match("^```[%w_-]*%s*\n(.-)\n```$")
  if unfenced then
    local ok2, decoded2 = pcall(vim.json.decode, unfenced)
    if ok2 and type(decoded2) == "table" and type(decoded2.issues) == "table" then
      return decoded2.issues, nil
    end
  end

  -- 3. Extract outermost {...} object
  local first = trimmed:find("{", 1, true)
  local last = trimmed:match(".*()}")
  if first and last and last > first then
    local slice = trimmed:sub(first, last)
    local ok3, decoded3 = pcall(vim.json.decode, slice)
    if ok3 and type(decoded3) == "table" and type(decoded3.issues) == "table" then
      return decoded3.issues, nil
    end
  end

  return nil, "Failed to parse JSON issues from model output"
end

--- Build HTTP request specification for Google AI Studio (Gemini).
---@param text string
---@param filetype string
---@param api_key string
---@param pcfg table
---@return table
function M.build_request(text, filetype, api_key, pcfg)
  local base = (pcfg.base_url or "https://generativelanguage.googleapis.com/v1beta"):gsub("/+$", "")
  local url = string.format("%s/models/%s:generateContent", base, pcfg.model)

  local gen_cfg = {
    temperature = pcfg.temperature ~= nil and pcfg.temperature or 0,
    responseMimeType = "application/json",
    responseSchema = prompt.GEMINI_SCHEMA,
  }
  if type(pcfg.top_p) == "number" then
    gen_cfg.topP = pcfg.top_p
  end
  if type(pcfg.max_tokens) == "number" then
    gen_cfg.maxOutputTokens = pcfg.max_tokens
  end

  local body = {
    systemInstruction = {
      parts = { { text = prompt.SYSTEM_PROMPT } },
    },
    contents = {
      {
        role = "user",
        parts = { { text = prompt.build_user_prompt(text, filetype) } },
      },
    },
    generationConfig = gen_cfg,
  }

  return {
    url = url,
    headers = {
      "Content-Type: application/json",
      "x-goog-api-key: " .. api_key,
    },
    body = body,
  }
end

--- Parse Gemini HTTP response body into a list of raw issues.
---@param status_code integer
---@param body_str string
---@return table[]?, string?
function M.parse_response(status_code, body_str)
  local ok, data = pcall(vim.json.decode, body_str or "")
  if status_code < 200 or status_code >= 300 then
    local api_msg = (ok and type(data) == "table" and data.error and data.error.message) or body_str or ""
    if status_code == 429 then
      return nil, "Gemini rate limit hit (429): " .. tostring(api_msg)
    elseif status_code == 401 or status_code == 403 then
      return nil, "Gemini auth error (" .. status_code .. "): " .. tostring(api_msg)
    end
    return nil, string.format("Gemini HTTP %d: %s", status_code, tostring(api_msg))
  end

  if not ok or type(data) ~= "table" then
    return nil, "Invalid JSON response from Gemini"
  end

  local candidates = data.candidates
  if type(candidates) ~= "table" or #candidates == 0 then
    return nil, "Gemini returned no candidates"
  end

  local parts = candidates[1].content and candidates[1].content.parts
  if type(parts) ~= "table" or #parts == 0 then
    return nil, "Gemini returned empty content parts"
  end

  local chunks = {}
  for _, p in ipairs(parts) do
    -- Skip thinking-mode reasoning parts (`thought = true`) emitted by Gemma 4 / Gemini 2.5+
    if type(p.text) == "string" and p.thought ~= true then
      chunks[#chunks + 1] = p.text
    end
  end

  return M.decode_issues_text(table.concat(chunks, ""))
end

return M
