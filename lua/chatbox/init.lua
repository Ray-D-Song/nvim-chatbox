local agent = require("chatbox.agent")
local config = require("chatbox.config")
local context = require("chatbox.context")
local ui = require("chatbox.ui")

local M = {}

local state = {
  initialized = false,
  ui = nil,
  session = nil,
  mapped_lhs = nil,
}

local function ensure_ui()
  if not state.ui then
    state.ui = ui.new({
      on_restore_session = function(record)
        local opts = config.get()
        if state.session and #state.session.turns > 0 then
          state.session:save()
        end
        state.session = agent.restore_session(record, opts)
        state.ui:open(state.session, opts)
        vim.notify("Chatbox: restored session \"" .. tostring(state.session.title or state.session.id) .. "\"", vim.log.levels.INFO)
      end,
    })
  end
  return state.ui
end

local function bind_buffer_visual_keymap(bufnr, lhs)
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if vim.bo[bufnr].buftype == "nofile" or vim.bo[bufnr].buftype == "terminal" then
    return
  end
  pcall(vim.keymap.set, "x", lhs, function()
    M.open_visual()
  end, {
    buffer = bufnr,
    silent = true,
    nowait = true,
    desc = "Ask AI about selection (Chatbox)",
  })
end

local function register_visual_keymap(opts)
  if state.mapped_lhs then
    pcall(vim.keymap.del, "x", state.mapped_lhs)
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.keymap.del, "x", state.mapped_lhs, { buffer = buf })
      end
    end
    state.mapped_lhs = nil
  end

  local group = vim.api.nvim_create_augroup("ChatboxKeymap", { clear = true })
  if type(opts.keymap) == "string" and opts.keymap ~= "" then
    local lhs = opts.keymap
    vim.keymap.set("x", lhs, function()
      M.open_visual()
    end, {
      silent = true,
      nowait = true,
      desc = "Ask AI about selection (Chatbox)",
    })
    -- Buffer-local <nowait> ensures instant trigger even when global prefixes (like Neovim's `an`/`a%`) exist.
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      bind_buffer_visual_keymap(buf, lhs)
    end
    vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
      group = group,
      callback = function(ev)
        bind_buffer_visual_keymap(ev.buf, lhs)
      end,
    })
    state.mapped_lhs = lhs
  end
end

function M.setup(opts)
  local merged = config.setup(opts)
  ui.setup_highlights()

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("ChatboxHighlights", { clear = true }),
    callback = function()
      ui.setup_highlights()
    end,
  })

  register_visual_keymap(merged)
  state.initialized = true
  return merged
end

local function ensure_session(ctx, opts)
  if state.session then
    state.session.opts = opts
    state.session:update_context(ctx)
  else
    state.session = agent.new_session(ctx, opts)
  end
  return state.session
end

--- Capture the active visual selection and attach it to the chatbox (adds to sidebar context when in sidebar mode).
function M.open_visual()
  local opts = config.get()
  local ctx = context.capture_visual()
  local view = ensure_ui()
  local was_sidebar = view:is_open() and view._layout_mode == "sidebar"
  local session = ensure_session(ctx, opts)
  view:open(session, opts)
  if was_sidebar and ctx.has_selection then
    vim.notify(
      string.format("Chatbox: attached %s (L%d-L%d)", ctx.relpath or "[No Name]", ctx.start_line or 1, ctx.end_line or 1),
      vim.log.levels.INFO
    )
  end
end

--- Open chatbox for the current buffer (normal mode) or with an optional initial prompt.
function M.open(open_opts)
  open_opts = open_opts or {}
  local opts = config.get()
  local ctx = open_opts.ctx or context.capture_buffer()
  local session = ensure_session(ctx, opts)
  local view = ensure_ui()
  view:open(session, opts)

  if type(open_opts.prompt) == "string" and open_opts.prompt ~= "" then
    vim.cmd("stopinsert")
    session:ask(open_opts.prompt, {
      on_update = function()
        view:render()
      end,
      on_done = function()
        view:render()
      end,
      on_error = function()
        view:render()
      end,
    })
  end
end

--- Toggle the chatbox floating windows, preserving the previous conversation if one exists.
function M.toggle()
  local view = ensure_ui()
  if view:is_open() then
    view:close()
    return
  end
  local opts = config.get()
  if not state.session then
    local ctx = context.capture_buffer()
    state.session = agent.new_session(ctx, opts)
  end
  view:open(state.session, opts)
end

function M.close()
  if state.ui then
    state.ui:close()
  end
end

function M.clear()
  if state.ui then
    state.ui:clear()
  elseif state.session then
    state.session:clear()
  end
end

function M.cancel()
  if state.ui then
    state.ui:cancel()
  elseif state.session then
    state.session:cancel()
  end
end

function M.sessions()
  local view = ensure_ui()
  view.opts = config.get()
  view:open_session_picker()
end

function M.ask(prompt)
  if type(prompt) ~= "string" or prompt:match("^%s*$") then
    return
  end
  local view = ensure_ui()
  if not state.session or not view:is_open() then
    M.open({ prompt = prompt })
    return
  end
  state.session:ask(prompt, {
    on_update = function()
      view:render()
    end,
    on_done = function()
      view:render()
    end,
    on_error = function()
      view:render()
    end,
  })
end

return M
