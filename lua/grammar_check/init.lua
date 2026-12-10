local anchor = require("grammar_check.anchor")
local config = require("grammar_check.config")
local providers = require("grammar_check.providers")
local scope = require("grammar_check.scope")
local store = require("grammar_check.store")
local ui = require("grammar_check.ui")

local M = {}

local DEFAULT_KEYMAPS = {
  check_paragraph = "<leader>gc",
  check_visual = "<leader>gc",
  check_buffer = "<leader>gC",
  review = "<leader>gr",
  accept = "<leader>ga",
  skip = "<leader>gs",
  clear = "<leader>gx",
  next_issue = "]g",
  prev_issue = "[g",
}

local function notify(msg, level)
  vim.notify("grammar_check: " .. msg, level or vim.log.levels.INFO)
end

local function run_check(target, err)
  if not target then
    notify(err or "Nothing to check.", vim.log.levels.WARN)
    return
  end

  local opts = config.get()
  if opts.max_chars and #target.text > opts.max_chars then
    notify(
      string.format(
        "Selection is too large (%d chars > max_chars=%d). Check a smaller section or raise max_chars.",
        #target.text,
        opts.max_chars
      ),
      vim.log.levels.WARN
    )
    return
  end

  local pcfg = opts[opts.provider] or {}
  notify(string.format("Checking with %s (%s)...", opts.provider, tostring(pcfg.model or "?")))

  providers.check(target.bufnr, target.text, target.filetype, function(raw_issues, req_err)
    if req_err then
      notify(req_err, vim.log.levels.ERROR)
      return
    end
    if not vim.api.nvim_buf_is_valid(target.bufnr) then
      return
    end

    local line_count = vim.api.nvim_buf_line_count(target.bufnr)
    local start_line = math.min(target.start_line, math.max(0, line_count - 1))
    local end_line = math.min(target.end_line, line_count)

    -- If the buffer was edited while in flight, re-anchor against current lines
    local current_lines = target.lines
    if vim.api.nvim_buf_get_changedtick(target.bufnr) ~= target.changedtick then
      current_lines = vim.api.nvim_buf_get_lines(target.bufnr, start_line, end_line, false)
    end

    local anchored = anchor.anchor_issues(current_lines, start_line, raw_issues or {}, opts.severity_filter)
    store.set_issues(target.bufnr, anchored, start_line, end_line)

    if #anchored == 0 then
      notify("No grammar issues found.")
      return
    end

    if opts.auto_review then
      ui.open_review(target.bufnr)
    else
      notify(string.format("Found %d issue(s). Run :GrammarReview to review.", #anchored))
    end
  end)
end

function M.check_paragraph(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local target, err = scope.get_paragraph(bufnr)
  run_check(target, err)
end

function M.check_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local target, err = scope.get_buffer(bufnr)
  run_check(target, err)
end

function M.check_range(line1, line2, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local target, err = scope.get_range(bufnr, line1, line2)
  run_check(target, err)
end

function M.review(bufnr)
  ui.open_review(bufnr or vim.api.nvim_get_current_buf())
end

function M.accept_at_cursor(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local item = store.get_issue_at_cursor(bufnr)
  if not item then
    notify("No grammar issue under cursor.", vim.log.levels.INFO)
    return
  end
  local ok, err = store.accept(bufnr, item.id)
  if not ok then
    notify(err or "Failed to apply fix.", vim.log.levels.WARN)
  end
end

function M.edit_at_cursor(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local item = store.get_issue_at_cursor(bufnr)
  if not item then
    notify("No grammar issue under cursor.", vim.log.levels.INFO)
    return
  end
  vim.ui.input({
    prompt = "Replace with: ",
    default = item.suggestion,
  }, function(input)
    if input ~= nil then
      local ok, err = store.accept(bufnr, item.id, input)
      if not ok then
        notify(err or "Failed to apply fix.", vim.log.levels.WARN)
      end
    end
  end)
end

function M.accept_all_errors(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local n = store.accept_all_errors(bufnr)
  notify(string.format("Accepted %d error fix(es).", n))
end

function M.skip_at_cursor(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local item = store.get_issue_at_cursor(bufnr)
  if not item then
    notify("No grammar issue under cursor.", vim.log.levels.INFO)
    return
  end
  store.skip(bufnr, item.id)
end

function M.clear(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  ui.close_review()
  providers.cancel(bufnr)
  store.clear(bufnr)
end

function M.next_issue(bufnr)
  if not store.jump(bufnr or vim.api.nvim_get_current_buf(), 1) then
    notify("No grammar issues in buffer.", vim.log.levels.INFO)
  end
end

function M.prev_issue(bufnr)
  if not store.jump(bufnr or vim.api.nvim_get_current_buf(), -1) then
    notify("No grammar issues in buffer.", vim.log.levels.INFO)
  end
end

local function register_commands()
  vim.api.nvim_create_user_command("GrammarCheck", function(cmd)
    if cmd.range == 2 then
      M.check_range(cmd.line1, cmd.line2)
    else
      M.check_paragraph()
    end
  end, { range = true, desc = "Check grammar for range or current paragraph" })

  vim.api.nvim_create_user_command("GrammarCheckParagraph", function()
    M.check_paragraph()
  end, { desc = "Check grammar for current paragraph" })

  vim.api.nvim_create_user_command("GrammarCheckBuffer", function()
    M.check_buffer()
  end, { desc = "Check grammar for entire buffer" })

  vim.api.nvim_create_user_command("GrammarReview", function()
    M.review()
  end, { desc = "Open interactive grammar review session" })

  vim.api.nvim_create_user_command("GrammarAccept", function()
    M.accept_at_cursor()
  end, { desc = "Accept grammar fix under cursor" })

  vim.api.nvim_create_user_command("GrammarEdit", function()
    M.edit_at_cursor()
  end, { desc = "Enter a manual correction for grammar issue under cursor" })

  vim.api.nvim_create_user_command("GrammarAcceptAll", function()
    M.accept_all_errors()
  end, { desc = "Accept all error-level grammar fixes in buffer" })

  vim.api.nvim_create_user_command("GrammarSkip", function()
    M.skip_at_cursor()
  end, { desc = "Skip/dismiss grammar issue under cursor" })

  vim.api.nvim_create_user_command("GrammarClear", function()
    M.clear()
  end, { desc = "Clear all grammar diagnostics in buffer" })

  vim.api.nvim_create_user_command("GrammarProvider", function(cmd)
    local arg = vim.trim(cmd.args or "")
    if arg == "" then
      local opts = config.get()
      notify(string.format("Current provider: %s (%s)", opts.provider, opts[opts.provider].model))
      return
    end
    local ok, err = config.set_provider(arg)
    if not ok then
      notify(err, vim.log.levels.ERROR)
    else
      local opts = config.get()
      notify(string.format("Switched provider to %s (%s)", opts.provider, opts[opts.provider].model))
    end
  end, {
    nargs = "?",
    complete = function()
      return { "gemini", "groq", "openrouter" }
    end,
    desc = "Show or switch grammar_check provider",
  })

  vim.api.nvim_create_user_command("GrammarModel", function(cmd)
    local arg = vim.trim(cmd.args or "")
    local opts = config.get()
    if arg == "" then
      notify(string.format("Current model for %s: %s", opts.provider, opts[opts.provider].model))
      return
    end
    local ok, err = config.set_model(arg)
    if not ok then
      notify(err, vim.log.levels.ERROR)
    else
      notify(string.format("Set %s model to %s", opts.provider, arg))
    end
  end, { nargs = "?", desc = "Show or switch model for active grammar_check provider" })
end

local function register_keymaps(km_opt)
  if km_opt == false then
    return
  end
  local km = vim.tbl_extend("force", vim.deepcopy(DEFAULT_KEYMAPS), type(km_opt) == "table" and km_opt or {})

  local function map(mode, lhs, rhs, desc)
    if type(lhs) == "string" and lhs ~= "" then
      vim.keymap.set(mode, lhs, rhs, { silent = true, desc = "Grammar: " .. desc })
    end
  end

  map("n", km.check_paragraph, M.check_paragraph, "Check paragraph")
  map("x", km.check_visual, ":GrammarCheck<CR>", "Check visual selection")
  map("n", km.check_buffer, M.check_buffer, "Check buffer")
  map("n", km.review, M.review, "Review issues")
  map("n", km.accept, M.accept_at_cursor, "Accept fix under cursor")
  map("n", km.skip, M.skip_at_cursor, "Skip issue under cursor")
  map("n", km.clear, M.clear, "Clear diagnostics")
  map("n", km.next_issue, M.next_issue, "Next issue")
  map("n", km.prev_issue, M.prev_issue, "Previous issue")
end

function M.setup(user_opts)
  local opts = config.setup(user_opts)
  register_commands()
  register_keymaps(opts.keymaps)

  local group = vim.api.nvim_create_augroup("GrammarCheckCleanup", { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      providers.cancel(ev.buf)
      store.clear(ev.buf)
    end,
  })
end

return M
