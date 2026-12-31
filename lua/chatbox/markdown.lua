local M = {}

--- Extract all fenced code blocks from an array of Markdown lines.
--- Returns a list of `{ lang, start_line, end_line, code }` (1-indexed line numbers).
function M.extract_code_blocks(lines)
  local blocks = {}
  local in_block = false
  local fence_char = nil
  local fence_len = 0
  local current = nil

  for idx, line in ipairs(lines or {}) do
    if not in_block then
      local ticks, lang = line:match("^%s*(```+)%s*(.*)$")
      local tildes, tlang = nil, nil
      if not ticks then
        tildes, tlang = line:match("^%s*(~~~+)%s*(.*)$")
      end
      local fence = ticks or tildes
      if fence then
        in_block = true
        fence_char = fence:sub(1, 1)
        fence_len = #fence
        current = {
          lang = (lang or tlang or ""):match("^(%S*)") or "",
          start_line = idx,
          end_line = idx,
          lines = {},
        }
      end
    else
      local close_pat = "^%s*" .. string.rep(fence_char, fence_len) .. "+%s*$"
      if line:match(close_pat) then
        current.end_line = idx
        current.code = table.concat(current.lines, "\n")
        current.lines = nil
        blocks[#blocks + 1] = current
        in_block = false
        current = nil
      else
        current.lines[#current.lines + 1] = line
      end
    end
  end

  -- Handle an unclosed streaming fence gracefully
  if in_block and current then
    current.end_line = #(lines or {})
    current.code = table.concat(current.lines, "\n")
    current.lines = nil
    blocks[#blocks + 1] = current
  end

  return blocks
end

--- Pick the fenced code block containing `cursor_line`, or fall back to the last code block.
function M.pick_code_block(lines, cursor_line)
  local blocks = M.extract_code_blocks(lines)
  if #blocks == 0 then
    return nil
  end
  if cursor_line then
    for _, b in ipairs(blocks) do
      if cursor_line >= b.start_line and cursor_line <= b.end_line then
        return b
      end
    end
  end
  return blocks[#blocks]
end

return M
