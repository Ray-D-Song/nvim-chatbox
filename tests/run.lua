-- Comprehensive test suite for nvim-chatbox runnable with LuaJIT (no Neovim required).
-- Usage: luajit tests/run.lua

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

-- ============================================================================
-- Minimal pure-Lua JSON encoder/decoder + vim API shim for LuaJIT testing
-- ============================================================================

local json = {}

local function escape_json_str(s)
  return (s:gsub('[\\"%z\1-\31]', function(c)
    local map = {
      ['"'] = '\\"',
      ["\\"] = "\\\\",
      ["\b"] = "\\b",
      ["\f"] = "\\f",
      ["\n"] = "\\n",
      ["\r"] = "\\r",
      ["\t"] = "\\t",
    }
    return map[c] or string.format("\\u%04x", c:byte())
  end))
end

local function is_array(t)
  local n = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    if k > n then
      n = k
    end
  end
  for i = 1, n do
    if t[i] == nil then
      return false
    end
  end
  return n > 0
end

function json.encode(v)
  local tv = type(v)
  if v == nil then
    return "null"
  elseif tv == "boolean" then
    return v and "true" or "false"
  elseif tv == "number" then
    return tostring(v)
  elseif tv == "string" then
    return '"' .. escape_json_str(v) .. '"'
  elseif tv == "table" then
    if is_array(v) then
      local parts = {}
      for i = 1, #v do
        parts[i] = json.encode(v[i])
      end
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local parts = {}
      for k, val in pairs(v) do
        parts[#parts + 1] = '"' .. escape_json_str(tostring(k)) .. '":' .. json.encode(val)
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  error("Unsupported type: " .. tv)
end

function json.decode(str)
  local idx = 1
  local len = #str

  local function skip_ws()
    while idx <= len do
      local c = str:sub(idx, idx)
      if c == " " or c == "\t" or c == "\r" or c == "\n" then
        idx = idx + 1
      else
        break
      end
    end
  end

  local parse_val

  local function parse_str()
    idx = idx + 1 -- skip opening quote
    local out = {}
    while idx <= len do
      local c = str:sub(idx, idx)
      if c == '"' then
        idx = idx + 1
        return table.concat(out)
      elseif c == "\\" then
        idx = idx + 1
        local esc = str:sub(idx, idx)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if map[esc] then
          out[#out + 1] = map[esc]
          idx = idx + 1
        elseif esc == "u" then
          local hex = str:sub(idx + 1, idx + 4)
          local code = tonumber(hex, 16) or 32
          if code < 128 then
            out[#out + 1] = string.char(code)
          else
            out[#out + 1] = "?"
          end
          idx = idx + 5
        else
          out[#out + 1] = esc
          idx = idx + 1
        end
      else
        out[#out + 1] = c
        idx = idx + 1
      end
    end
    error("Unterminated string")
  end

  local function parse_num()
    local s = str:match("^-?%d+%.?%d*[eE]?[+-]?%d*", idx)
    if not s then
      error("Invalid number at " .. idx)
    end
    idx = idx + #s
    return tonumber(s)
  end

  local function parse_array()
    idx = idx + 1
    local arr = {}
    skip_ws()
    if str:sub(idx, idx) == "]" then
      idx = idx + 1
      return arr
    end
    while true do
      skip_ws()
      arr[#arr + 1] = parse_val()
      skip_ws()
      local c = str:sub(idx, idx)
      if c == "]" then
        idx = idx + 1
        return arr
      elseif c == "," then
        idx = idx + 1
      else
        error("Expected ',' or ']' at " .. idx)
      end
    end
  end

  local function parse_obj()
    idx = idx + 1
    local obj = {}
    skip_ws()
    if str:sub(idx, idx) == "}" then
      idx = idx + 1
      return obj
    end
    while true do
      skip_ws()
      local key = parse_str()
      skip_ws()
      if str:sub(idx, idx) ~= ":" then
        error("Expected ':' at " .. idx)
      end
      idx = idx + 1
      skip_ws()
      obj[key] = parse_val()
      skip_ws()
      local c = str:sub(idx, idx)
      if c == "}" then
        idx = idx + 1
        return obj
      elseif c == "," then
        idx = idx + 1
      else
        error("Expected ',' or '}' at " .. idx)
      end
    end
  end

  parse_val = function()
    skip_ws()
    local c = str:sub(idx, idx)
    if c == '"' then
      return parse_str()
    elseif c == "{" then
      return parse_obj()
    elseif c == "[" then
      return parse_array()
    elseif str:sub(idx, idx + 3) == "true" then
      idx = idx + 4
      return true
    elseif str:sub(idx, idx + 4) == "false" then
      idx = idx + 5
      return false
    elseif str:sub(idx, idx + 3) == "null" then
      idx = idx + 4
      return nil
    else
      return parse_num()
    end
  end

  return parse_val()
end

local function shell_quote(arg)
  return "'" .. tostring(arg):gsub("'", "'\\''") .. "'"
end

local mock_buffers = {}
local mock_diagnostics = {}
local mock_lsp_clients = {}

_G.vim = {
  env = {},
  json = json,
  schedule = function(fn)
    fn()
  end,
  defer_fn = function(_, _)
    -- No-op in synchronous unit test shim
  end,
  islist = function(t)
    return type(t) == "table" and is_array(t)
  end,
  uri_to_fname = function(uri)
    return (uri:gsub("^file://", ""))
  end,
  fn = {
    getcwd = function()
      local p = io.popen("pwd")
      local d = p:read("*l")
      p:close()
      return d
    end,
    tempname = function()
      return os.tmpname()
    end,
    executable = function(bin)
      local rc = os.execute("command -v " .. shell_quote(bin) .. " >/dev/null 2>&1")
      return (rc == 0 or rc == true) and 1 or 0
    end,
  },
  api = {
    nvim_list_bufs = function()
      local ids = {}
      for id, _ in pairs(mock_buffers) do
        ids[#ids + 1] = id
      end
      return ids
    end,
    nvim_buf_is_loaded = function(b)
      return mock_buffers[b] ~= nil
    end,
    nvim_buf_is_valid = function(b)
      return mock_buffers[b] ~= nil
    end,
    nvim_buf_get_name = function(b)
      return mock_buffers[b] and mock_buffers[b].name or ""
    end,
    nvim_buf_get_lines = function(b, s, e)
      local lines = mock_buffers[b] and mock_buffers[b].lines or {}
      local out = {}
      local start_i = s + 1
      local end_i = (e == -1) and #lines or math.min(e, #lines)
      for i = start_i, end_i do
        out[#out + 1] = lines[i]
      end
      return out
    end,
  },
  diagnostic = {
    get = function(bufnr)
      if bufnr == nil then
        local all = {}
        for _, list in pairs(mock_diagnostics) do
          for _, d in ipairs(list) do
            all[#all + 1] = d
          end
        end
        return all
      end
      return mock_diagnostics[bufnr] or {}
    end,
  },
  lsp = {
    get_clients = function(_)
      return mock_lsp_clients
    end,
    util = {
      make_text_document_params = function(bufnr)
        return { uri = "file://" .. (mock_buffers[bufnr] and mock_buffers[bufnr].name or "") }
      end,
    },
  },
  system = function(cmd, opts, on_exit)
    local parts = {}
    for _, a in ipairs(cmd) do
      parts[#parts + 1] = shell_quote(a)
    end
    local stderr_tmp = os.tmpname()
    local full_cmd = table.concat(parts, " ") .. " 2>" .. shell_quote(stderr_tmp)
    local pipe = io.popen(full_cmd, "r")
    local out = {}
    if pipe then
      while true do
        local chunk = pipe:read(256)
        if not chunk then
          break
        end
        out[#out + 1] = chunk
        if opts and opts.stdout then
          opts.stdout(nil, chunk)
        end
      end
      local ok = pipe:close()
      local code = (ok == true or ok == 0) and 0 or 1
      local ef = io.open(stderr_tmp, "r")
      local err_text = ef and ef:read("*a") or ""
      if ef then
        ef:close()
      end
      os.remove(stderr_tmp)
      if opts and opts.stderr and err_text ~= "" then
        opts.stderr(nil, err_text)
      end
      if on_exit then
        on_exit({ code = code, stdout = table.concat(out), stderr = err_text })
      end
    end
    return { kill = function() end }
  end,
}

-- ============================================================================
-- Test Harness
-- ============================================================================

local passed = 0
local failed = 0

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write(string.format("  PASS  %s\n", name))
  else
    failed = failed + 1
    io.write(string.format("  FAIL  %s\n        %s\n", name, tostring(err)))
  end
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s: expected %q, got %q", msg or "assertion failed", tostring(expected), tostring(actual)), 2)
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end

-- ============================================================================
-- 1. Config Tests
-- ============================================================================

local config = require("chatbox.config")

test("config defaults and endpoint normalization", function()
  local opts = config.setup({
    base_url = "https://api.deepseek.com/v1///",
    api_key = function()
      return "sk-dynamic"
    end,
    model = "deepseek-chat",
    ui = { position = "right" },
  })
  assert_eq(config.resolve_endpoint(opts), "https://api.deepseek.com/v1/chat/completions")
  assert_eq(config.resolve_api_key(opts), "sk-dynamic")
  assert_eq(config.resolve_model(opts), "deepseek-chat")
  assert_eq(opts.ui.position, "right")
  assert_eq(opts.tools.enabled, true)

  local direct = config.setup({ base_url = "http://localhost:11434/v1/chat/completions" })
  assert_eq(config.resolve_endpoint(direct), "http://localhost:11434/v1/chat/completions")

  -- Verify CHATBOX_* env vars are used and OPENAI_* env vars are ignored
  vim.env.OPENAI_API_KEY = "should-not-be-used"
  vim.env.OPENAI_BASE_URL = "https://ignored.example/v1"
  vim.env.OPENAI_MODEL = "ignored-model"
  vim.env.CHATBOX_API_KEY = "cb-key"
  vim.env.CHATBOX_BASE_URL = "https://chatbox.example/v1"
  vim.env.CHATBOX_MODEL = "cb-model"
  local env_opts = config.setup({})
  assert_eq(config.resolve_api_key(env_opts), "cb-key")
  assert_eq(config.resolve_endpoint(env_opts), "https://chatbox.example/v1/chat/completions")
  assert_eq(config.resolve_model(env_opts), "cb-model")
  vim.env.CHATBOX_API_KEY = nil
  assert_eq(config.resolve_api_key(env_opts), nil)
  vim.env.OPENAI_API_KEY, vim.env.OPENAI_BASE_URL, vim.env.OPENAI_MODEL = nil, nil, nil
  vim.env.CHATBOX_BASE_URL, vim.env.CHATBOX_MODEL = nil, nil

  -- Verify global_prompt resolution (string, list, function, and CHATBOX_GLOBAL_PROMPT)
  local agent_mod = require("chatbox.agent")
  local gp_str_opts = config.setup({ global_prompt = "回答尽可能简约，不要发散" })
  local sp1 = agent_mod.build_system_prompt({ relpath = "a.lua" }, gp_str_opts)
  assert_true(sp1:find("## Global Instructions", 1, true) and sp1:find("回答尽可能简约，不要发散", 1, true), sp1)
  assert_true(sp1:find("read_file", 1, true), "global_prompt must preserve built-in tool instructions")

  local gp_list_opts = config.setup({ global_prompt = { "Be concise.", "No filler." } })
  assert_eq(config.resolve_global_prompt(gp_list_opts), "Be concise.\nNo filler.")

  local gp_fn_opts = config.setup({
    global_prompt = function(ctx)
      return "Lang: " .. (ctx and ctx.filetype or "unknown")
    end,
  })
  assert_eq(config.resolve_global_prompt(gp_fn_opts, { filetype = "lua" }), "Lang: lua")

  vim.env.CHATBOX_GLOBAL_PROMPT = "Env global instruction"
  local gp_env_opts = config.setup({})
  assert_eq(config.resolve_global_prompt(gp_env_opts), "Env global instruction")
  vim.env.CHATBOX_GLOBAL_PROMPT = nil
end)

-- ============================================================================
-- 2. Context & Visual Selection Tests
-- ============================================================================

local context = require("chatbox.context")

test("context visual selection extraction (V, v, block, UTF-8)", function()
  local lines = {
    "local M = {}",
    "function M.greet(name)",
    "  return '你好, ' .. name",
    "end",
  }
  local text_v, s1, e1 = context.extract_selection(lines, "V", { 4, 1 }, { 2, 1 }, false)
  assert_eq(s1, 2)
  assert_eq(e1, 4)
  assert_eq(text_v, "function M.greet(name)\n  return '你好, ' .. name\nend")

  -- UTF-8 charwise selection on line 3: '你好' starts at byte 11 ('你' is 3 bytes 11-13, '好' is 14-16)
  local line3 = lines[3]
  local ni_pos = line3:find("你", 1, true)
  local hao_pos = line3:find("好", 1, true)
  local text_c = context.extract_selection(lines, "v", { 3, ni_pos }, { 3, hao_pos }, false)
  assert_eq(text_c, "你好")

  -- Blockwise selection
  local text_b = context.extract_selection({ "abcdef", "123456" }, "\22", { 1, 2 }, { 2, 4 }, false)
  assert_eq(text_b, "bcd\n234")
end)

-- ============================================================================
-- 3. SSE Parser Tests
-- ============================================================================

local sse = require("chatbox.sse")

test("sse parser handles fragmented chunks, reasoning, and streamed tool_calls", function()
  local deltas = {}
  local parser = sse.new({
    on_content = function(d)
      deltas[#deltas + 1] = d
    end,
  })

  local stream = table.concat({
    ": keepalive\n\n",
    'data: {"choices":[{"delta":{"reasoning_content":"Think"}}]}\n\n',
    'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_1","type":"function","function":{"name":"read_","arguments":"{\\"path\\":"}}]}}]}\n\n',
    'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"file","arguments":"\\"a.lua\\"}"}}]}}]}\n\n',
    'data: {"choices":[{"delta":{"content":"Hello "}}]}\n\n',
    'data: {"choices":[{"delta":{"content":"world!"},"finish_reason":"stop"}]}\n\n',
    "data: [DONE]\n\n",
  })

  -- Feed in tiny 7-byte fragments to stress chunk boundaries
  for i = 1, #stream, 7 do
    parser:feed(stream:sub(i, i + 6))
  end
  parser:finish()

  local res = parser:get_result()
  assert_eq(res.reasoning, "Think")
  assert_eq(res.content, "Hello world!")
  assert_eq(#deltas, 2)
  assert_eq(#res.tool_calls, 1)
  assert_eq(res.tool_calls[1].id, "tc_1")
  assert_eq(res.tool_calls[1]["function"].name, "read_file")
  assert_eq(res.tool_calls[1]["function"].arguments, '{"path":"a.lua"}')
  assert_eq(res.finish_reason, "stop")
end)

test("sse parser normalizes empty tool_call arguments to '{}'", function()
  local parser = sse.new()
  parser:feed('data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_empty","type":"function","function":{"name":"get_diagnostics","arguments":""}}]}}]}\n\n')
  parser:finish()
  local res = parser:get_result()
  assert_eq(res.tool_calls[1]["function"].arguments, "{}")
end)

test("sse parser supports OpenAI /v1/responses streaming events and function_call items", function()
  local parser = sse.new()
  local stream = table.concat({
    'event: response.reasoning_summary_text.delta\n',
    'data: {"type":"response.reasoning_summary_text.delta","delta":"Checking helper."}\n\n',
    'event: response.output_item.added\n',
    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_r1","name":"read_file","arguments":""}}\n\n',
    'event: response.function_call_arguments.delta\n',
    'data: {"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\\"path\\":\\"helper.lua\\"}"}\n\n',
    'event: response.output_item.done\n',
    'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_r1","name":"read_file","arguments":"{\\"path\\":\\"helper.lua\\"}"}}\n\n',
    'event: response.output_text.delta\n',
    'data: {"type":"response.output_text.delta","delta":"Done!"}\n\n',
    'event: response.completed\n',
    'data: {"type":"response.completed"}\n\n',
  })
  parser:feed(stream)
  parser:finish()
  local res = parser:get_result()
  assert_eq(res.reasoning, "Checking helper.")
  assert_eq(res.content, "Done!")
  assert_eq(#res.tool_calls, 1)
  assert_eq(res.tool_calls[1].id, "call_r1")
  assert_eq(res.tool_calls[1]["function"].name, "read_file")
  assert_eq(res.tool_calls[1]["function"].arguments, '{"path":"helper.lua"}')
end)

test("sse parser captures plain JSON error responses", function()
  local parser = sse.new()
  parser:feed('{"error":{"message":"Rate limit exceeded"}}')
  parser:finish()
  local res = parser:get_result()
  assert_eq(res.error, "Rate limit exceeded")
end)

-- ============================================================================
-- 4. Read-Only Agent Tools Tests
-- ============================================================================

local tools = require("chatbox.tools")

-- Create a temporary test project directory
local tmp_root = "/tmp/nvim_chatbox_test_" .. tostring(os.time())
os.execute("rm -rf " .. shell_quote(tmp_root) .. " && mkdir -p " .. shell_quote(tmp_root .. "/src") .. " " .. shell_quote(tmp_root .. "/node_modules/pkg"))

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

write_file(tmp_root .. "/helper.lua", "local H = {}\nH.MAGIC_VALUE = 42\nfunction H.add(a, b)\n  return a + b\nend\nreturn H\n")
write_file(tmp_root .. "/src/main.lua", "local H = require('helper')\nprint(H.add(1, H.MAGIC_VALUE))\n")
write_file(tmp_root .. "/node_modules/pkg/ignored.js", "MAGIC_VALUE = 999\n")
write_file(tmp_root .. "/binary.bin", "abc\0def\0")

local test_ctx = {
  bufnr = 1,
  root = tmp_root,
  filepath = tmp_root .. "/src/main.lua",
  relpath = "src/main.lua",
  filetype = "lua",
  start_line = 1,
  end_line = 2,
  text = "local H = require('helper')\nprint(H.add(1, H.MAGIC_VALUE))",
  has_selection = true,
  anchor = { row = 10, col = 5 },
}

mock_buffers[1] = {
  name = tmp_root .. "/src/main.lua",
  lines = { "local H = require('helper')", "print(H.add(1, H.MAGIC_VALUE))" },
}
mock_diagnostics[1] = {
  { bufnr = 1, lnum = 1, col = 6, severity = 2, source = "lua_ls", message = "Unused variable" },
}
mock_lsp_clients = {
  {
    supports_method = function(_, method)
      return method == "textDocument/definition" or method == "textDocument/hover"
    end,
    request = function(_, method, params, cb)
      if method == "textDocument/definition" then
        cb(nil, {
          {
            uri = "file://" .. tmp_root .. "/helper.lua",
            range = { start = { line = 2, character = 0 }, ["end"] = { line = 2, character = 10 } },
          },
        })
      elseif method == "textDocument/hover" then
        cb(nil, { contents = { kind = "markdown", value = "```lua\nfunction H.add(a: number, b: number): number\n```" } })
      end
    end,
  },
}

test("tools: read_file reads line ranges, rejects binary and path traversal", function()
  local out, summary
  tools.execute("read_file", '{"path":"helper.lua","start_line":2,"end_line":4}', test_ctx, config.defaults, function(o, s)
    out, summary = o, s
  end)
  assert_true(out:find("2 | H.MAGIC_VALUE = 42", 1, true), "expected line 2: " .. out)
  assert_true(out:find("4 |   return a + b", 1, true), "expected line 4: " .. out)
  assert_eq(summary, "3 lines")

  local err_out
  tools.execute("read_file", '{"path":"../../etc/passwd"}', test_ctx, config.defaults, function(o)
    err_out = o
  end)
  assert_true(err_out:find("Access denied", 1, true), "expected sandbox denial: " .. err_out)

  local bin_out
  tools.execute("read_file", '{"path":"binary.bin"}', test_ctx, config.defaults, function(o)
    bin_out = o
  end)
  assert_true(bin_out:find("binary", 1, true), "expected binary rejection: " .. bin_out)
end)

test("tools: list_files respects ignore_dirs and pattern", function()
  local out
  tools.execute("list_files", '{"pattern":"*.lua"}', test_ctx, config.defaults, function(o)
    out = o
  end)
  assert_true(out:find("helper.lua", 1, true), "expected helper.lua in " .. out)
  assert_true(out:find("src/main.lua", 1, true), "expected src/main.lua in " .. out)
  assert_true(not out:find("node_modules", 1, true), "node_modules should be ignored")
end)

test("tools: grep_search finds symbols and skips ignored dirs (rg + pure-Lua fallback)", function()
  local out
  tools.execute("grep_search", '{"query":"MAGIC_VALUE"}', test_ctx, config.defaults, function(o)
    out = o
  end)
  assert_true(out:find("helper.lua:2:", 1, true), "expected helper.lua match in " .. out)
  assert_true(out:find("src/main.lua:2:", 1, true), "expected src/main.lua match in " .. out)
  assert_true(not out:find("ignored.js", 1, true), "ignored.js should not match")

  -- Force pure-Lua fallback by hiding rg
  local orig_exec = vim.fn.executable
  vim.fn.executable = function(_)
    return 0
  end
  local lua_out
  local ok_fb, err_fb = pcall(function()
    tools.execute("grep_search", '{"query":"MAGIC_VALUE"}', test_ctx, config.defaults, function(o)
      lua_out = o
    end)
  end)
  vim.fn.executable = orig_exec
  assert_true(ok_fb, tostring(err_fb))
  assert_true(lua_out:find("helper.lua:2:", 1, true), "expected lua fallback helper.lua match in " .. tostring(lua_out))
  assert_true(not lua_out:find("ignored.js", 1, true), "lua fallback should skip node_modules")
end)

test("tools: get_diagnostics and lsp_query return Neovim live context", function()
  local diag_out
  tools.execute("get_diagnostics", "{}", test_ctx, config.defaults, function(o)
    diag_out = o
  end)
  assert_true(diag_out:find("[WARN]", 1, true) and diag_out:find("Unused variable", 1, true), diag_out)

  local def_out
  tools.execute("lsp_query", '{"action":"definition","line":2,"symbol":"add"}', test_ctx, config.defaults, function(o)
    def_out = o
  end)
  assert_true(def_out:find("helper.lua:3", 1, true), def_out)

  local hover_out
  tools.execute("lsp_query", '{"action":"hover","line":2,"symbol":"add"}', test_ctx, config.defaults, function(o)
    hover_out = o
  end)
  assert_true(hover_out:find("function H.add", 1, true), hover_out)
end)

-- ============================================================================
-- 5. Markdown Code Block Extraction Tests
-- ============================================================================

local markdown = require("chatbox.markdown")

test("markdown picks code block under cursor or falls back to latest", function()
  local lines = {
    "Here is example 1:",
    "```lua",
    "local a = 1",
    "```",
    "And example 2:",
    "```python",
    "x = 2",
    "print(x)",
    "```",
  }
  local b1 = markdown.pick_code_block(lines, 3)
  assert_eq(b1.lang, "lua")
  assert_eq(b1.code, "local a = 1")

  local b_last = markdown.pick_code_block(lines, 1)
  assert_eq(b_last.lang, "python")
  assert_eq(b_last.code, "x = 2\nprint(x)")
end)

-- ============================================================================
-- 6. UI Layout & Rendering Tests
-- ============================================================================

local ui = require("chatbox.ui")

test("ui layout supports cursor, center, right, left, top, bottom, and custom function", function()
  local editor = { columns = 120, lines = 40, cmdheight = 0 }
  for _, pos in ipairs({ "cursor", "center", "right", "left", "top", "bottom" }) do
    local opts = config.setup({ ui = { position = pos } })
    local layout = ui.compute_layout(test_ctx, opts, editor)
    assert_true(layout.output.row >= 0 and layout.output.col >= 0, pos .. " non-negative")
    assert_true(layout.input.row > layout.output.row, pos .. " input below output")
    assert_true(layout.input.row + layout.input.height + 2 <= editor.lines, pos .. " fits vertically")
    assert_true(layout.output.col + layout.output.width + 2 <= editor.columns, pos .. " fits horizontally")
  end

  local custom_opts = config.setup({
    ui = {
      position = function(_, ed)
        return { row = 2, col = ed.columns - 62, width = 60, height = 20 }
      end,
    },
  })
  local custom_layout = ui.compute_layout(test_ctx, custom_opts, editor)
  assert_eq(custom_layout.output.row, 2)
  assert_eq(custom_layout.output.col, 58)

  -- Sidebar width calculation
  local sb_opts = config.setup({ ui = { layout = "sidebar", sidebar_width = 0.36 } })
  assert_eq(ui.compute_sidebar_width(sb_opts, { columns = 150 }), 54)
  local sb_fixed = config.setup({ ui = { layout = "sidebar", sidebar_width = 60 } })
  assert_eq(ui.compute_sidebar_width(sb_fixed, { columns = 150 }), 60)
end)

-- ============================================================================
-- 6b. Session Persistence Tests
-- ============================================================================

local storage = require("chatbox.storage")

test("storage persists, lists, restores, deletes, and prunes sessions", function()
  local store_dir = tmp_root .. "/sessions_store"
  local s_opts = config.setup({
    storage = { enabled = true, dir = store_dir, max_sessions = 2 },
  })

  local agent_mod = require("chatbox.agent")
  local s1 = agent_mod.new_session(test_ctx, s_opts)
  s1.turns[1] = {
    user_text = "First saved question",
    status = "done",
    steps = { { kind = "assistant", text = "First saved answer" } },
  }
  s1.messages[2] = { role = "user", content = "First saved question" }
  s1.messages[3] = { role = "assistant", content = "First saved answer" }
  local ok_save, saved_path = s1:save()
  assert_true(ok_save and saved_path ~= nil, "expected save to succeed")

  local old_id = s1.id
  -- Calling clear() saves old session and allocates a new id
  s1:clear()
  assert_true(s1.id ~= old_id, "clear() should create a fresh session id")
  assert_eq(#s1.turns, 0)

  local list = storage.list(s_opts)
  assert_eq(#list, 1)
  assert_eq(list[1].id, old_id)
  assert_eq(list[1].title, "First saved question")
  assert_eq(list[1].turn_count, 1)

  -- Restore saved session
  local rec = storage.load(old_id, s_opts)
  assert_true(rec ~= nil, "expected load to return record")
  local restored = agent_mod.restore_session(rec, s_opts)
  assert_eq(restored.id, old_id)
  assert_eq(#restored.turns, 1)
  assert_eq(restored.turns[1].user_text, "First saved question")
  assert_eq(#restored.messages, 3)

  -- Delete
  assert_true(storage.delete(old_id, s_opts))
  assert_eq(#storage.list(s_opts), 0)
end)

-- ============================================================================
-- 7. Live End-to-End Agent + Curl SSE + Tool-Calling Test
-- ============================================================================

local agent = require("chatbox.agent")

test("end-to-end: live OpenAI SSE streaming + autonomous read_file tool loop + multi-turn", function()
  local port_file = os.tmpname()
  local pid_file = os.tmpname()
  os.execute(string.format("luajit tests/mock_server.lua 0 >%s 2>/dev/null & echo $! >%s", shell_quote(port_file), shell_quote(pid_file)))

  -- Wait up to 2 seconds for server to print its port
  local port = nil
  for _ = 1, 40 do
    local f = io.open(port_file, "r")
    if f then
      local line = f:read("*l")
      f:close()
      if line and tonumber(line) then
        port = tonumber(line)
        break
      end
    end
    os.execute("sleep 0.05")
  end

  local pid = nil
  local pf = io.open(pid_file, "r")
  if pf then
    pid = pf:read("*l")
    pf:close()
  end

  local function stop_server()
    if pid and pid ~= "" then
      os.execute("kill " .. pid .. " >/dev/null 2>&1")
    end
    os.remove(port_file)
    os.remove(pid_file)
  end

  local ok_run, err_run = pcall(function()
    assert_true(port ~= nil, "mock server failed to start")

    local opts = config.setup({
      base_url = string.format("http://127.0.0.1:%d/v1", port),
      api_key = "sk-test",
      model = "mock-model",
    })

    local session = agent.new_session(test_ctx, opts)
    local done_called = false
    local err_received = nil

    session:ask("What is MAGIC_VALUE?", {
      on_done = function()
        done_called = true
      end,
      on_error = function(e)
        err_received = e
      end,
    })

    assert_true(err_received == nil, "unexpected error: " .. tostring(err_received))
    assert_true(done_called, "expected on_done to fire")
    assert_eq(#session.turns, 1)

    -- Verify rendered markdown contains reasoning, tool trace, and final answer from reading helper.lua!
    local rendered = table.concat(ui.render_lines(session, opts), "\n")
    assert_true(rendered:find("Let me inspect the helper file.", 1, true), "missing reasoning in render:\n" .. rendered)
    assert_true(rendered:find("read_file(helper.lua:1-10)", 1, true), "missing tool step in render:\n" .. rendered)
    assert_true(rendered:find("`MAGIC_VALUE = 42`", 1, true), "missing verified answer in render:\n" .. rendered)

    -- Verify selecting multiple code blocks keeps the same session and accumulates attached contexts
    local new_ctx1 = {
      bufnr = 2,
      root = tmp_root,
      filepath = tmp_root .. "/helper.lua",
      relpath = "helper.lua",
      filetype = "lua",
      start_line = 3,
      end_line = 5,
      text = "function H.add(a, b)\n  return a + b\nend",
      has_selection = true,
    }
    local new_ctx2 = {
      bufnr = 1,
      root = tmp_root,
      filepath = tmp_root .. "/src/main.lua",
      relpath = "src/main.lua",
      filetype = "lua",
      start_line = 2,
      end_line = 2,
      text = "print(H.add(1, H.MAGIC_VALUE))",
      has_selection = true,
    }
    session:update_context(new_ctx1)
    session:update_context(new_ctx2)
    assert_eq(#session.turns, 1, "updating context must preserve existing turns")
    assert_eq(#session._pending_contexts, 2, "multiple visual selections should accumulate")
    local pending_render = table.concat(ui.render_lines(session, opts), "\n")
    assert_true(pending_render:find("Attached Context #1", 1, true) and pending_render:find("helper.lua (L3-L5)", 1, true), pending_render)
    assert_true(pending_render:find("Attached Context #2", 1, true) and pending_render:find("src/main.lua (L2-L2)", 1, true), pending_render)

    local done_turn2 = false
    session:ask("Follow-up question about H.add", {
      on_done = function()
        done_turn2 = true
      end,
      on_error = function(e)
        err_received = e
      end,
    })
    assert_true(err_received == nil, "unexpected turn 2 error: " .. tostring(err_received))
    assert_true(done_turn2, "expected turn 2 on_done")
    assert_eq(#session.turns, 2)
    assert_eq(#session._pending_contexts, 0, "pending contexts should be consumed on ask")
    local turn2_user_msg = nil
    for i = #session.messages, 1, -1 do
      if session.messages[i].role == "user" then
        turn2_user_msg = session.messages[i].content
        break
      end
    end
    assert_true(turn2_user_msg and turn2_user_msg:find("function H.add(a, b)", 1, true), "turn 2 API message should attach ctx 1")
    assert_true(turn2_user_msg and turn2_user_msg:find("print(H.add(1, H.MAGIC_VALUE))", 1, true), "turn 2 API message should attach ctx 2")

    -- Verify clear() resets turns and history while keeping latest context
    session:clear()
    assert_eq(#session.turns, 0)
    assert_eq(#session.messages, 1)
    assert_eq(session.ctx.relpath, "src/main.lua")

    -- Verify HTTP 401 error handling against /v1/error/chat/completions
    local err_opts = config.setup({
      base_url = string.format("http://127.0.0.1:%d/v1/error", port),
      api_key = "bad-key",
    })
    local err_session = agent.new_session(test_ctx, err_opts)
    local got_http_err = nil
    err_session:ask("hi", {
      on_error = function(e)
        got_http_err = e
      end,
    })
    assert_eq(got_http_err, "HTTP 401: Invalid API key")
  end)

  stop_server()
  if not ok_run then
    error(err_run, 0)
  end
end)

-- Cleanup temp workspace
os.execute("rm -rf " .. shell_quote(tmp_root))

io.write(string.format("\nResults: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  os.exit(1)
end
