local store = require("grammar_check.store")

local M = {}

local active = nil -- { bufnr, win, float_buf, float_win, index }

local function clear_active_highlight(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, store.highlight_ns, 0, -1)
  end
end

local function wrap_text(text, max_width)
  if not text or text == "" then
    return {}
  end
  local lines = {}
  local current = ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif #current + 1 + #word <= max_width then
      current = current .. " " .. word
    else
      lines[#lines + 1] = current
      current = word
    end
  end
  if current ~= "" then
    lines[#lines + 1] = current
  end
  return lines
end

function M.close_review()
  if not active then
    return
  end
  local s = active
  active = nil

  clear_active_highlight(s.bufnr)

  if s.float_win and vim.api.nvim_win_is_valid(s.float_win) then
    pcall(vim.api.nvim_win_close, s.float_win, true)
  end
  if s.float_buf and vim.api.nvim_buf_is_valid(s.float_buf) then
    pcall(vim.api.nvim_buf_delete, s.float_buf, { force = true })
  end
  if s.win and vim.api.nvim_win_is_valid(s.win) then
    pcall(vim.api.nvim_set_current_win, s.win)
  end
end

local function render_current()
  if not active then
    return
  end
  local s = active
  if not vim.api.nvim_buf_is_valid(s.bufnr) or not vim.api.nvim_win_is_valid(s.win) then
    M.close_review()
    return
  end

  local issues = store.get_issues(s.bufnr)
  if #issues == 0 then
    M.close_review()
    vim.notify("grammar_check: All issues resolved.", vim.log.levels.INFO)
    return
  end

  if s.index > #issues then
    s.index = 1
  elseif s.index < 1 then
    s.index = #issues
  end

  local issue = issues[s.index]

  -- Move main window cursor to the issue and highlight its exact span
  vim.api.nvim_win_set_cursor(s.win, { issue.row + 1, issue.col })
  clear_active_highlight(s.bufnr)
  pcall(vim.api.nvim_buf_set_extmark, s.bufnr, store.highlight_ns, issue.row, issue.col, {
    end_row = issue.end_row,
    end_col = issue.end_col,
    hl_group = "IncSearch",
    priority = 200,
  })

  -- Build float lines
  local max_width = math.min(68, math.max(44, vim.o.columns - 10))
  local orig_display = issue.original:gsub("\n", " ↵ ")
  local sugg_display = issue.suggestion:gsub("\n", " ↵ ")

  local lines = {
    "- " .. orig_display,
    "+ " .. sugg_display,
  }
  local reason_lines = wrap_text(issue.reason, max_width - 2)
  if #reason_lines > 0 then
    lines[#lines + 1] = ""
    for _, rl in ipairs(reason_lines) do
      lines[#lines + 1] = rl
    end
  end

  local title = string.format(" Grammar (%d/%d) · %s ", s.index, #issues, issue.severity)
  local footer = " [a] accept  [e] edit  [s] skip  [n/p] nav  [A] all  [q] quit "

  local width = math.max(#title, #footer)
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.min(math.max(width + 2, 44), vim.o.columns - 6)
  local height = #lines

  -- Populate float buffer
  vim.bo[s.float_buf].modifiable = true
  vim.api.nvim_buf_set_lines(s.float_buf, 0, -1, false, lines)
  vim.bo[s.float_buf].modifiable = false

  -- Apply highlights inside the float
  local hl_ns = store.highlight_ns
  vim.api.nvim_buf_clear_namespace(s.float_buf, hl_ns, 0, -1)
  vim.api.nvim_buf_add_highlight(s.float_buf, hl_ns, "DiagnosticError", 0, 0, -1)
  vim.api.nvim_buf_add_highlight(s.float_buf, hl_ns, "DiagnosticOk", 1, 0, -1)
  for i = 3, #lines - 1 do
    vim.api.nvim_buf_add_highlight(s.float_buf, hl_ns, "Comment", i, 0, -1)
  end

  local win_cfg = {
    relative = "win",
    win = s.win,
    bufpos = { issue.row, issue.col },
    row = 1,
    col = 0,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "left",
    footer = footer,
    footer_pos = "center",
    zindex = 60,
  }

  if s.float_win and vim.api.nvim_win_is_valid(s.float_win) then
    vim.api.nvim_win_set_config(s.float_win, win_cfg)
  else
    s.float_win = vim.api.nvim_open_win(s.float_buf, true, win_cfg)
    vim.wo[s.float_win].wrap = true
    vim.wo[s.float_win].cursorline = false
  end
end

--- Open the interactive review session for `bufnr`.
---@param bufnr? integer
function M.open_review(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local issues = store.get_issues(bufnr)
  if #issues == 0 then
    vim.notify("grammar_check: No grammar issues to review.", vim.log.levels.INFO)
    return
  end

  M.close_review()

  local main_win = vim.api.nvim_get_current_win()
  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[float_buf].bufhidden = "wipe"
  vim.bo[float_buf].buftype = "nofile"
  vim.bo[float_buf].swapfile = false
  vim.bo[float_buf].filetype = "grammar_check_review"

  -- Start at the issue closest to or after current cursor
  local cur_row = vim.api.nvim_win_get_cursor(main_win)[1] - 1
  local start_idx = 1
  for i, item in ipairs(issues) do
    if item.row >= cur_row then
      start_idx = i
      break
    end
  end

  active = {
    bufnr = bufnr,
    win = main_win,
    float_buf = float_buf,
    float_win = nil,
    index = start_idx,
    in_input = false,
  }

  local map_opts = { buffer = float_buf, nowait = true, silent = true }

  vim.keymap.set("n", "a", function()
    if not active then
      return
    end
    local list = store.get_issues(active.bufnr)
    local item = list[active.index]
    if item then
      store.accept(active.bufnr, item.id)
    end
    render_current()
  end, map_opts)

  vim.keymap.set("n", "e", function()
    if not active then
      return
    end
    local s = active
    local list = store.get_issues(s.bufnr)
    local item = list[s.index]
    if not item then
      render_current()
      return
    end

    s.in_input = true
    vim.ui.input({
      prompt = "Replace with: ",
      default = item.suggestion,
    }, function(input)
      if active ~= s then
        return
      end
      s.in_input = false
      if input ~= nil then
        store.accept(s.bufnr, item.id, input)
      end
      if s.float_win and vim.api.nvim_win_is_valid(s.float_win) then
        pcall(vim.api.nvim_set_current_win, s.float_win)
      end
      render_current()
    end)
  end, map_opts)

  vim.keymap.set("n", "s", function()
    if not active then
      return
    end
    local list = store.get_issues(active.bufnr)
    local item = list[active.index]
    if item then
      store.skip(active.bufnr, item.id)
    end
    render_current()
  end, map_opts)

  vim.keymap.set("n", "n", function()
    if not active then
      return
    end
    active.index = active.index + 1
    render_current()
  end, map_opts)

  vim.keymap.set("n", "p", function()
    if not active then
      return
    end
    active.index = active.index - 1
    render_current()
  end, map_opts)

  vim.keymap.set("n", "A", function()
    if not active then
      return
    end
    local n = store.accept_all_errors(active.bufnr)
    vim.notify(string.format("grammar_check: Accepted %d error fix(es).", n), vim.log.levels.INFO)
    render_current()
  end, map_opts)

  vim.keymap.set("n", "q", M.close_review, map_opts)
  vim.keymap.set("n", "<Esc>", M.close_review, map_opts)

  vim.api.nvim_create_autocmd({ "BufLeave", "WinClosed" }, {
    buffer = float_buf,
    callback = function()
      if active and active.in_input then
        return
      end
      vim.schedule(M.close_review)
    end,
  })

  render_current()
end

return M
