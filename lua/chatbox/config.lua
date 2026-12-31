local M = {}

M.defaults = {
  -- OpenAI-compatible API settings
  base_url = nil, -- Falls back to CHATBOX_BASE_URL -> https://api.openai.com/v1
  api_key = nil, -- String or function(); falls back to CHATBOX_API_KEY
  model = nil, -- Falls back to CHATBOX_MODEL -> gpt-4o-mini
  api_mode = "auto", -- "auto" | "chat_completions" | "responses"
  headers = {}, -- Extra HTTP headers table, e.g. { ["HTTP-Referer"] = "..." }
  extra_body = {}, -- Extra JSON fields merged into the request payload
  timeout_ms = 120000,
  system_prompt = nil, -- Optional full system prompt override
  global_prompt = nil, -- Optional extra instructions injected into every session (string | string[] | function(ctx); falls back to CHATBOX_GLOBAL_PROMPT)

  -- Trigger keymap in visual mode (set to false or nil to disable)
  keymap = "a",

  -- Keymaps inside the floating chatbox windows
  keymaps = {
    close = { "q", "<Esc>" },
    submit_insert = "<CR>", -- Set to false to disable submitting with Enter in Insert mode
    submit_normal = "<CR>",
    submit_alt = "<C-s>", -- Submit in both Insert and Normal modes
    newline_insert = "<C-j>", -- Insert a literal newline in Insert mode
    cancel = "<C-c>", -- Stop current generation / tool loop
    clear = "<C-l>", -- Clear conversation history
    switch_focus = "<Tab>", -- Switch focus between output and input windows
    focus_input = { "i", "a", "I", "A", "o" }, -- Output window (Normal): jump to Prompt in Insert mode
    copy_code = "y", -- Copy fenced code block in output window (Normal mode)
    scroll_up = { "<C-u>", "<PageUp>" }, -- Scroll output pane up (works in Prompt n/i and Output n)
    scroll_down = { "<C-d>", "<PageDown>" }, -- Scroll output pane down (resumes auto-scroll at bottom)
  },

  -- Read-only agent tools for autonomous codebase exploration
  tools = {
    enabled = true,
    max_rounds = 8,
    max_file_lines = 250,
    max_file_bytes = 20000,
    max_search_results = 50,
    max_list_results = 120,
    allow_outside_root = false,
    lsp_timeout_ms = 3000,
    ignore_dirs = {
      ".git",
      "node_modules",
      "dist",
      "build",
      "target",
      ".next",
      ".nuxt",
      ".cache",
      "__pycache__",
      ".venv",
      "venv",
      ".idea",
      ".vscode",
    },
    enabled_tools = {
      read_file = true,
      list_files = true,
      grep_search = true,
      get_diagnostics = true,
      lsp_query = true,
    },
  },

  -- Session persistence
  storage = {
    enabled = true,
    dir = nil, -- Defaults to vim.fn.stdpath("data") .. "/chatbox/sessions"
    max_sessions = 50,
  },

  -- UI appearance and layout
  ui = {
    -- "sidebar" (docked on far right) | "float" (floating windows)
    layout = "sidebar",
    sidebar_width = 0.36, -- 0..1 ratio of editor columns, or fixed integer columns
    sidebar_min_width = 44,
    sidebar_max_width = 84,
    -- Float-only options (used when ui.layout == "float"):
    -- "cursor" | "center" | "right" | "left" | "top" | "bottom" | function(ctx, editor) -> { row, col, width, height }
    position = "cursor",
    width = 0.55, -- 0..1 ratio of editor columns, or fixed integer columns
    height = 0.60, -- 0..1 ratio of editor lines, or fixed integer total rows
    min_width = 50,
    max_width = 110,
    min_height = 14,
    max_height = 42,
    input_height = 4,
    border = "rounded",
    zindex = 60,
    start_insert = true,
    show_reasoning = true,
    show_tool_calls = true,
    show_context_preview = true,
    context_preview_lines = 8,
  },
}

local VALID_POSITIONS = {
  cursor = true,
  center = true,
  right = true,
  left = true,
  top = true,
  bottom = true,
}

local function deep_copy(tbl)
  if type(tbl) ~= "table" then
    return tbl
  end
  local copy = {}
  for k, v in pairs(tbl) do
    copy[k] = deep_copy(v)
  end
  return copy
end

local function is_list(t)
  if type(t) ~= "table" then
    return false
  end
  local count = 0
  for k, _ in pairs(t) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
  end
  return count == #t and count > 0
end

local function deep_merge(base, override)
  if type(override) ~= "table" then
    return override
  end
  if type(base) ~= "table" or is_list(override) then
    return deep_copy(override)
  end
  local result = deep_copy(base)
  for k, v in pairs(override) do
    if type(v) == "table" and type(result[k]) == "table" and not is_list(v) and not is_list(result[k]) then
      result[k] = deep_merge(result[k], v)
    else
      result[k] = deep_copy(v)
    end
  end
  return result
end

M.options = deep_copy(M.defaults)

local function env_get(name)
  if vim and vim.env and vim.env[name] and vim.env[name] ~= "" then
    return vim.env[name]
  end
  local v = os.getenv(name)
  if v and v ~= "" then
    return v
  end
  return nil
end

function M.setup(opts)
  M.options = deep_merge(M.defaults, opts or {})

  local layout = M.options.ui.layout
  if layout ~= "sidebar" and layout ~= "float" then
    M.options.ui.layout = "sidebar"
  end

  local pos = M.options.ui.position
  if type(pos) ~= "function" and not VALID_POSITIONS[pos] then
    M.options.ui.position = "cursor"
  end

  return M.options
end

function M.get()
  return M.options
end

function M.resolve_api_key(opts)
  local cfg = opts or M.options
  local key = cfg.api_key
  if type(key) == "function" then
    local ok, resolved = pcall(key)
    if ok and type(resolved) == "string" and resolved ~= "" then
      return resolved
    end
    return nil
  end
  if type(key) == "string" and key ~= "" then
    return key
  end
  return env_get("CHATBOX_API_KEY")
end

function M.resolve_base_url(opts)
  local cfg = opts or M.options
  local url = cfg.base_url
  if type(url) == "function" then
    local ok, resolved = pcall(url)
    url = ok and resolved or nil
  end
  if type(url) ~= "string" or url == "" then
    url = env_get("CHATBOX_BASE_URL") or "https://api.openai.com/v1"
  end
  return (url:gsub("/+$", ""))
end

function M.resolve_endpoint(opts)
  local base = M.resolve_base_url(opts)
  if base:match("/chat/completions$") then
    return base
  end
  if base:match("/responses$") then
    return (base:gsub("/responses$", "/chat/completions"))
  end
  return base .. "/chat/completions"
end

function M.resolve_responses_endpoint(opts)
  local base = M.resolve_base_url(opts)
  if base:match("/responses$") then
    return base
  end
  if base:match("/chat/completions$") then
    return (base:gsub("/chat/completions$", "/responses"))
  end
  return base .. "/responses"
end

function M.resolve_model(opts)
  local cfg = opts or M.options
  local model = cfg.model
  if type(model) == "function" then
    local ok, resolved = pcall(model)
    model = ok and resolved or nil
  end
  if type(model) == "string" and model ~= "" then
    return model
  end
  return env_get("CHATBOX_MODEL") or "gpt-4o-mini"
end

function M.resolve_global_prompt(opts, ctx)
  local cfg = opts or M.options
  local gp = cfg.global_prompt
  if type(gp) == "function" then
    local ok, resolved = pcall(gp, ctx)
    gp = ok and resolved or nil
  end
  if type(gp) == "table" then
    local parts = {}
    for _, item in ipairs(gp) do
      if type(item) == "string" then
        local trimmed = item:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
          parts[#parts + 1] = trimmed
        end
      end
    end
    if #parts > 0 then
      return table.concat(parts, "\n")
    end
    return nil
  end
  if type(gp) == "string" then
    local trimmed = gp:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      return trimmed
    end
  end
  local from_env = env_get("CHATBOX_GLOBAL_PROMPT")
  if type(from_env) == "string" then
    local trimmed = from_env:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
      return trimmed
    end
  end
  return nil
end

return M
