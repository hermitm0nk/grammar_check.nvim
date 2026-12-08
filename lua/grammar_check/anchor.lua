local M = {}

local function is_ws_byte(b)
  return b == 32 or b == 9 or b == 13 or b == 10 -- space, tab, CR, LF
end

--- Normalize runs of ASCII whitespace into single spaces.
---@param s string
---@return string
local function normalize_ws(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("[ \t\r\n]+", " "))
end

local function trim_ws(s)
  return (normalize_ws(s):gsub("^ ", ""):gsub(" $", ""))
end

--- Build a whitespace-normalized string from buffer lines along with
--- exact byte-offset mappings back to (0-indexed row, 0-indexed byte col).
---@param lines string[]
---@param start_line integer 0-indexed starting row in buffer
---@return string norm_text
---@return table[] start_pos 1-indexed array of {row, col}
---@return table[] end_pos 1-indexed array of {row, col}
local function build_norm_index(lines, start_line)
  local chars = {}
  local start_pos = {}
  local end_pos = {}
  local n = 0

  local in_ws = false
  local ws_start_row, ws_start_col
  local ws_end_row, ws_end_col

  local function flush_ws()
    if in_ws then
      n = n + 1
      chars[n] = " "
      start_pos[n] = { ws_start_row, ws_start_col }
      end_pos[n] = { ws_end_row, ws_end_col }
      in_ws = false
    end
  end

  for idx, line in ipairs(lines) do
    local row = start_line + idx - 1
    local len = #line
    for i = 1, len do
      local b = line:byte(i)
      local col = i - 1
      if is_ws_byte(b) then
        if not in_ws then
          in_ws = true
          ws_start_row, ws_start_col = row, col
        end
        ws_end_row, ws_end_col = row, col + 1
      else
        flush_ws()
        n = n + 1
        chars[n] = string.char(b)
        start_pos[n] = { row, col }
        end_pos[n] = { row, col + 1 }
      end
    end

    -- Implicit newline between lines acts as whitespace
    if idx < #lines then
      if not in_ws then
        in_ws = true
        ws_start_row, ws_start_col = row, len
      end
      ws_end_row, ws_end_col = row + 1, 0
    end
  end
  flush_ws()

  return table.concat(chars), start_pos, end_pos
end

--- Find all plain (non-pattern) occurrences of `needle` in `haystack`.
---@param haystack string
---@param needle string
---@return integer[] start_indices (1-based)
local function find_all_plain(haystack, needle)
  local res = {}
  if needle == "" then
    return res
  end
  local init = 1
  while true do
    local s = haystack:find(needle, init, true)
    if not s then
      break
    end
    res[#res + 1] = s
    init = s + 1
  end
  return res
end

--- Find unique occurrence of `prefix .. original .. suffix` (handling optional
--- space boundaries if the LLM omitted a boundary space).
---@param norm_text string
---@param prefix string
---@param orig string
---@param suffix string
---@return integer?, integer? 1-based inclusive start and end of `orig` in `norm_text`
local function match_with_context(norm_text, prefix, orig, suffix)
  local p_variants = prefix ~= "" and { prefix } or { "" }
  if prefix ~= "" and prefix:sub(-1) ~= " " and orig:sub(1, 1) ~= " " then
    p_variants[#p_variants + 1] = prefix .. " "
  end

  local s_variants = suffix ~= "" and { suffix } or { "" }
  if suffix ~= "" and suffix:sub(1, 1) ~= " " and orig:sub(-1) ~= " " then
    s_variants[#s_variants + 1] = " " .. suffix
  end

  for _, pv in ipairs(p_variants) do
    for _, sv in ipairs(s_variants) do
      local full = pv .. orig .. sv
      local hits = find_all_plain(norm_text, full)
      if #hits == 1 then
        local orig_start = hits[1] + #pv
        local orig_end = orig_start + #orig - 1
        return orig_start, orig_end
      end
    end
  end
  return nil, nil
end

--- Score how well `norm_text` around [orig_start, orig_end] matches `prefix` and `suffix`.
local function context_score(norm_text, orig_start, orig_end, prefix, suffix)
  local score = 0

  -- Compare trailing characters of prefix with text immediately before orig_start
  if prefix ~= "" then
    local p = prefix
    local max_len = math.min(#p, orig_start - 1)
    for i = 1, max_len do
      if p:byte(#p - i + 1) == norm_text:byte(orig_start - i) then
        score = score + 1
      else
        break
      end
    end
  end

  -- Compare leading characters of suffix with text immediately after orig_end
  if suffix ~= "" then
    local s = suffix
    local remaining = #norm_text - orig_end
    local max_len = math.min(#s, remaining)
    for i = 1, max_len do
      if s:byte(i) == norm_text:byte(orig_end + i) then
        score = score + 1
      else
        break
      end
    end
  end

  return score
end

--- Resolve a single issue into 1-based [orig_start, orig_end] inside `norm_text`.
local function resolve_span(norm_text, raw_prefix, raw_orig, raw_suffix)
  local orig = trim_ws(raw_orig or "")
  if orig == "" then
    return nil, nil
  end

  local prefix = normalize_ws(raw_prefix or ""):gsub("^ ", "")
  local suffix = normalize_ws(raw_suffix or ""):gsub(" $", "")

  -- Tier 1: Full context (prefix + original + suffix)
  if prefix ~= "" and suffix ~= "" then
    local s, e = match_with_context(norm_text, prefix, orig, suffix)
    if s then
      return s, e
    end
  end

  -- Tier 2: One-sided context (prefix + original, or original + suffix)
  if prefix ~= "" then
    local s, e = match_with_context(norm_text, prefix, orig, "")
    if s then
      return s, e
    end
  end
  if suffix ~= "" then
    local s, e = match_with_context(norm_text, "", orig, suffix)
    if s then
      return s, e
    end
  end

  -- Tier 3: All occurrences of `original`, disambiguated by context overlap
  local hits = find_all_plain(norm_text, orig)
  if #hits == 0 then
    return nil, nil
  end
  if #hits == 1 then
    return hits[1], hits[1] + #orig - 1
  end

  local best_idx, best_score, second_score = nil, -1, -1
  for _, h in ipairs(hits) do
    local sc = context_score(norm_text, h, h + #orig - 1, prefix, suffix)
    if sc > best_score then
      second_score = best_score
      best_score = sc
      best_idx = h
    elseif sc > second_score then
      second_score = sc
    end
  end

  -- Accept only if there is a clear, non-tied winner
  if best_idx and best_score > 0 and best_score > second_score then
    return best_idx, best_idx + #orig - 1
  end

  return nil, nil
end

--- Anchor LLM-returned issues onto exact buffer coordinates.
---@param lines string[]
---@param start_line integer 0-indexed starting line of `lines` in buffer
---@param raw_issues table[]
---@param severity_filter? string "all" | "error"
---@return table[] anchored_issues
function M.anchor_issues(lines, start_line, raw_issues, severity_filter)
  if type(raw_issues) ~= "table" or #raw_issues == 0 then
    return {}
  end

  local norm_text, start_pos, end_pos = build_norm_index(lines, start_line)
  local results = {}

  for _, item in ipairs(raw_issues) do
    if type(item) == "table" and type(item.original) == "string" and type(item.suggestion) == "string" then
      local severity = (item.severity == "style") and "style" or "error"
      if severity_filter == "error" and severity ~= "error" then
        goto continue
      end
      if item.original == item.suggestion then
        goto continue
      end

      local s, e = resolve_span(norm_text, item.prefix, item.original, item.suffix)
      if s and e and start_pos[s] and end_pos[e] then
        local sp = start_pos[s]
        local ep = end_pos[e]
        results[#results + 1] = {
          row = sp[1],
          col = sp[2],
          end_row = ep[1],
          end_col = ep[2],
          original = item.original,
          suggestion = item.suggestion,
          reason = type(item.reason) == "string" and item.reason or "",
          severity = severity,
        }
      end
    end
    ::continue::
  end

  -- Sort top-to-bottom, left-to-right
  table.sort(results, function(a, b)
    if a.row ~= b.row then
      return a.row < b.row
    end
    return a.col < b.col
  end)

  -- Drop overlapping spans (keep earlier/first one)
  local deduped = {}
  for _, item in ipairs(results) do
    local prev = deduped[#deduped]
    local overlaps = prev
      and (item.row < prev.end_row or (item.row == prev.end_row and item.col < prev.end_col))
    if not overlaps then
      deduped[#deduped + 1] = item
    end
  end

  return deduped
end

return M
