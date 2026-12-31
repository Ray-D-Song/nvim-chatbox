# nvim-chatbox

A pure-Lua Neovim plugin for asking an AI assistant questions about selected code in a far-right docked sidebar (or optional floating chatbox) — powered by OpenAI-compatible SSE streaming (`/chat/completions` and `/responses`), persistent sessions, and read-only codebase exploration tools.

![nvim-chatbox demo](imgs/demo.png)

## Features

- **100% Pure Lua** — zero third-party Lua plugin dependencies (uses Neovim's built-in API + `curl` for SSE streaming).
- **Select & Ask** — visually select code (`v`, `V`, or `<C-v>`) and press `a` (configurable) to pop up the floating chatbox right away.
- **OpenAI-Compatible SSE Streaming** — supports `/v1/chat/completions` and `/v1/responses` (with automatic fallback when a reasoning model requires `/v1/responses` for tool calls), working with OpenAI, DeepSeek (including `reasoning_content`), OpenRouter, Ollama, vLLM, and compatible gateways.
- **Far-Right Docked Sidebar (or Optional Float)** — pins the chatbox cleanly to the far right (`ui.layout = "sidebar"`, default) with a top Markdown output pane + bottom Prompt input pane, or switch to `ui.layout = "float"` with configurable `position` (`"cursor"`, `"center"`, `"right"`, `"left"`, `"top"`, `"bottom"`, or a custom function).
- **Persistent Sessions & `/sessions` Picker** — conversations stay in a single session across new code selections and are automatically saved to disk (`stdpath("data")/chatbox/sessions/`). Use `/clear` to save & start a fresh session, or `/sessions` (`:ChatboxSessions`) to browse, restore, or delete older sessions.
- **Autonomous Read-Only Codebase Agent** — equips the AI with safe, workspace-sandboxed read-only tools so it can inspect related code before answering:
  - `read_file` — read line ranges from workspace files (including unsaved Neovim buffers).
  - `list_files` — explore directory trees and find files by name or glob.
  - `grep_search` — search symbols/text/regex across the project (uses `rg` when available, with a pure-Lua fallback).
  - `get_diagnostics` — inspect live Neovim LSP/linter diagnostics.
  - `lsp_query` — query attached Neovim LSP servers for definitions, references, hover docs, and document symbols.

## Requirements

- Neovim >= 0.10.0 (recommended; Neovim 0.9 supported via `jobstart` fallback)
- `curl` in `$PATH`
- Optional: `rg` (`ripgrep`) for faster `grep_search`

## Installation

### [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "Ray-D-Song/nvim-chatbox",
  opts = {
    -- Defaults read CHATBOX_API_KEY, CHATBOX_BASE_URL, and CHATBOX_MODEL.
    -- model = "gpt-4o-mini",
    ui = {
      layout = "sidebar", -- "sidebar" (far right) | "float"
      sidebar_width = 0.36,
    },
  },
}
```

## Configuration

```lua
require("chatbox").setup({
  -- OpenAI-compatible API settings
  base_url = nil,       -- CHATBOX_BASE_URL -> "https://api.openai.com/v1"
  api_key = nil,        -- string or function(); CHATBOX_API_KEY
  model = nil,          -- CHATBOX_MODEL -> "gpt-4o-mini"
  api_mode = "auto",    -- "auto" | "chat_completions" | "responses"
  headers = {},         -- Extra HTTP headers (e.g. OpenRouter HTTP-Referer / X-Title)
  extra_body = {},      -- Extra request body fields (e.g. temperature, max_tokens)
  timeout_ms = 120000,
  system_prompt = nil,  -- Optional full system prompt override
  global_prompt = nil,  -- Extra instructions injected into every session (string | string[] | function(ctx); falls back to CHATBOX_GLOBAL_PROMPT)

  -- Visual mode trigger keymap (set to false to disable)
  keymap = "a",

  -- Keymaps inside the floating windows
  keymaps = {
    close = { "q", "<Esc>" },
    submit_insert = "<CR>",   -- Set false to disable Enter submit in Insert mode
    submit_normal = "<CR>",
    submit_alt = "<C-s>",
    newline_insert = "<C-j>",
    cancel = "<C-c>",
    clear = "<C-l>",
    switch_focus = "<Tab>",
    focus_input = { "i", "a", "I", "A", "o" }, -- Output window (Normal): jump to Prompt in Insert mode
    copy_code = "y",          -- Output window (Normal mode)
    scroll_up = { "<C-u>", "<PageUp>" },     -- Scroll output up (Prompt n/i, Output n)
    scroll_down = { "<C-d>", "<PageDown>" }, -- Scroll output down (resumes auto-scroll at bottom)
  },

  -- Read-only agent tools
  tools = {
    enabled = true,
    max_rounds = 8,
    max_file_lines = 250,
    max_file_bytes = 20000,
    max_search_results = 50,
    max_list_results = 120,
    allow_outside_root = false,
    lsp_timeout_ms = 3000,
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
    dir = nil,            -- Defaults to vim.fn.stdpath("data") .. "/chatbox/sessions"
    max_sessions = 50,
  },

  -- UI layout & appearance
  ui = {
    layout = "sidebar",   -- "sidebar" (fixed on far right) | "float"
    sidebar_width = 0.36, -- 0..1 ratio of columns or fixed integer width
    sidebar_min_width = 44,
    sidebar_max_width = 84,
    -- Float-only options (when layout == "float"):
    position = "cursor",  -- "cursor" | "center" | "right" | "left" | "top" | "bottom" | function
    width = 0.55,
    height = 0.60,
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
})
```

### Custom Position Example

```lua
ui = {
  position = function(ctx, editor)
    return {
      row = 2,
      col = editor.columns - 72,
      width = 70,
      height = editor.lines - 4,
    }
  end,
}
```

## Commands & Keymaps

| Trigger / Command | Action |
| --- | --- |
| Visual mode `a` | Open Chatbox with the selected code |
| `:Chatbox [prompt]` | Open Chatbox for the current file (or visual range) |
| `:ChatboxToggle` | Toggle Chatbox while keeping current conversation |
| `:ChatboxClear` | Save current session and start a fresh one |
| `:ChatboxSessions` | Open session picker to restore or delete saved sessions |
| `:ChatboxStop` | Cancel active generation |
| `<CR>` / `<C-s>` | Send prompt (use `<C-j>` for newline in Insert mode) |
| `/sessions` (in Prompt) | Browse and restore persisted sessions |
| `/clear` (in Prompt) / `<C-l>` (Normal) | Save current session and start a new one |
| `<C-u>` / `<C-d>` / `<PageUp>` / `<PageDown>` | Scroll output up/down from either pane (pauses auto-scroll while reading above, resumes at bottom) |
| `<Tab>` (Normal) | Switch focus between output and prompt windows |
| `i` (Output Normal) | Jump directly into the Prompt box in Insert mode |
| `y` (Output Normal) | Copy fenced code block under cursor (or latest block) |
| `<C-c>` | Stop streaming / agent tool loop |
| `q` / `<Esc>` (Normal) | Close Chatbox |

## Highlight Groups

All groups default to standard Neovim links so light and dark themes work out of the box:

- `ChatboxNormal` -> `NormalFloat`
- `ChatboxBorder` -> `FloatBorder`
- `ChatboxTitle` -> `FloatTitle`
- `ChatboxFooter` -> `Comment`
- `ChatboxSelection` -> `Visual`
- `ChatboxPlaceholder` -> `Comment`

## License

MIT
