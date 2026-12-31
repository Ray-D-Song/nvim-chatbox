# nvim-chatbox

A pure-Lua Neovim plugin for asking an AI assistant questions about selected code in a floating chatbox — powered by OpenAI-compatible SSE streaming (`/chat/completions` and `/responses`) and read-only codebase exploration tools.

![nvim-chatbox demo](imgs/demo.png)

## Features

- **100% Pure Lua** — zero third-party Lua plugin dependencies (uses Neovim's built-in API + `curl` for SSE streaming).
- **Select & Ask** — visually select code (`v`, `V`, or `<C-v>`) and press `a` (configurable) to pop up the floating chatbox right away.
- **OpenAI-Compatible SSE Streaming** — supports `/v1/chat/completions` and `/v1/responses` (with automatic fallback when a reasoning model requires `/v1/responses` for tool calls), working with OpenAI, DeepSeek (including `reasoning_content`), OpenRouter, Ollama, vLLM, and compatible gateways.
- **Dual-Pane Floating UI & Persistent Session** — top Markdown output pane with live streaming + bottom input pane for multi-turn follow-ups. Selecting new code keeps your existing session and attaches the new snippet to the next question until you run `/clear`.
- **Configurable Positioning** — `"cursor"` (near selected code), `"center"`, `"right"`, `"left"`, `"top"`, `"bottom"`, or a custom layout function.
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
      position = "cursor", -- "cursor" | "center" | "right" | "left" | "top" | "bottom" | function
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
  system_prompt = nil,  -- Optional custom system prompt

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

  -- Floating UI
  ui = {
    position = "cursor", -- "cursor" | "center" | "right" | "left" | "top" | "bottom" | function
    width = 0.55,
    height = 0.60,
    min_width = 50,
    max_width = 110,
    min_height = 14,
    max_height = 42,
    input_height = 3,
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
| `:ChatboxClear` | Clear conversation history |
| `:ChatboxStop` | Cancel active generation |
| `<CR>` / `<C-s>` | Send prompt (use `<C-j>` for newline in Insert mode) |
| `<C-u>` / `<C-d>` / `<PageUp>` / `<PageDown>` | Scroll output up/down from either pane (pauses auto-scroll while reading above, resumes at bottom) |
| `<Tab>` (Normal) | Switch focus between output and prompt windows |
| `y` (Output Normal) | Copy fenced code block under cursor (or latest block) |
| `<C-c>` | Stop streaming / agent tool loop |
| `/clear` (in Prompt) / `<C-l>` (Normal) | Clear conversation session and start fresh |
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
