local M = {}

M.diag_ns = vim.api.nvim_create_namespace("grammar_check_diagnostics")
M.mark_ns = vim.api.nvim_create_namespace("grammar_check_extmarks")
M.highlight_ns = vim.api.nvim_create_namespace("grammar_check_active_hl")

-- Configure non-intrusive diagnostics for prose buffers
vim.diagnostic.config({
  virtual_text = false,
  underline = true,
  signs = true,
  severity_sort = true,
}, M.diag_ns)

---@type table<integer, table<integer, table>>
local buffers = {}
local next_id = 1

local function ensure_buf(bufnr)
  if not buffers[bufnr] then
    buffers[bufnr] = {}
  end
  return buffers[bufnr]
end

local function live_span(bufnr, mark_id)
  local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, M.mark_ns, mark_id, { details = true })
  if not pos or #pos < 3 then
    return nil
  end
  local details = pos[3]
  if details.invalid or details.end_row == nil or details.end_col == nil then
    return nil
  end
  -- Drop collapsed (zero-width) extmarks (e.g., user deleted the entire text)
  if pos[1] == details.end_row and pos[2] == details.end_col then
    return nil
  end
  return pos[1], pos[2], details.end_row, details.end_col
end

--- Return all currently valid issues for `bufnr`, sorted top-to-bottom, left-to-right.
---@param bufnr integer
---@return table[]
function M.get_issues(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    buffers[bufnr] = nil
    return {}
  end

  local store = buffers[bufnr]
  if not store then
    return {}
  end

  local live = {}
  for id, item in pairs(store) do
    local row, col, end_row, end_col = live_span(bufnr, item.extmark_id)
    if row then
      live[#live + 1] = {
        id = id,
        extmark_id = item.extmark_id,
        row = row,
        col = col,
        end_row = end_row,
        end_col = end_col,
        original = item.original,
        suggestion = item.suggestion,
        reason = item.reason,
        severity = item.severity,
      }
    else
      pcall(vim.api.nvim_buf_del_extmark, bufnr, M.mark_ns, item.extmark_id)
      store[id] = nil
    end
  end

  table.sort(live, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)

  return live
end

--- Mirror live extmark issues into `vim.diagnostic`.
---@param bufnr integer
function M.sync_diagnostics(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  local issues = M.get_issues(bufnr)
  local diags = {}
  for _, item in ipairs(issues) do
    local msg = string.format("→ %s", item.suggestion)
    if item.reason ~= "" then
      msg = msg .. " (" .. item.reason .. ")"
    end
    diags[#diags + 1] = {
      lnum = item.row,
      col = item.col,
      end_lnum = item.end_row,
      end_col = item.end_col,
      severity = item.severity == "style" and vim.diagnostic.severity.HINT or vim.diagnostic.severity.WARN,
      source = "grammar_check",
      message = msg,
      user_data = {
        id = item.id,
        original = item.original,
        suggestion = item.suggestion,
        reason = item.reason,
        severity = item.severity,
      },
    }
  end

  vim.diagnostic.set(M.diag_ns, bufnr, diags, {})
end

--- Clear issues in `bufnr`, optionally limited to [start_line, end_line) (0-indexed).
---@param bufnr integer
---@param start_line? integer
---@param end_line? integer
function M.clear(bufnr, start_line, end_line)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    buffers[bufnr] = nil
    return
  end

  if start_line == nil or end_line == nil then
    buffers[bufnr] = {}
    vim.api.nvim_buf_clear_namespace(bufnr, M.mark_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, M.highlight_ns, 0, -1)
    vim.diagnostic.reset(M.diag_ns, bufnr)
    return
  end

  local store = buffers[bufnr]
  if store then
    for id, item in pairs(store) do
      local row = live_span(bufnr, item.extmark_id)
      if not row or (row >= start_line and row < end_line) then
        pcall(vim.api.nvim_buf_del_extmark, bufnr, M.mark_ns, item.extmark_id)
        store[id] = nil
      end
    end
  end
  M.sync_diagnostics(bufnr)
end

--- Store newly anchored issues for `bufnr` (replacing any prior issues in [start_line, end_line)).
---@param bufnr integer
---@param anchored_issues table[]
---@param start_line? integer
---@param end_line? integer
---@return table[] live_issues
function M.set_issues(bufnr, anchored_issues, start_line, end_line)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  M.clear(bufnr, start_line, end_line)

  local store = ensure_buf(bufnr)
  local line_count = vim.api.nvim_buf_line_count(bufnr)

  for _, item in ipairs(anchored_issues) do
    if item.row < line_count and item.end_row < line_count then
      local ok, mark_id = pcall(vim.api.nvim_buf_set_extmark, bufnr, M.mark_ns, item.row, item.col, {
        end_row = item.end_row,
        end_col = item.end_col,
        right_gravity = true,
        end_right_gravity = false,
      })
      if ok and mark_id then
        local id = next_id
        next_id = next_id + 1
        store[id] = {
          id = id,
          extmark_id = mark_id,
          original = item.original,
          suggestion = item.suggestion,
          reason = item.reason,
          severity = item.severity,
        }
      end
    end
  end

  M.sync_diagnostics(bufnr)
  return M.get_issues(bufnr)
end

--- Find the issue under (cursor_row, cursor_col), or fallback to the first issue on cursor_row.
---@param bufnr integer
---@param cursor_row? integer 0-indexed
---@param cursor_col? integer 0-indexed
---@return table?
function M.get_issue_at_cursor(bufnr, cursor_row, cursor_col)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if cursor_row == nil or cursor_col == nil then
    local pos = vim.api.nvim_win_get_cursor(0)
    cursor_row = pos[1] - 1
    cursor_col = pos[2]
  end

  local issues = M.get_issues(bufnr)
  local same_line_fallback = nil

  for _, item in ipairs(issues) do
    local after_start = (cursor_row > item.row) or (cursor_row == item.row and cursor_col >= item.col)
    local before_end = (cursor_row < item.end_row) or (cursor_row == item.end_row and cursor_col <= item.end_col)
    if after_start and before_end then
      return item
    end
    if not same_line_fallback and cursor_row >= item.row and cursor_row <= item.end_row then
      same_line_fallback = item
    end
  end

  return same_line_fallback
end

--- Accept (apply) a specific issue by ID, optionally using `override_text` instead of the LLM suggestion.
---@param bufnr integer
---@param issue_id integer
---@param override_text? string
---@return boolean, string?
function M.accept(bufnr, issue_id, override_text)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local store = buffers[bufnr]
  local item = store and store[issue_id]
  if not item then
    return false, "Issue no longer exists"
  end

  local row, col, end_row, end_col = live_span(bufnr, item.extmark_id)
  if not row then
    store[issue_id] = nil
    M.sync_diagnostics(bufnr)
    return false, "Issue span is no longer valid"
  end

  local text_to_apply = override_text ~= nil and override_text or item.suggestion
  local replacement = vim.split(text_to_apply, "\n", { plain = true })
  local ok, err = pcall(vim.api.nvim_buf_set_text, bufnr, row, col, end_row, end_col, replacement)
  if not ok then
    return false, "Failed to apply fix: " .. tostring(err)
  end

  pcall(vim.api.nvim_buf_del_extmark, bufnr, M.mark_ns, item.extmark_id)
  store[issue_id] = nil
  M.sync_diagnostics(bufnr)
  return true, nil
end

--- Accept all remaining issues with `severity == "error"`.
---@param bufnr integer
---@return integer count_applied
function M.accept_all_errors(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local issues = M.get_issues(bufnr)
  local count = 0

  -- Apply bottom-to-top so line numbers remain stable
  for i = #issues, 1, -1 do
    local item = issues[i]
    if item.severity == "error" then
      local ok = M.accept(bufnr, item.id)
      if ok then
        count = count + 1
      end
    end
  end
  return count
end

--- Dismiss/skip a specific issue without modifying text.
---@param bufnr integer
---@param issue_id integer
---@return boolean
function M.skip(bufnr, issue_id)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local store = buffers[bufnr]
  local item = store and store[issue_id]
  if not item then
    return false
  end

  pcall(vim.api.nvim_buf_del_extmark, bufnr, M.mark_ns, item.extmark_id)
  store[issue_id] = nil
  M.sync_diagnostics(bufnr)
  return true
end

--- Jump to the next (direction = 1) or previous (direction = -1) grammar issue.
---@param bufnr integer
---@param direction integer 1 or -1
---@return table?
function M.jump(bufnr, direction)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local issues = M.get_issues(bufnr)
  if #issues == 0 then
    return nil
  end

  local pos = vim.api.nvim_win_get_cursor(0)
  local cur_row, cur_col = pos[1] - 1, pos[2]
  local target = nil

  if direction >= 0 then
    for _, item in ipairs(issues) do
      if item.row > cur_row or (item.row == cur_row and item.col > cur_col) then
        target = item
        break
      end
    end
    target = target or issues[1]
  else
    for i = #issues, 1, -1 do
      local item = issues[i]
      if item.row < cur_row or (item.row == cur_row and item.col < cur_col) then
        target = item
        break
      end
    end
    target = target or issues[#issues]
  end

  if target then
    vim.api.nvim_win_set_cursor(0, { target.row + 1, target.col })
  end
  return target
end

return M
