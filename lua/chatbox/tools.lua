local config = require("chatbox.config")

local M = {}

local MAX_TOOL_OUTPUT_BYTES = 24000

local function normalize_path(path)
  if type(path) ~= "string" then
    return ""
  end
  local p = path:gsub("\\", "/")
  local is_abs = p:sub(1, 1) == "/"
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        table.remove(parts)
      elseif not is_abs then
        parts[#parts + 1] = ".."
      end
    elseif seg ~= "." and seg ~= "" then
      parts[#parts + 1] = seg
    end
  end
  local joined = table.concat(parts, "/")
  if is_abs then
    return "/" .. joined
  end
  return joined == "" and "." or joined
end

local function is_abs_path(path)
  return type(path) == "string" and (path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil)
end

local function get_uv()
  return vim and (vim.uv or vim.loop) or nil
end

local function realpath(path)
  local uv = get_uv()
  if uv and uv.fs_realpath then
    local rp = uv.fs_realpath(path)
    if rp then
      return normalize_path(rp)
    end
  end
  return normalize_path(path)
end

local function is_within(path, root)
  if path == root then
    return true
  end
  if root == "/" then
    return path:sub(1, 1) == "/"
  end
  return path:sub(1, #root + 1) == root .. "/"
end

--- Resolve `target_path` relative to `ctx.root` and enforce workspace sandbox unless configured otherwise.
function M.resolve_path(ctx, target_path, opts)
  opts = opts or config.get()
  local root = normalize_path((ctx and ctx.root) or (vim and vim.fn and vim.fn.getcwd()) or ".")
  local allow_outside = opts.tools and opts.tools.allow_outside_root

  local raw = (type(target_path) == "string" and target_path ~= "") and target_path or "."
  local candidate = is_abs_path(raw) and normalize_path(raw) or normalize_path(root .. "/" .. raw)

  -- Always allow the active source file the user opened chatbox from.
  local active_file = (ctx and ctx.filepath and ctx.filepath ~= "") and normalize_path(ctx.filepath) or nil
  if active_file and candidate == active_file then
    return candidate, nil
  end

  if not allow_outside then
    if not is_within(candidate, root) then
      return nil, string.format("Access denied: path '%s' is outside project root '%s'", raw, root)
    end
    local real_root = realpath(root)
    local real_cand = realpath(candidate)
    if real_cand ~= candidate and not is_within(real_cand, real_root) then
      return nil, string.format("Access denied: symlink '%s' resolves outside project root", raw)
    end
  end

  return candidate, nil
end

local function relpath(abs_path, root)
  local nr = normalize_path(root or ".")
  local np = normalize_path(abs_path)
  if is_within(np, nr) then
    if np == nr then
      return "."
    end
    return np:sub(#nr + 2)
  end
  return np
end

local function build_ignore_set(opts)
  local set = {}
  local list = (opts.tools and opts.tools.ignore_dirs) or config.defaults.tools.ignore_dirs
  for _, dir in ipairs(list) do
    set[dir] = true
  end
  return set
end

--- Convert a simple glob pattern (* and ?) into a Lua pattern.
function M.glob_to_lua_pattern(glob)
  local escaped = glob:gsub("([%^%$%(%)%%%.%[%]%+%-])", "%%%1")
  escaped = escaped:gsub("%*", ".*"):gsub("%?", ".")
  return "^" .. escaped .. "$"
end

local function matches_glob(path, glob)
  if not glob or glob == "" then
    return true
  end
  local pat = M.glob_to_lua_pattern(glob:lower())
  local lower_path = path:lower()
  local basename = lower_path:match("[^/]+$") or lower_path
  return lower_path:match(pat) ~= nil or basename:match(pat) ~= nil
end

local function truncate_output(text, max_bytes)
  max_bytes = max_bytes or MAX_TOOL_OUTPUT_BYTES
  if #text <= max_bytes then
    return text
  end
  return text:sub(1, max_bytes) .. "\n... [output truncated]"
end

local function find_loaded_buffer(abs_path)
  if not (vim and vim.api and vim.api.nvim_list_bufs) then
    return nil
  end
  local target = normalize_path(abs_path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name and name ~= "" and normalize_path(name) == target then
        return buf
      end
    end
  end
  return nil
end

local function read_file_lines(abs_path)
  local bufnr = find_loaded_buffer(abs_path)
  if bufnr then
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    return lines, nil, true
  end

  local f, err = io.open(abs_path, "rb")
  if not f then
    return nil, "Cannot open file: " .. tostring(err), false
  end
  local content = f:read("*a")
  f:close()

  if not content then
    return {}, nil, false
  end

  -- Reject binary files by inspecting the first 4KB for NUL bytes.
  local sample = content:sub(1, 4096)
  if sample:find("\0", 1, true) then
    return nil, "Refusing to read binary file", false
  end

  content = content:gsub("\r\n", "\n")
  local lines = {}
  local pos = 1
  local len = #content
  while pos <= len do
    local nl = content:find("\n", pos, true)
    if nl then
      lines[#lines + 1] = content:sub(pos, nl - 1)
      pos = nl + 1
    else
      lines[#lines + 1] = content:sub(pos)
      break
    end
  end
  return lines, nil, false
end

local function scan_dir_entries(dir)
  local uv = get_uv()
  if uv and uv.fs_scandir then
    local handle, err = uv.fs_scandir(dir)
    if not handle then
      return nil, err
    end
    local entries = {}
    while true do
      local name, ftype = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      entries[#entries + 1] = { name = name, type = ftype }
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    return entries, nil
  end

  -- Fallback for standalone LuaJIT environments without libuv
  local escaped = "'" .. dir:gsub("'", "'\\''") .. "'"
  local pipe = io.popen("ls -Ap " .. escaped .. " 2>/dev/null")
  if not pipe then
    return nil, "Unable to list directory"
  end
  local entries = {}
  for line in pipe:lines() do
    if line ~= "" and line ~= "./" and line ~= "../" then
      if line:sub(-1) == "/" then
        entries[#entries + 1] = { name = line:sub(1, -2), type = "directory" }
      else
        entries[#entries + 1] = { name = line, type = "file" }
      end
    end
  end
  pipe:close()
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries, nil
end

local function is_directory(path)
  local uv = get_uv()
  if uv and uv.fs_stat then
    local st = uv.fs_stat(path)
    return st ~= nil and st.type == "directory"
  end
  local f = io.open(path, "r")
  if not f then
    return false
  end
  local _, err = f:read(0)
  f:close()
  return err ~= nil and tostring(err):lower():find("directory") ~= nil
end

-- ============================================================================
-- Tool Implementations
-- ============================================================================

local function tool_read_file(args, ctx, opts, cb)
  if type(args.path) ~= "string" or args.path == "" then
    return cb("Error: 'path' argument is required.", "invalid path")
  end

  local abs_path, perr = M.resolve_path(ctx, args.path, opts)
  if not abs_path then
    return cb("Error: " .. perr, "access denied")
  end

  local lines, rerr, from_buf = read_file_lines(abs_path)
  if not lines then
    return cb("Error: " .. rerr, "read failed")
  end

  local total = #lines
  local max_lines = (opts.tools and opts.tools.max_file_lines) or 250
  local max_bytes = (opts.tools and opts.tools.max_file_bytes) or 20000

  local start_line = math.max(1, math.floor(tonumber(args.start_line) or 1))
  local requested_end = tonumber(args.end_line)
  local end_line = requested_end and math.floor(requested_end) or (start_line + 199)
  end_line = math.min(total, math.min(end_line, start_line + max_lines - 1))

  if total == 0 then
    return cb(string.format("File: %s (empty file)", relpath(abs_path, ctx.root)), "0 lines")
  end

  if start_line > total then
    return cb(
      string.format("File %s has only %d lines (requested start_line=%d).", relpath(abs_path, ctx.root), total, start_line),
      "out of range"
    )
  end

  local out = {
    string.format(
      "File: %s%s (lines %d-%d of %d)",
      relpath(abs_path, ctx.root),
      from_buf and " [buffer]" or "",
      start_line,
      end_line,
      total
    ),
  }

  local byte_count = #out[1]
  local actual_end = start_line - 1
  local truncated_by_bytes = false

  for i = start_line, end_line do
    local formatted = string.format("%4d | %s", i, lines[i] or "")
    if byte_count + #formatted + 1 > max_bytes then
      truncated_by_bytes = true
      break
    end
    out[#out + 1] = formatted
    byte_count = byte_count + #formatted + 1
    actual_end = i
  end

  if actual_end < total then
    out[#out + 1] = string.format(
      "... [%s; showing lines %d-%d of %d. Call read_file with start_line=%d to read more.]",
      truncated_by_bytes and "byte limit reached" or "more lines available",
      start_line,
      actual_end,
      total,
      actual_end + 1
    )
  end

  local shown = math.max(0, actual_end - start_line + 1)
  cb(table.concat(out, "\n"), string.format("%d lines", shown))
end

local function tool_list_files(args, ctx, opts, cb)
  local target = (type(args.path) == "string" and args.path ~= "") and args.path or "."
  local abs_dir, perr = M.resolve_path(ctx, target, opts)
  if not abs_dir then
    return cb("Error: " .. perr, "access denied")
  end

  local max_depth = math.max(1, math.min(8, math.floor(tonumber(args.max_depth) or 3)))
  local max_results = math.max(1, math.min(300, math.floor(tonumber(args.max_results) or (opts.tools and opts.tools.max_list_results) or 120)))
  local pattern = type(args.pattern) == "string" and args.pattern ~= "" and args.pattern or nil
  local has_glob = pattern and (pattern:find("*", 1, true) ~= nil or pattern:find("?", 1, true) ~= nil)
  local pattern_lower = pattern and pattern:lower() or nil
  local ignore_set = build_ignore_set(opts)
  local root = (ctx and ctx.root) or abs_dir

  local results = {}
  local truncated = false

  local function walk(dir, depth)
    if depth > max_depth or truncated then
      return
    end
    local entries, err = scan_dir_entries(dir)
    if not entries then
      if depth == 1 then
        results[#results + 1] = "Error: " .. tostring(err)
      end
      return
    end

    for _, entry in ipairs(entries) do
      if truncated then
        break
      end
      if not ignore_set[entry.name] then
        local full = dir .. "/" .. entry.name
        local rel = relpath(full, root)
        local is_dir = entry.type == "directory"
        local display = is_dir and (rel .. "/") or rel

        local include = true
        if pattern then
          if has_glob then
            include = matches_glob(rel, pattern)
          else
            include = rel:lower():find(pattern_lower, 1, true) ~= nil
          end
        end

        if include then
          results[#results + 1] = display
          if #results >= max_results then
            truncated = true
            break
          end
        end

        if is_dir and depth < max_depth then
          walk(full, depth + 1)
        end
      end
    end
  end

  walk(abs_dir, 1)

  if #results == 0 then
    return cb("No files found matching criteria.", "0 files")
  end

  local output = table.concat(results, "\n")
  if truncated then
    output = output .. string.format("\n... [truncated at %d entries]", max_results)
  end
  cb(truncate_output(output), string.format("%d entries", #results))
end

local function lua_grep_search(abs_target, root, query, is_regex, case_sensitive, glob, max_results, ignore_set)
  local matches = {}
  local truncated = false
  local needle = case_sensitive and query or query:lower()

  local function search_file(file_path)
    if truncated then
      return
    end
    local rel = relpath(file_path, root)
    if glob and not matches_glob(rel, glob) then
      return
    end
    local lines = read_file_lines(file_path)
    if not lines then
      return
    end
    for lnum, line in ipairs(lines) do
      local hay = case_sensitive and line or line:lower()
      local matched
      if is_regex then
        local ok, m = pcall(string.find, hay, needle)
        matched = ok and m ~= nil
      else
        matched = hay:find(needle, 1, true) ~= nil
      end
      if matched then
        local preview = #line > 300 and (line:sub(1, 300) .. "...") or line
        matches[#matches + 1] = string.format("%s:%d: %s", rel, lnum, preview)
        if #matches >= max_results then
          truncated = true
          return
        end
      end
    end
  end

  local function walk(dir, depth)
    if truncated or depth > 12 then
      return
    end
    local entries = scan_dir_entries(dir)
    if not entries then
      return
    end
    for _, entry in ipairs(entries) do
      if truncated then
        break
      end
      if not ignore_set[entry.name] then
        local full = dir .. "/" .. entry.name
        if entry.type == "directory" then
          walk(full, depth + 1)
        elseif entry.type == "file" then
          search_file(full)
        end
      end
    end
  end

  if is_directory(abs_target) then
    walk(abs_target, 1)
  else
    search_file(abs_target)
  end

  return matches, truncated
end

local function tool_grep_search(args, ctx, opts, cb)
  if type(args.query) ~= "string" or args.query == "" then
    return cb("Error: 'query' argument is required.", "invalid query")
  end

  local target = (type(args.path) == "string" and args.path ~= "") and args.path or "."
  local abs_target, perr = M.resolve_path(ctx, target, opts)
  if not abs_target then
    return cb("Error: " .. perr, "access denied")
  end

  local is_regex = args.is_regex == true
  local case_sensitive = args.case_sensitive == true
  local glob = type(args.glob) == "string" and args.glob ~= "" and args.glob or nil
  local max_results = math.max(
    1,
    math.min(200, math.floor(tonumber(args.max_results) or (opts.tools and opts.tools.max_search_results) or 50))
  )
  local root = (ctx and ctx.root) or abs_target

  local can_rg = vim and vim.system and vim.fn and vim.fn.executable("rg") == 1
  if can_rg then
    local cmd = {
      "rg",
      "--no-heading",
      "--with-filename",
      "--line-number",
      "--color",
      "never",
      "--max-columns",
      "300",
      "--max-columns-preview",
    }
    if not is_regex then
      cmd[#cmd + 1] = "--fixed-strings"
    end
    if not case_sensitive then
      cmd[#cmd + 1] = "--ignore-case"
    end
    if glob then
      cmd[#cmd + 1] = "--glob"
      cmd[#cmd + 1] = glob
    end
    for _, dir in ipairs((opts.tools and opts.tools.ignore_dirs) or config.defaults.tools.ignore_dirs) do
      cmd[#cmd + 1] = "--glob"
      cmd[#cmd + 1] = "!**/" .. dir .. "/**"
    end
    cmd[#cmd + 1] = "--"
    cmd[#cmd + 1] = args.query
    cmd[#cmd + 1] = abs_target

    vim.system(cmd, { text = true }, function(res)
      vim.schedule(function()
        if res.code == 1 then
          return cb("No matches found.", "0 matches")
        end
        if res.code ~= 0 then
          local err_msg = (res.stderr or ""):match("^%s*(.-)%s*$")
          return cb("Error running search: " .. (err_msg ~= "" and err_msg or tostring(res.code)), "search error")
        end

        local lines = {}
        local truncated = false
        for line in (res.stdout or ""):gmatch("[^\r\n]+") do
          local path_part, rest = line:match("^([^:]+):(.+)$")
          if path_part and rest then
            lines[#lines + 1] = relpath(path_part, root) .. ":" .. rest
          else
            lines[#lines + 1] = line
          end
          if #lines >= max_results then
            truncated = true
            break
          end
        end

        if #lines == 0 then
          return cb("No matches found.", "0 matches")
        end
        local output = table.concat(lines, "\n")
        if truncated then
          output = output .. string.format("\n... [truncated at %d matches]", max_results)
        end
        cb(truncate_output(output), string.format("%d matches", #lines))
      end)
    end)
    return
  end

  local ignore_set = build_ignore_set(opts)
  local matches, truncated = lua_grep_search(
    abs_target,
    root,
    args.query,
    is_regex,
    case_sensitive,
    glob,
    max_results,
    ignore_set
  )
  if #matches == 0 then
    return cb("No matches found.", "0 matches")
  end
  local output = table.concat(matches, "\n")
  if truncated then
    output = output .. string.format("\n... [truncated at %d matches]", max_results)
  end
  cb(truncate_output(output), string.format("%d matches", #matches))
end

local SEVERITY_NAMES = {
  [1] = "ERROR",
  [2] = "WARN",
  [3] = "INFO",
  [4] = "HINT",
}

local function tool_get_diagnostics(args, ctx, opts, cb)
  if not (vim and vim.diagnostic and vim.diagnostic.get) then
    return cb("Diagnostics API is unavailable in this environment.", "unavailable")
  end

  local root = (ctx and ctx.root) or "."
  local diags
  if args.path == "*" then
    diags = vim.diagnostic.get(nil)
  elseif type(args.path) == "string" and args.path ~= "" then
    local abs_path, perr = M.resolve_path(ctx, args.path, opts)
    if not abs_path then
      return cb("Error: " .. perr, "access denied")
    end
    local bufnr = find_loaded_buffer(abs_path)
    if not bufnr then
      return cb("Buffer is not currently loaded in Neovim, so no live diagnostics are available.", "0 diagnostics")
    end
    diags = vim.diagnostic.get(bufnr)
  else
    local bufnr = ctx and ctx.bufnr
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
      return cb("No active buffer for diagnostics.", "0 diagnostics")
    end
    diags = vim.diagnostic.get(bufnr)
  end

  if not diags or #diags == 0 then
    return cb("No diagnostics found.", "0 diagnostics")
  end

  local out = {}
  local limit = 60
  for i, d in ipairs(diags) do
    if i > limit then
      out[#out + 1] = string.format("... [%d more diagnostics omitted]", #diags - limit)
      break
    end
    local bname = d.bufnr and vim.api.nvim_buf_is_valid(d.bufnr) and vim.api.nvim_buf_get_name(d.bufnr) or ""
    local rpath = bname ~= "" and relpath(bname, root) or "[No Name]"
    local sev = SEVERITY_NAMES[d.severity] or "INFO"
    local src = d.source and (" (" .. d.source .. ")") or ""
    local msg = tostring(d.message or ""):gsub("[\r\n]+", " ")
    out[#out + 1] = string.format("%s:%d:%d [%s]%s %s", rpath, (d.lnum or 0) + 1, (d.col or 0) + 1, sev, src, msg)
  end

  cb(truncate_output(table.concat(out, "\n")), string.format("%d diagnostics", #diags))
end

local function format_lsp_locations(items, root)
  local out = {}
  local seen = {}
  local limit = 25
  for _, item in ipairs(items) do
    local uri = item.uri or item.targetUri
    local range = item.range or item.targetSelectionRange or item.targetRange
    if uri and range and range.start then
      local fname = vim.uri_to_fname(uri)
      local lnum = (range.start.line or 0) + 1
      local key = fname .. ":" .. tostring(lnum)
      if not seen[key] then
        seen[key] = true
        local rpath = relpath(fname, root)
        local snippet = ""
        local lines = read_file_lines(fname)
        if lines and lines[lnum] then
          snippet = "  " .. lines[lnum]:gsub("^%s+", "")
        end
        out[#out + 1] = string.format("%s:%d%s", rpath, lnum, snippet ~= "" and (" |" .. snippet) or "")
        if #out >= limit then
          out[#out + 1] = "... [additional locations truncated]"
          break
        end
      end
    end
  end
  return out
end

local SYMBOL_KINDS = {
  [1] = "File", [2] = "Module", [3] = "Namespace", [4] = "Package", [5] = "Class",
  [6] = "Method", [7] = "Property", [8] = "Field", [9] = "Constructor", [10] = "Enum",
  [11] = "Interface", [12] = "Function", [13] = "Variable", [14] = "Constant",
  [15] = "String", [16] = "Number", [17] = "Boolean", [18] = "Array", [19] = "Object",
  [20] = "Key", [21] = "Null", [22] = "EnumMember", [23] = "Struct", [24] = "Event",
  [25] = "Operator", [26] = "TypeParameter",
}

local function flatten_symbols(symbols, indent, out, limit)
  for _, sym in ipairs(symbols or {}) do
    if #out >= limit then
      return
    end
    local kind = SYMBOL_KINDS[sym.kind] or "Symbol"
    local range = sym.range or (sym.location and sym.location.range)
    local loc = ""
    if range and range.start and range["end"] then
      loc = string.format(" (L%d-L%d)", range.start.line + 1, range["end"].line + 1)
    end
    out[#out + 1] = string.format("%s%s %s%s", string.rep("  ", indent), kind, sym.name or "?", loc)
    if type(sym.children) == "table" and #sym.children > 0 then
      flatten_symbols(sym.children, indent + 1, out, limit)
    end
  end
end

local function extract_hover_text(contents)
  if type(contents) == "string" then
    return contents
  elseif type(contents) == "table" then
    if type(contents.value) == "string" then
      return contents.value
    end
    local parts = {}
    for _, item in ipairs(contents) do
      if type(item) == "string" then
        parts[#parts + 1] = item
      elseif type(item) == "table" and type(item.value) == "string" then
        parts[#parts + 1] = item.value
      end
    end
    return table.concat(parts, "\n")
  end
  return ""
end

local function tool_lsp_query(args, ctx, opts, cb)
  if not (vim and vim.lsp and vim.lsp.get_clients) then
    return cb("LSP is unavailable in this environment; use grep_search or read_file instead.", "no LSP")
  end

  local action = args.action
  local methods = {
    definition = "textDocument/definition",
    references = "textDocument/references",
    hover = "textDocument/hover",
    document_symbols = "textDocument/documentSymbol",
  }
  local method = methods[action]
  if not method then
    return cb("Error: invalid 'action'. Expected one of: definition, references, hover, document_symbols.", "invalid action")
  end

  local bufnr = ctx and ctx.bufnr
  if type(args.path) == "string" and args.path ~= "" then
    local abs_path, perr = M.resolve_path(ctx, args.path, opts)
    if not abs_path then
      return cb("Error: " .. perr, "access denied")
    end
    bufnr = find_loaded_buffer(abs_path)
    if not bufnr then
      return cb(
        "File is not loaded in a Neovim buffer with an LSP client; use grep_search or read_file instead.",
        "not loaded"
      )
    end
  end

  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return cb("No valid Neovim buffer available for LSP query.", "no buffer")
  end

  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  local target_client = nil
  for _, client in ipairs(clients) do
    local supports = false
    if client.supports_method then
      local ok, s = pcall(client.supports_method, client, method, bufnr)
      supports = ok and s
    end
    if supports then
      target_client = client
      break
    end
  end

  if not target_client then
    return cb(
      string.format("No LSP client supporting %s is attached to this buffer; use grep_search or read_file instead.", action),
      "no LSP"
    )
  end

  local params = {
    textDocument = vim.lsp.util.make_text_document_params(bufnr),
  }

  if action ~= "document_symbols" then
    local line = tonumber(args.line)
    if not line then
      return cb("Error: 'line' (1-indexed) is required for action '" .. action .. "'.", "missing line")
    end
    local line0 = math.max(0, math.floor(line) - 1)
    local col0 = math.max(0, math.floor(tonumber(args.col) or 1) - 1)

    if type(args.symbol) == "string" and args.symbol ~= "" then
      local line_text = (vim.api.nvim_buf_get_lines(bufnr, line0, line0 + 1, false)[1]) or ""
      local found = line_text:find(args.symbol, 1, true)
      if found then
        col0 = found - 1
      end
    end

    params.position = { line = line0, character = col0 }
    if action == "references" then
      params.context = { includeDeclaration = true }
    end
  end

  local done = false
  local root = (ctx and ctx.root) or "."
  local timeout_ms = (opts.tools and opts.tools.lsp_timeout_ms) or 3000

  local function finish(text, summary)
    if done then
      return
    end
    done = true
    cb(truncate_output(text), summary)
  end

  vim.defer_fn(function()
    finish("LSP request timed out; use grep_search or read_file instead.", "timeout")
  end, timeout_ms)

  local ok_req = pcall(function()
    target_client:request(method, params, function(err, result)
      vim.schedule(function()
        if err then
          return finish("LSP error: " .. tostring(err.message or err), "LSP error")
        end
        if not result then
          return finish("No LSP results found.", "0 results")
        end

        if action == "hover" then
          local text = extract_hover_text(result.contents)
          if text == "" then
            return finish("No hover documentation found.", "empty")
          end
          return finish(text, "hover info")
        elseif action == "document_symbols" then
          local out = {}
          flatten_symbols(result, 0, out, 100)
          if #out == 0 then
            return finish("No document symbols found.", "0 symbols")
          end
          return finish(table.concat(out, "\n"), string.format("%d symbols", #out))
        else
          local list = vim.islist(result) and result or { result }
          local formatted = format_lsp_locations(list, root)
          if #formatted == 0 then
            return finish("No locations found.", "0 locations")
          end
          return finish(table.concat(formatted, "\n"), string.format("%d locations", #formatted))
        end
      end)
    end, bufnr)
  end)

  if not ok_req then
    finish("Failed to dispatch LSP request; use grep_search or read_file instead.", "LSP error")
  end
end

-- ============================================================================
-- Registry & OpenAI Function Schemas
-- ============================================================================

local REGISTRY = {
  read_file = {
    handler = tool_read_file,
    schema = {
      type = "function",
      ["function"] = {
        name = "read_file",
        description = "Read a range of lines from a file inside the project workspace (includes unsaved Neovim buffer edits). Use this to inspect definitions, implementations, configs, or surrounding code.",
        parameters = {
          type = "object",
          properties = {
            path = {
              type = "string",
              description = "File path relative to project root (or absolute path inside project root).",
            },
            start_line = {
              type = "integer",
              description = "1-indexed start line number (default: 1).",
            },
            end_line = {
              type = "integer",
              description = "1-indexed inclusive end line number (default: start_line + 199).",
            },
          },
          required = { "path" },
        },
      },
    },
  },
  list_files = {
    handler = tool_list_files,
    schema = {
      type = "function",
      ["function"] = {
        name = "list_files",
        description = "List files and directories inside the project workspace to understand repository structure or locate files by name/glob.",
        parameters = {
          type = "object",
          properties = {
            path = {
              type = "string",
              description = "Directory path relative to project root (default: '.').",
            },
            pattern = {
              type = "string",
              description = "Optional substring or glob filter (e.g. '*.lua', 'config').",
            },
            max_depth = {
              type = "integer",
              description = "Maximum directory traversal depth (default: 3, max: 8).",
            },
            max_results = {
              type = "integer",
              description = "Maximum number of entries to return (default: 120).",
            },
          },
        },
      },
    },
  },
  grep_search = {
    handler = tool_grep_search,
    schema = {
      type = "function",
      ["function"] = {
        name = "grep_search",
        description = "Search for text or regex matches across files in the project workspace. Useful for finding symbol definitions, callers, imports, or usages.",
        parameters = {
          type = "object",
          properties = {
            query = {
              type = "string",
              description = "Text or regex pattern to search for.",
            },
            path = {
              type = "string",
              description = "Optional subdirectory or file path relative to project root (default: '.').",
            },
            is_regex = {
              type = "boolean",
              description = "Treat query as a regular expression (default: false, literal search).",
            },
            case_sensitive = {
              type = "boolean",
              description = "Match case sensitively (default: false).",
            },
            glob = {
              type = "string",
              description = "Optional file glob filter (e.g. '*.lua', '*.ts').",
            },
            max_results = {
              type = "integer",
              description = "Maximum matching lines to return (default: 50).",
            },
          },
          required = { "query" },
        },
      },
    },
  },
  get_diagnostics = {
    handler = tool_get_diagnostics,
    schema = {
      type = "function",
      ["function"] = {
        name = "get_diagnostics",
        description = "Get live Neovim LSP/linter diagnostics (errors, warnings) for the current file, a specific loaded file, or '*' for all loaded buffers.",
        parameters = {
          type = "object",
          properties = {
            path = {
              type = "string",
              description = "Optional file path relative to project root, or '*' for all buffers. Defaults to the current buffer.",
            },
          },
        },
      },
    },
  },
  lsp_query = {
    handler = tool_lsp_query,
    schema = {
      type = "function",
      ["function"] = {
        name = "lsp_query",
        description = "Query the active Neovim LSP server for symbol definitions, references, hover type/docs, or document symbol outline.",
        parameters = {
          type = "object",
          properties = {
            action = {
              type = "string",
              enum = { "definition", "references", "hover", "document_symbols" },
              description = "LSP query action to run.",
            },
            path = {
              type = "string",
              description = "Optional file path relative to project root (defaults to the current buffer).",
            },
            line = {
              type = "integer",
              description = "1-indexed line number (required for definition, references, hover).",
            },
            col = {
              type = "integer",
              description = "1-indexed column number (optional if 'symbol' is provided).",
            },
            symbol = {
              type = "string",
              description = "Exact identifier name on 'line' to automatically resolve the column.",
            },
          },
          required = { "action" },
        },
      },
    },
  },
}

local TOOL_ORDER = {
  "read_file",
  "list_files",
  "grep_search",
  "get_diagnostics",
  "lsp_query",
}

function M.get_schemas(opts)
  opts = opts or config.get()
  if not (opts.tools and opts.tools.enabled) then
    return {}
  end
  local enabled_map = opts.tools.enabled_tools or {}
  local schemas = {}
  for _, name in ipairs(TOOL_ORDER) do
    if enabled_map[name] ~= false and REGISTRY[name] then
      schemas[#schemas + 1] = REGISTRY[name].schema
    end
  end
  return schemas
end

function M.format_call_label(name, args)
  args = type(args) == "table" and args or {}
  if name == "read_file" then
    local p = args.path or "?"
    if args.start_line or args.end_line then
      return string.format("read_file(%s:%s-%s)", p, tostring(args.start_line or 1), tostring(args.end_line or ""))
    end
    return string.format("read_file(%s)", p)
  elseif name == "list_files" then
    local p = args.path or "."
    if args.pattern then
      return string.format("list_files(%s, %q)", p, args.pattern)
    end
    return string.format("list_files(%s)", p)
  elseif name == "grep_search" then
    local q = args.query or ""
    if args.path and args.path ~= "." then
      return string.format("grep_search(%q in %s)", q, args.path)
    end
    return string.format("grep_search(%q)", q)
  elseif name == "get_diagnostics" then
    return string.format("get_diagnostics(%s)", args.path or "current")
  elseif name == "lsp_query" then
    local detail = args.action or "?"
    if args.symbol then
      detail = detail .. " " .. args.symbol
    elseif args.line then
      detail = detail .. " L" .. tostring(args.line)
    end
    return string.format("lsp_query(%s)", detail)
  end
  return name .. "()"
end

function M.execute(name, raw_args, ctx, opts, cb)
  opts = opts or config.get()
  local entry = REGISTRY[name]
  if not entry then
    return cb("Error: unknown tool '" .. tostring(name) .. "'", "unknown tool")
  end
  if opts.tools and opts.tools.enabled_tools and opts.tools.enabled_tools[name] == false then
    return cb("Error: tool '" .. tostring(name) .. "' is disabled in configuration.", "disabled")
  end

  local args = {}
  if type(raw_args) == "table" then
    args = raw_args
  elseif type(raw_args) == "string" and raw_args ~= "" then
    local ok, decoded = pcall(vim.json.decode, raw_args)
    if not ok or type(decoded) ~= "table" then
      return cb("Error: failed to parse JSON tool arguments: " .. tostring(raw_args), "bad args")
    end
    args = decoded
  end

  local ok, err = pcall(entry.handler, args, ctx or {}, opts, function(output, summary)
    cb(tostring(output or ""), summary or "ok")
  end)
  if not ok then
    cb("Error executing tool '" .. name .. "': " .. tostring(err), "error")
  end
end

return M
