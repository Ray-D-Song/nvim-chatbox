local M = {}

local ROOT_MARKERS = {
  ".git",
  "package.json",
  "Cargo.toml",
  "go.mod",
  "pyproject.toml",
  "Makefile",
  "build.zig",
  "pom.xml",
}

local function normalize_sep(path)
  return (path:gsub("\\", "/"):gsub("/+$", ""))
end

--- Advance past a single UTF-8 character starting at 1-based byte index `idx`.
local function utf8_char_end(str, idx)
  local len = #str
  if idx > len then
    return len
  end
  local b = str:byte(idx)
  if not b then
    return len
  end
  if b < 0x80 then
    return idx
  elseif b >= 0xF0 then
    return math.min(idx + 3, len)
  elseif b >= 0xE0 then
    return math.min(idx + 2, len)
  elseif b >= 0xC0 then
    return math.min(idx + 1, len)
  end
  -- Continuation byte: scan forward to end of char
  local i = idx
  while i < len do
    local nb = str:byte(i + 1)
    if not nb or nb < 0x80 or nb >= 0xC0 then
      break
    end
    i = i + 1
  end
  return i
end

--- Pure helper to slice selected text from buffer lines across v / V / <C-v>.
--- `start_pos` and `end_pos` are `{ line, col }` (1-indexed line and byte col).
function M.extract_selection(lines, mode, pos_a, pos_b, exclusive)
  if not lines or #lines == 0 then
    return "", 1, 1
  end

  local l1, c1 = pos_a[1], pos_a[2]
  local l2, c2 = pos_b[1], pos_b[2]

  if l1 > l2 or (l1 == l2 and c1 > c2) then
    l1, l2 = l2, l1
    c1, c2 = c2, c1
  end

  l1 = math.max(1, math.min(l1, #lines))
  l2 = math.max(1, math.min(l2, #lines))

  local sliced = {}

  if mode == "V" then
    for i = l1, l2 do
      sliced[#sliced + 1] = lines[i] or ""
    end
  elseif mode == "\22" then
    local sc = math.min(pos_a[2], pos_b[2])
    local ec = math.max(pos_a[2], pos_b[2])
    for i = l1, l2 do
      local line = lines[i] or ""
      if #line == 0 then
        sliced[#sliced + 1] = ""
      else
        local s = math.max(1, math.min(sc, #line + 1))
        local e = exclusive and math.max(0, ec - 1) or utf8_char_end(line, ec)
        if s > #line or e < s then
          sliced[#sliced + 1] = ""
        else
          sliced[#sliced + 1] = line:sub(s, e)
        end
      end
    end
  else
    -- Characterwise visual mode ("v")
    for i = l1, l2 do
      local line = lines[i] or ""
      if l1 == l2 then
        local s = math.max(1, math.min(c1, #line + 1))
        local e = exclusive and math.max(0, c2 - 1) or utf8_char_end(line, c2)
        if s > #line or e < s then
          sliced[#sliced + 1] = ""
        else
          sliced[#sliced + 1] = line:sub(s, e)
        end
      elseif i == l1 then
        local s = math.max(1, math.min(c1, #line + 1))
        sliced[#sliced + 1] = s <= #line and line:sub(s) or ""
      elseif i == l2 then
        local e = exclusive and math.max(0, c2 - 1) or utf8_char_end(line, c2)
        sliced[#sliced + 1] = e >= 1 and line:sub(1, e) or ""
      else
        sliced[#sliced + 1] = line
      end
    end
  end

  return table.concat(sliced, "\n"), l1, l2
end

function M.detect_root(bufnr, filepath)
  if vim and vim.fs and vim.fs.root then
    local target = (filepath and filepath ~= "") and filepath or bufnr
    local ok, found = pcall(vim.fs.root, target, ROOT_MARKERS)
    if ok and type(found) == "string" and found ~= "" then
      return normalize_sep(found)
    end
  end

  local cwd = vim and vim.fn and vim.fn.getcwd() or "."
  return normalize_sep(cwd)
end

function M.relpath(filepath, root)
  if not filepath or filepath == "" then
    return "[No Name]"
  end
  local norm_file = normalize_sep(filepath)
  local norm_root = root and normalize_sep(root) or ""
  if norm_root ~= "" and norm_file:sub(1, #norm_root + 1) == norm_root .. "/" then
    return norm_file:sub(#norm_root + 2)
  end
  return norm_file
end

local function get_screen_anchor(winid, line)
  local ok, pos = pcall(vim.fn.screenpos, winid, line, 1)
  if ok and type(pos) == "table" and pos.row and pos.row > 0 then
    return { row = pos.row, col = pos.col or 1 }
  end
  return nil
end

--- Capture the active visual selection (called while still in visual mode) or last visual marks.
function M.capture_visual()
  local bufnr = vim.api.nvim_get_current_buf()
  local winid = vim.api.nvim_get_current_win()
  local mode = vim.fn.mode()
  local in_visual = (mode == "v" or mode == "V" or mode == "\22")

  local pos_a, pos_b
  if in_visual then
    local vpos = vim.fn.getpos("v")
    local cpos = vim.fn.getpos(".")
    pos_a = { vpos[2], vpos[3] }
    pos_b = { cpos[2], cpos[3] }
  else
    mode = vim.fn.visualmode()
    if mode == "" then
      mode = "V"
    end
    local spos = vim.fn.getpos("'<")
    local epos = vim.fn.getpos("'>")
    pos_a = { spos[2], spos[3] }
    pos_b = { epos[2], epos[3] }
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local exclusive = vim.o.selection == "exclusive"
  local text, start_line, end_line = M.extract_selection(lines, mode, pos_a, pos_b, exclusive)

  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local root = M.detect_root(bufnr, filepath)
  local relpath = M.relpath(filepath, root)
  local filetype = vim.bo[bufnr].filetype or ""
  local anchor = get_screen_anchor(winid, end_line)

  if in_visual then
    -- Exit visual mode synchronously without draining pending user typeahead into the source buffer.
    vim.cmd("silent! normal! \27")
  end

  return {
    bufnr = bufnr,
    winid = winid,
    filepath = filepath,
    relpath = relpath,
    root = root,
    filetype = filetype,
    start_line = start_line,
    end_line = end_line,
    text = text,
    has_selection = text ~= "",
    anchor = anchor,
  }
end

--- Capture current buffer context without a visual selection (used by :Chatbox in normal mode).
function M.capture_buffer()
  local bufnr = vim.api.nvim_get_current_buf()
  local winid = vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local cur_line = cursor[1]
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local root = M.detect_root(bufnr, filepath)
  local relpath = M.relpath(filepath, root)
  local filetype = vim.bo[bufnr].filetype or ""
  local anchor = get_screen_anchor(winid, cur_line)

  return {
    bufnr = bufnr,
    winid = winid,
    filepath = filepath,
    relpath = relpath,
    root = root,
    filetype = filetype,
    start_line = cur_line,
    end_line = cur_line,
    text = "",
    has_selection = false,
    anchor = anchor,
  }
end

return M
