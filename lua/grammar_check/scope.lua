local M = {}

local function is_blank(line)
  return line == nil or line:match("^%s*$") ~= nil
end

local function build_scope(bufnr, start_line, end_line)
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_line, end_line, false)
  local text = table.concat(lines, "\n")
  if text:match("^%s*$") then
    return nil, "Selected text is empty"
  end
  return {
    bufnr = bufnr,
    start_line = start_line, -- 0-indexed inclusive
    end_line = end_line, -- 0-indexed exclusive
    lines = lines,
    text = text,
    filetype = vim.bo[bufnr].filetype or "",
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
  }, nil
end

--- Extract the entire buffer.
---@param bufnr integer
function M.get_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  return build_scope(bufnr, 0, line_count)
end

--- Extract a 1-indexed inclusive line range (as passed by Neovim commands).
---@param bufnr integer
---@param line1 integer
---@param line2 integer
function M.get_range(bufnr, line1, line2)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local start_line = math.max(0, math.min(line1, line2) - 1)
  local end_line = math.min(line_count, math.max(line1, line2))
  return build_scope(bufnr, start_line, end_line)
end

--- Extract the contiguous non-blank paragraph surrounding cursor_row (0-indexed).
---@param bufnr integer
---@param cursor_row? integer 0-indexed row; defaults to current cursor line
function M.get_paragraph(bufnr, cursor_row)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if cursor_row == nil then
    cursor_row = vim.api.nvim_win_get_cursor(0)[1] - 1
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return nil, "Buffer is empty"
  end

  local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, line_count, false)
  if is_blank(all_lines[cursor_row + 1]) then
    return nil, "Cursor is on a blank line"
  end

  local start_line = cursor_row
  while start_line > 0 and not is_blank(all_lines[start_line]) do
    start_line = start_line - 1
  end

  local end_line = cursor_row + 1
  while end_line < line_count and not is_blank(all_lines[end_line + 1]) do
    end_line = end_line + 1
  end

  return build_scope(bufnr, start_line, end_line)
end

return M
