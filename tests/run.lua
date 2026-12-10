-- Run with: nvim --headless -u NONE -l tests/run.lua
vim.opt.rtp:prepend(vim.fn.getcwd())

local anchor = require("grammar_check.anchor")
local config = require("grammar_check.config")
local gemini = require("grammar_check.providers.gemini")
local groq = require("grammar_check.providers.groq")
local openrouter = require("grammar_check.providers.openrouter")
local scope = require("grammar_check.scope")
local store = require("grammar_check.store")
local plugin = require("grammar_check")

local passed, failed = 0, 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

local function eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "Assertion failed",
        vim.inspect(expected),
        vim.inspect(actual)
      )
    )
  end
end

-- 1. Config: lazy function + in-memory caching
test("config: lazy api_key function is cached per session", function()
  local calls = 0
  config.setup({
    provider = "gemini",
    keys_file = false,
    gemini = {
      api_key = function()
        calls = calls + 1
        return "  secret-from-bws  \n"
      end,
    },
  })
  local k1, e1 = config.resolve_api_key("gemini")
  local k2, e2 = config.resolve_api_key("gemini")
  eq(e1, nil)
  eq(e2, nil)
  eq(k1, "secret-from-bws")
  eq(k2, "secret-from-bws")
  eq(calls, 1, "lazy api_key function should only be called once")
end)

-- 2. Config: keys_file dotenv & JSON formats
test("config: reads API keys from dotenv keys_file", function()
  local tmp = vim.fn.tempname()
  vim.fn.writefile({
    "# comment line",
    'export GEMINI_API_KEY="gem-key-123"',
    "OPENROUTER_API_KEY=or-key-456 # trailing comment",
    "GROQ_API_KEY=gsk-key-789",
  }, tmp)

  local prev_gem = vim.env.GEMINI_API_KEY
  local prev_or = vim.env.OPENROUTER_API_KEY
  local prev_groq = vim.env.GROQ_API_KEY
  vim.env.GEMINI_API_KEY = nil
  vim.env.OPENROUTER_API_KEY = nil
  vim.env.GROQ_API_KEY = nil

  config.setup({ keys_file = tmp })
  eq(config.resolve_api_key("gemini"), "gem-key-123")
  eq(config.resolve_api_key("openrouter"), "or-key-456")
  eq(config.resolve_api_key("groq"), "gsk-key-789")

  vim.env.GEMINI_API_KEY = prev_gem
  vim.env.OPENROUTER_API_KEY = prev_or
  vim.env.GROQ_API_KEY = prev_groq
  os.remove(tmp)
end)

test("config: resolves bws_secret_id lazily and caches result", function()
  local orig_fetch = config.fetch_bws_secret
  local calls = 0
  config.fetch_bws_secret = function(id)
    calls = calls + 1
    return "bws-secret-for-" .. id, nil
  end

  config.setup({
    keys_file = false,
    gemini = { bws_secret_id = "uuid-1234" },
  })
  eq(config.resolve_api_key("gemini"), "bws-secret-for-uuid-1234")
  eq(config.resolve_api_key("gemini"), "bws-secret-for-uuid-1234")
  eq(calls, 1)

  config.fetch_bws_secret = orig_fetch
end)

-- 3. Anchor: disambiguating duplicates with prefix & suffix
test("anchor: disambiguates duplicate words using prefix/suffix", function()
  local lines = { "I think their house is nice, and their going to love it." }
  local anchored = anchor.anchor_issues(lines, 10, {
    {
      prefix = "nice, and ",
      original = "their",
      suffix = " going to",
      suggestion = "they're",
      reason = "Contraction needed",
      severity = "error",
    },
  })
  eq(#anchored, 1)
  eq(anchored[1].row, 10)
  eq(anchored[1].col, 33)
  eq(anchored[1].end_row, 10)
  eq(anchored[1].end_col, 38)
end)

-- 4. Anchor: hard-wrapped multi-line Markdown span
test("anchor: matches spans across hard-wrapped lines", function()
  local lines = {
    "However it is",
    "going to work.",
  }
  local anchored = anchor.anchor_issues(lines, 0, {
    {
      prefix = "However ",
      original = "it is going",
      suffix = " to work.",
      suggestion = "it will",
      reason = "Simpler tense",
      severity = "style",
    },
  })
  eq(#anchored, 1)
  eq(anchored[1].row, 0)
  eq(anchored[1].col, 8)
  eq(anchored[1].end_row, 1)
  eq(anchored[1].end_col, 5)
end)

-- 5. Anchor: UTF-8 multibyte coordinates & hallucination filtering
test("anchor: handles UTF-8 bytes and drops hallucinations / no-ops", function()
  local lines = { "The café — it have great coffee." }
  local anchored = anchor.anchor_issues(lines, 0, {
    {
      prefix = "café — it ",
      original = "have",
      suffix = " great",
      suggestion = "has",
      reason = "Subject-verb agreement",
      severity = "error",
    },
    {
      prefix = "",
      original = "nonexistent phrase",
      suffix = "",
      suggestion = "foo",
      reason = "hallucinated",
      severity = "error",
    },
    {
      prefix = "",
      original = "coffee",
      suffix = ".",
      suggestion = "coffee",
      reason = "no-op",
      severity = "style",
    },
  })
  eq(#anchored, 1)
  local matched = lines[1]:sub(anchored[1].col + 1, anchored[1].end_col)
  eq(matched, "have")
end)

-- 6. Store: extmarks auto-shift when accepting multiple fixes on the same line
test("store: extmarks shift accurately when applying multiple fixes on one line", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "their going to see a apple today." })

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local anchored = anchor.anchor_issues(lines, 0, {
    {
      prefix = "",
      original = "their",
      suffix = " going",
      suggestion = "they're",
      reason = "Contraction",
      severity = "error",
    },
    {
      prefix = "see ",
      original = "a apple",
      suffix = " today",
      suggestion = "an apple",
      reason = "Use 'an' before vowel sound",
      severity = "error",
    },
  })

  local stored = store.set_issues(bufnr, anchored, 0, 1)
  eq(#stored, 2)
  eq(#vim.diagnostic.get(bufnr, { namespace = store.diag_ns }), 2)

  -- Accept first issue with suggestion (+2 chars), then second with manual override
  local ok1 = store.accept(bufnr, stored[1].id)
  eq(ok1, true)
  local ok2 = store.accept(bufnr, stored[2].id, "two apples")
  eq(ok2, true)

  local result_line = vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1]
  eq(result_line, "they're going to see two apples today.")
  eq(#store.get_issues(bufnr), 0)
  eq(#vim.diagnostic.get(bufnr, { namespace = store.diag_ns }), 0)

  vim.api.nvim_buf_delete(bufnr, { force = true })
end)

-- 7. Scope: paragraph extraction
test("scope: extracts paragraph around cursor and rejects blank line", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "Para 1 line 1.",
    "",
    "Para 2 line 1.",
    "Para 2 line 2.",
    "",
    "Para 3.",
  })

  local p, err = scope.get_paragraph(bufnr, 2)
  eq(err, nil)
  eq(p.start_line, 2)
  eq(p.end_line, 4)
  eq(p.text, "Para 2 line 1.\nPara 2 line 2.")

  local blank_p, blank_err = scope.get_paragraph(bufnr, 1)
  eq(blank_p, nil)
  assert(blank_err ~= nil)

  vim.api.nvim_buf_delete(bufnr, { force = true })
end)

-- 8. Providers: Gemini & OpenRouter response parsing (including markdown fence fallback)
test("providers: parses Gemini and OpenRouter JSON responses + fenced fallback", function()
  local gem_body = vim.json.encode({
    candidates = {
      {
        content = {
          parts = {
            { thought = true, text = "Let me carefully analyze the grammar of this sentence..." },
            { text = '{"issues":[{"prefix":"","original":"teh","suffix":"","suggestion":"the","reason":"Typo","severity":"error"}]}' },
          },
        },
      },
    },
  })
  local g_issues, g_err = gemini.parse_response(200, gem_body)
  eq(g_err, nil)
  eq(#g_issues, 1)
  eq(g_issues[1].suggestion, "the")

  local or_body = vim.json.encode({
    choices = {
      {
        message = {
          content = '```json\n{"issues":[{"prefix":"","original":"recieve","suffix":"","suggestion":"receive","reason":"Spelling","severity":"error"}]}\n```',
        },
      },
    },
  })
  local o_issues, o_err = openrouter.parse_response(200, or_body)
  eq(o_err, nil)
  eq(#o_issues, 1)
  eq(o_issues[1].suggestion, "receive")

  local _, rate_err = openrouter.parse_response(429, '{"error":{"message":"Too many requests"}}')
  assert(rate_err and rate_err:find("429", 1, true))
end)

-- 8b. Providers: Groq request building & response parsing
test("providers: builds Groq request (strict JSON schema + reasoning_effort) and parses responses", function()
  config.setup({ provider = "groq", keys_file = false })
  local ok_set = config.set_provider("groq")
  eq(ok_set, true)

  local pcfg = config.get().groq
  local req = groq.build_request("She dont know.", "markdown", "gsk_test", pcfg)
  eq(req.url, "https://api.groq.com/openai/v1/chat/completions")
  eq(req.body.model, "qwen/qwen3.8-27b")
  eq(req.body.reasoning_effort, "low")
  eq(req.body.max_completion_tokens, 4096)
  eq(req.body.response_format.type, "json_schema")
  eq(req.body.response_format.json_schema.strict, true)

  -- Explicitly disabling reasoning_effort omits the field
  config.setup({ provider = "groq", keys_file = false, groq = { reasoning_effort = false } })
  local req_no_reason = groq.build_request("Hello.", "text", "gsk_test", config.get().groq)
  eq(req_no_reason.body.reasoning_effort, nil)

  local groq_body = vim.json.encode({
    choices = {
      {
        message = {
          content = '{"issues":[{"prefix":"She ","original":"dont","suffix":" know.","suggestion":"don\'t","reason":"Missing apostrophe.","severity":"error"}]}',
        },
      },
    },
  })
  local issues, err = groq.parse_response(200, groq_body)
  eq(err, nil)
  eq(#issues, 1)
  eq(issues[1].suggestion, "don't")

  local _, rate_err = groq.parse_response(429, '{"error":{"message":"Rate limit reached"}}')
  assert(rate_err and rate_err:find("Groq rate limit hit (429)", 1, true))

  local _, auth_err = groq.parse_response(401, '{"error":{"message":"Invalid API key"}}')
  assert(auth_err and auth_err:find("Groq auth error (401)", 1, true))
end)

-- 9. Plugin setup smoke test
test("init: setup registers user commands and replaces reasoning config cleanly", function()
  plugin.setup({
    keymaps = false,
    openrouter = { reasoning = { max_tokens = 400 } },
  })
  local cmds = vim.api.nvim_get_commands({})
  assert(cmds.GrammarCheck ~= nil)
  assert(cmds.GrammarReview ~= nil)
  assert(cmds.GrammarEdit ~= nil)
  assert(cmds.GrammarProvider ~= nil)
  assert(cmds.GrammarModel ~= nil)
  eq(config.get().openrouter.reasoning, { max_tokens = 400 })
end)

print(string.format("\nTests finished: %d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
