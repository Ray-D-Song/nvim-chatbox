local config = require("chatbox.config")
local markdown = require("chatbox.markdown")
local storage = require("chatbox.storage")

local M = {}

local NS_SELECTION = nil
local NS_PLACEHOLDER = nil

local function ensure_namespaces()
  if not NS_SELECTION and vim and vim.api and vim.api.nvim_create_namespace then
    NS_SELECTION = vim.api.nvim_create_namespace("chatbox_selection")
    NS_PLACEHOLDER = vim.api.nvim_create_namespace("chatbox_placeholder")
  end
end

function M.setup_highlights()
  if not (vim and vim.api and vim.api.nvim_set_hl) then
    return
  end
  vim.api.nvim_set_hl(0, "ChatboxNormal", { default = true, link = "NormalFloat" })
  vim.api.nvim_set_hl(0, "ChatboxBorder", { default = true, link = "FloatBorder" })
  vim.api.nvim_set_hl(0, "ChatboxBar", { default = true, link = "StatusLine" })
  vim.api.nvim_set_hl(0, "ChatboxTitle", { default = true, link = "FloatTitle" })
  vim.api.nvim_set_hl(0, "ChatboxFooter", { default = true, link = "Comment" })
  vim.api.nvim_set_hl(0, "ChatboxSelection", { default = true, link = "Visual" })
  vim.api.nvim_set_hl(0, "ChatboxPlaceholder", { default = true, link = "Comment" })
end

local function clamp(val, lo, hi)
  if hi < lo then
    return lo
  end
  if val < lo then
    return lo
  end
  if val > hi then
    return hi
  end
  return val
end

local function resolve_size(spec, total, min_v, max_v)
  local raw
  if type(spec) == "number" and spec > 0 and spec <= 1 then
    raw = math.floor(total * spec)
  elseif type(spec) == "number" and spec > 1 then
    raw = math.floor(spec)
  else
    raw = math.floor(total * 0.55)
  end
  return clamp(raw, min_v, math.min(max_v, total))
end

--- Pure width calculator for the far-right docked sidebar layout.
function M.compute_sidebar_width(opts, editor)
  opts = opts or config.get()
  local ui = opts.ui or config.defaults.ui
  editor = editor or { columns = vim.o.columns }
  local cols = math.max(30, editor.columns or 120)
  local max_allowed = math.max(24, math.min(ui.sidebar_max_width or 84, math.floor(cols * 0.65)))
  local min_allowed = math.min(ui.sidebar_min_width or 44, max_allowed)
  return resolve_size(ui.sidebar_width or 0.36, cols, min_allowed, max_allowed)
end

--- Pure layout geometry calculator for the dual-pane floating chatbox.
--- Returns `{ output = { row, col, width, height }, input = { row, col, width, height } }`.
function M.compute_layout(ctx, opts, editor)
  opts = opts or config.get()
  local ui = opts.ui or config.defaults.ui
  editor = editor or {
    columns = vim.o.columns,
    lines = vim.o.lines,
    cmdheight = vim.o.cmdheight,
  }

  local cols = math.max(20, editor.columns or 80)
  local avail_lines = math.max(12, (editor.lines or 24) - (editor.cmdheight or 0) - 1)
  local has_border = ui.border ~= "none" and ui.border ~= false
  local border_w = has_border and 2 or 0
  local border_h = has_border and 2 or 0
  local gap = has_border and 0 or 1

  local width = resolve_size(ui.width, cols - 4, math.min(ui.min_width or 50, cols - 4), ui.max_width or 110)
  local total_h = resolve_size(
    ui.height,
    avail_lines - 2,
    math.min(ui.min_height or 14, avail_lines - 2),
    ui.max_height or 42
  )

  local in_h = clamp(ui.input_height or 3, 1, math.max(1, math.floor(total_h / 3)))
  local min_outer = in_h + 2 * border_h + gap + 4
  if total_h < min_outer then
    total_h = math.min(avail_lines, min_outer)
  end

  local out_h = math.max(4, total_h - in_h - 2 * border_h - gap)
  local outer_h = out_h + in_h + 2 * border_h + gap
  local inner_w = math.max(20, width - border_w)
  local outer_w = inner_w + border_w

  local row, col
  local pos = ui.position or "cursor"

  if type(pos) == "function" then
    local ok, custom = pcall(pos, ctx, {
      columns = cols,
      lines = avail_lines,
      width = outer_w,
      height = outer_h,
    })
    if ok and type(custom) == "table" then
      if type(custom.width) == "number" then
        inner_w = clamp(math.floor(custom.width) - border_w, 20, cols - border_w)
        outer_w = inner_w + border_w
      end
      if type(custom.height) == "number" then
        local ch = clamp(math.floor(custom.height), min_outer, avail_lines)
        out_h = math.max(4, ch - in_h - 2 * border_h - gap)
        outer_h = out_h + in_h + 2 * border_h + gap
      end
      row = custom.row
      col = custom.col
    end
  end

  if row == nil or col == nil then
    if pos == "center" then
      row = math.floor((avail_lines - outer_h) / 2)
      col = math.floor((cols - outer_w) / 2)
    elseif pos == "right" then
      row = math.floor((avail_lines - outer_h) / 2)
      col = cols - outer_w - 2
    elseif pos == "left" then
      row = math.floor((avail_lines - outer_h) / 2)
      col = 2
    elseif pos == "top" then
      row = 1
      col = math.floor((cols - outer_w) / 2)
    elseif pos == "bottom" then
      row = avail_lines - outer_h - 1
      col = math.floor((cols - outer_w) / 2)
    else
      -- "cursor": open near the selected code / cursor, flipping above if below overflows.
      local anchor = ctx and ctx.anchor
      if anchor and anchor.row then
        local below_row = anchor.row
        local space_below = avail_lines - below_row
        local space_above = anchor.row - 1
        if space_below >= outer_h then
          row = below_row
        elseif space_above >= outer_h then
          row = anchor.row - outer_h - 1
        elseif space_below >= space_above then
          row = avail_lines - outer_h
        else
          row = 1
        end
        col = math.max(1, (anchor.col or 2) - 1)
      else
        row = math.floor((avail_lines - outer_h) / 2)
        col = math.floor((cols - outer_w) / 2)
      end
    end
  end

  row = clamp(math.floor(row), 0, math.max(0, avail_lines - outer_h))
  col = clamp(math.floor(col), 0, math.max(0, cols - outer_w))

  return {
    output = {
      row = row,
      col = col,
      width = inner_w,
      height = out_h,
    },
    input = {
      row = row + out_h + border_h + gap,
      col = col,
      width = inner_w,
      height = in_h,
    },
  }
end

local function append_split_lines(target, text, prefix)
  prefix = prefix or ""
  local normalized = (text or ""):gsub("\r\n", "\n")
  local pos = 1
  local len = #normalized
  if len == 0 then
    return
  end
  while pos <= len do
    local nl = normalized:find("\n", pos, true)
    if nl then
      target[#target + 1] = prefix .. normalized:sub(pos, nl - 1)
      pos = nl + 1
    else
      target[#target + 1] = prefix .. normalized:sub(pos)
      break
    end
  end
end

local function append_context_block(lines, ctx, label, ui)
  if not ctx then
    return
  end
  local loc = ctx.relpath or "[No Name]"
  if ctx.has_selection then
    loc = string.format("%s (L%d-L%d)", loc, ctx.start_line or 1, ctx.end_line or 1)
  elseif ctx.start_line then
    loc = string.format("%s (L%d)", loc, ctx.start_line)
  end
  lines[#lines + 1] = "> **" .. label .. ":** `" .. loc .. "`"

  if ui.show_context_preview and ctx.has_selection and ctx.text and ctx.text ~= "" then
    local preview_limit = ui.context_preview_lines or 8
    local code_lines = {}
    append_split_lines(code_lines, ctx.text)
    lines[#lines + 1] = ""
    lines[#lines + 1] = "```" .. (ctx.filetype or "")
    local shown = math.min(#code_lines, preview_limit)
    for i = 1, shown do
      lines[#lines + 1] = code_lines[i]
    end
    if #code_lines > shown then
      lines[#lines + 1] = string.format("... (%d more lines)", #code_lines - shown)
    end
    lines[#lines + 1] = "```"
  end
end

--- Render a session into Markdown lines for the top output buffer.
function M.render_lines(session, opts)
  opts = opts or config.get()
  local ui = opts.ui or config.defaults.ui
  local lines = {}
  local turns = (session and session.turns) or {}
  local ctx = session and session.ctx

  if #turns == 0 then
    local pending = (session and session._pending_contexts) or {}
    if #pending > 0 then
      for i, pctx in ipairs(pending) do
        if i > 1 then
          lines[#lines + 1] = ""
        end
        local label = #pending > 1 and ("Context #" .. i) or "Context"
        append_context_block(lines, pctx, label, ui)
      end
    else
      append_context_block(lines, ctx, "Context", ui)
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "_Ask a question below. `<CR>` send · `/sessions` restore history · `/clear` new session · `<C-u>/<C-d>` scroll._"
    return lines
  end

  local first_has_ctx = (turns[1].contexts and #turns[1].contexts > 0) or turns[1].context ~= nil
  if ctx and not first_has_ctx then
    local initial_ctx = session._initial_ctx or ctx
    append_context_block(lines, initial_ctx, "Context", ui)
  end

  for _, turn in ipairs(turns) do
    lines[#lines + 1] = ""
    lines[#lines + 1] = "---"
    lines[#lines + 1] = ""
    local t_ctxs = turn.contexts
    if type(t_ctxs) == "table" and #t_ctxs > 0 then
      for i, tctx in ipairs(t_ctxs) do
        local label = #t_ctxs > 1 and ("Context #" .. i) or "Context"
        append_context_block(lines, tctx, label, ui)
        lines[#lines + 1] = ""
      end
    elseif turn.context then
      append_context_block(lines, turn.context, "Context", ui)
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "### You"
    lines[#lines + 1] = ""
    append_split_lines(lines, turn.user_text)

    lines[#lines + 1] = ""
    lines[#lines + 1] = "### Assistant"
    lines[#lines + 1] = ""

    local has_step_output = false
    for _, step in ipairs(turn.steps or {}) do
      if step.kind == "tool" and ui.show_tool_calls ~= false then
        has_step_output = true
        local icon = step.status == "running" and "…" or (step.status == "error" and "✗" or "✓")
        local suffix = (step.summary and step.summary ~= "") and (" — " .. step.summary) or ""
        lines[#lines + 1] = string.format("> %s `%s`%s", icon, step.label or step.name or "tool", suffix)
        lines[#lines + 1] = ""
      elseif step.kind == "reasoning" and ui.show_reasoning ~= false and step.text and step.text ~= "" then
        has_step_output = true
        lines[#lines + 1] = "> *Thinking:*"
        append_split_lines(lines, step.text, "> ")
        lines[#lines + 1] = ""
      elseif step.kind == "assistant" and step.text and step.text ~= "" then
        has_step_output = true
        append_split_lines(lines, step.text)
        lines[#lines + 1] = ""
      end
    end

    if not has_step_output and turn.status == "streaming" then
      lines[#lines + 1] = "_Thinking..._"
      lines[#lines + 1] = ""
    end

    if turn.error and turn.error ~= "" then
      lines[#lines + 1] = "> **Error:** " .. tostring(turn.error)
      lines[#lines + 1] = ""
    elseif turn.status == "cancelled" then
      lines[#lines + 1] = "> *Generation stopped.*"
      lines[#lines + 1] = ""
    end
  end

  local pending = (session and session._pending_contexts) or {}
  if #pending > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "---"
    lines[#lines + 1] = ""
    for i, pctx in ipairs(pending) do
      if i > 1 then
        lines[#lines + 1] = ""
      end
      local label = #pending > 1 and ("Attached Context #" .. i) or "Attached Context"
      append_context_block(lines, pctx, label, ui)
    end
  end

  -- Trim trailing empty lines for cleaner viewport bottom
  while #lines > 1 and lines[#lines] == "" do
    table.remove(lines)
  end

  return lines
end

--- Create a stateful UI controller (supports docked right sidebar and floating layouts).
function M.new(callbacks)
  callbacks = callbacks or {}
  ensure_namespaces()
  M.setup_highlights()

  local self = {
    out_buf = nil,
    in_buf = nil,
    out_win = nil,
    in_win = nil,
    session = nil,
    opts = config.get(),
    on_restore_session = callbacks.on_restore_session,
    _layout_mode = nil,
    _prev_win = nil,
    _closing = false,
    _augroup = nil,
    _highlighted_buf = nil,
    _auto_scroll = true,
    _rendering = false,
  }

  local function is_valid_win(win)
    return win ~= nil and vim.api.nvim_win_is_valid(win)
  end

  local function is_valid_buf(buf)
    return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
  end

  local function clear_selection_highlight()
    if self._highlighted_buf and is_valid_buf(self._highlighted_buf) and NS_SELECTION then
      pcall(vim.api.nvim_buf_clear_namespace, self._highlighted_buf, NS_SELECTION, 0, -1)
    end
    self._highlighted_buf = nil
  end

  local function apply_selection_highlight(ctx)
    clear_selection_highlight()
    if not (ctx and ctx.has_selection and ctx.bufnr and is_valid_buf(ctx.bufnr) and NS_SELECTION) then
      return
    end
    local s = math.max(0, (ctx.start_line or 1) - 1)
    local e = math.max(s, (ctx.end_line or 1) - 1)
    local line_count = vim.api.nvim_buf_line_count(ctx.bufnr)
    e = math.min(e, math.max(0, line_count - 1))
    for l = s, e do
      pcall(vim.api.nvim_buf_set_extmark, ctx.bufnr, NS_SELECTION, l, 0, {
        line_hl_group = "ChatboxSelection",
        priority = 200,
      })
    end
    self._highlighted_buf = ctx.bufnr
  end

  local function update_placeholder()
    if not (is_valid_buf(self.in_buf) and NS_PLACEHOLDER) then
      return
    end
    vim.api.nvim_buf_clear_namespace(self.in_buf, NS_PLACEHOLDER, 0, -1)
    local lines = vim.api.nvim_buf_get_lines(self.in_buf, 0, -1, false)
    local empty = (#lines == 0) or (#lines == 1 and lines[1] == "")
    if empty then
      pcall(vim.api.nvim_buf_set_extmark, self.in_buf, NS_PLACEHOLDER, 0, 0, {
        virt_text = { { "Ask a question about this code...", "ChatboxPlaceholder" } },
        virt_text_pos = "overlay",
        hl_mode = "combine",
      })
    end
  end

  local function build_title()
    local ctx = self.session and self.session.ctx
    local model = config.resolve_model(self.opts)
    local loc = ""
    if ctx and ctx.relpath then
      local short = ctx.relpath:match("[^/]+$") or ctx.relpath
      if ctx.has_selection then
        loc = string.format(" · %s:%d-%d", short, ctx.start_line or 1, ctx.end_line or 1)
      else
        loc = " · " .. short
      end
    end
    local status = (self.session and self.session.status_text) or "ready"
    local badge = ""
    if self.session and self.session:is_busy() then
      badge = self._auto_scroll and (" ● " .. status) or (" ● " .. status .. " (scroll paused)")
    end
    return string.format(" Chatbox%s · %s%s ", loc, model, badge)
  end

  local function build_footer(width)
    local full = " <CR> Send · <C-j> Newline · <C-c> Stop · y Copy · <Tab> Switch · q Close "
    if not width or width >= #full then
      return full
    end
    local medium = " <CR> Send · <C-c> Stop · y Copy · <Tab> Switch · q Close "
    if width >= #medium then
      return medium
    end
    local compact = " <CR> Send · <Tab> Switch · q Close "
    if width >= #compact then
      return compact
    end
    return " <CR> Send · q Close "
  end

  local function escape_statusline(str)
    return (tostring(str or ""):gsub("%%", "%%%%"))
  end

  local function update_titles()
    if not is_valid_win(self.out_win) then
      return
    end
    local win_w = vim.api.nvim_win_get_width(self.out_win)
    if self._layout_mode == "sidebar" then
      local title = escape_statusline(build_title())
      local right_hint = win_w >= 54 and " <C-u>/<C-d> Scroll · y Copy · q Close " or " q Close "
      vim.wo[self.out_win].winbar = "%#ChatboxTitle#" .. title .. "%=%#ChatboxFooter#" .. right_hint
      if is_valid_win(self.in_win) then
        local in_hint = win_w >= 52 and " <CR> Send · /sessions · /clear " or " <CR> Send · /clear "
        vim.wo[self.in_win].winbar = "%#ChatboxTitle# Prompt %=%#ChatboxFooter#" .. in_hint
      end
      return
    end

    local ui = self.opts.ui or config.defaults.ui
    if ui.border == "none" or ui.border == false then
      return
    end
    local cfg = {
      title = build_title(),
      title_pos = "left",
    }
    if vim.fn.has("nvim-0.10") == 1 then
      cfg.footer = build_footer(win_w)
      cfg.footer_pos = "right"
    end
    pcall(vim.api.nvim_win_set_config, self.out_win, cfg)
  end

  function self:is_open()
    return is_valid_win(self.out_win) or is_valid_win(self.in_win)
  end

  local function sync_auto_scroll()
    if self._rendering or not (is_valid_win(self.out_win) and is_valid_buf(self.out_buf)) then
      return
    end
    local total = vim.api.nvim_buf_line_count(self.out_buf)
    local at_bottom = vim.api.nvim_win_call(self.out_win, function()
      local last_vis = vim.fn.line("w$")
      local cur_line = vim.api.nvim_win_get_cursor(self.out_win)[1]
      return last_vis >= total and cur_line >= math.max(1, total - 1)
    end)
    if self._auto_scroll ~= at_bottom then
      self._auto_scroll = at_bottom
      update_titles()
    end
  end

  function self:scroll_output(direction)
    if not (is_valid_win(self.out_win) and is_valid_buf(self.out_buf)) then
      return
    end
    local win_h = vim.api.nvim_win_get_height(self.out_win)
    local step
    if direction == "up" then
      step = -math.max(3, math.floor(win_h / 2))
    elseif direction == "down" then
      step = math.max(3, math.floor(win_h / 2))
    else
      step = tonumber(direction) or 0
    end
    if step == 0 then
      return
    end

    self._rendering = true
    local total = vim.api.nvim_buf_line_count(self.out_buf)
    local reached_bottom = false
    pcall(vim.api.nvim_win_call, self.out_win, function()
      local count = math.abs(math.floor(step))
      if step < 0 then
        -- Scroll viewport up by `count` screen lines (respects wrapped Markdown lines).
        vim.cmd("silent! normal! " .. count .. "\25")
        reached_bottom = false
      else
        -- Scroll viewport down by `count` screen lines.
        vim.cmd("silent! normal! " .. count .. "\5")
        local last_vis = vim.fn.line("w$")
        if last_vis >= total then
          pcall(vim.api.nvim_win_set_cursor, self.out_win, { math.max(1, total), 0 })
          reached_bottom = true
        end
      end
    end)
    self._rendering = false

    self._auto_scroll = reached_bottom
    update_titles()
  end

  function self:render()
    if not (is_valid_buf(self.out_buf) and self.session) then
      return
    end

    local saved_view = nil
    if not self._auto_scroll and is_valid_win(self.out_win) then
      local ok_v, v = pcall(vim.api.nvim_win_call, self.out_win, vim.fn.winsaveview)
      if ok_v and type(v) == "table" then
        saved_view = v
      end
    end

    self._rendering = true
    local lines = M.render_lines(self.session, self.opts)
    vim.bo[self.out_buf].modifiable = true
    vim.api.nvim_buf_set_lines(self.out_buf, 0, -1, false, lines)
    vim.bo[self.out_buf].modifiable = false

    if is_valid_win(self.out_win) then
      if self._auto_scroll then
        local target_line = math.max(1, #lines)
        pcall(vim.api.nvim_win_set_cursor, self.out_win, { target_line, 0 })
        pcall(vim.api.nvim_win_call, self.out_win, function()
          vim.cmd("silent! normal! G$")
        end)
      elseif saved_view then
        saved_view.lnum = clamp(saved_view.lnum or 1, 1, math.max(1, #lines))
        saved_view.topline = clamp(saved_view.topline or 1, 1, math.max(1, #lines))
        pcall(vim.api.nvim_win_call, self.out_win, function()
          vim.fn.winrestview(saved_view)
        end)
      end
    end
    self._rendering = false

    update_titles()
  end

  function self:submit()
    if not (is_valid_buf(self.in_buf) and self.session) then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(self.in_buf, 0, -1, false)
    local text = table.concat(lines, "\n"):match("^%s*(.-)%s*$")
    if text == "" then
      return
    end

    vim.api.nvim_buf_set_lines(self.in_buf, 0, -1, false, { "" })
    if is_valid_win(self.in_win) then
      pcall(vim.api.nvim_win_set_cursor, self.in_win, { 1, 0 })
    end
    update_placeholder()
    self._auto_scroll = true

    if text:lower() == "/clear" then
      self:clear()
      vim.notify("Chatbox: started a new session (previous session saved)", vim.log.levels.INFO)
      return
    end

    if text:lower() == "/sessions" then
      vim.cmd("stopinsert")
      self:open_session_picker()
      return
    end

    self.session:ask(text, {
      on_update = function()
        self:render()
      end,
      on_done = function()
        self:render()
      end,
      on_error = function()
        self:render()
      end,
    })
  end

  function self:cancel()
    if self.session and self.session:cancel() then
      self:render()
      vim.notify("Chatbox: generation stopped", vim.log.levels.INFO)
    end
  end

  function self:clear()
    if not self.session then
      return
    end
    self.session:clear()
    self._auto_scroll = true
    if is_valid_buf(self.in_buf) then
      vim.api.nvim_buf_set_lines(self.in_buf, 0, -1, false, { "" })
      update_placeholder()
    end
    self:render()
  end

  function self:copy_code()
    if not is_valid_buf(self.out_buf) then
      return
    end
    local lines = vim.api.nvim_buf_get_lines(self.out_buf, 0, -1, false)
    local cursor_line = is_valid_win(self.out_win) and vim.api.nvim_win_get_cursor(self.out_win)[1] or nil
    local block = markdown.pick_code_block(lines, cursor_line)
    if not block or not block.code or block.code == "" then
      vim.notify("Chatbox: no code block found to copy", vim.log.levels.WARN)
      return
    end
    pcall(vim.fn.setreg, "+", block.code)
    pcall(vim.fn.setreg, '"', block.code)
    local line_count = select(2, block.code:gsub("\n", "\n")) + 1
    local lang = (block.lang and block.lang ~= "") and (block.lang .. " ") or ""
    vim.notify(string.format("Chatbox: copied %scode block (%d lines)", lang, line_count), vim.log.levels.INFO)
  end

  function self:focus_input(enter_insert)
    if not is_valid_win(self.in_win) then
      return
    end
    vim.api.nvim_set_current_win(self.in_win)
    if enter_insert ~= false then
      vim.cmd("startinsert!")
    end
  end

  function self:switch_focus()
    if not (is_valid_win(self.out_win) and is_valid_win(self.in_win)) then
      return
    end
    local cur = vim.api.nvim_get_current_win()
    if cur == self.in_win then
      vim.cmd("stopinsert")
      vim.api.nvim_set_current_win(self.out_win)
    else
      vim.api.nvim_set_current_win(self.in_win)
    end
  end

  function self:open_session_picker()
    local items = storage.list(self.opts)
    if #items == 0 then
      vim.notify("Chatbox: no saved sessions yet", vim.log.levels.INFO)
      return
    end

    local current_id = self.session and self.session.id or nil
    local pbuf = vim.api.nvim_create_buf(false, true)
    vim.bo[pbuf].buftype = "nofile"
    vim.bo[pbuf].bufhidden = "wipe"
    vim.bo[pbuf].swapfile = false

    local function format_entries(list)
      local rows = {}
      for _, it in ipairs(list) do
        local mark = (it.id == current_id) and "● " or "  "
        local when = it.updated_at > 0 and os.date("%m-%d %H:%M", it.updated_at) or "??-?? ??:??"
        local proj = (it.root ~= "" and (it.root:match("[^/]+$") or it.root)) or "-"
        local turns_str = string.format("[%dt]", it.turn_count or 0)
        rows[#rows + 1] = string.format("%s%s  %-5s  %-14s  %s", mark, when, turns_str, proj:sub(1, 14), it.title or "")
      end
      return rows
    end

    local width = clamp(math.floor(vim.o.columns * 0.65), 56, math.min(96, vim.o.columns - 6))
    local height = clamp(#items, 4, math.min(16, vim.o.lines - 8))
    local row = math.max(1, math.floor((vim.o.lines - height - 2) / 2))
    local col = math.max(1, math.floor((vim.o.columns - width - 2) / 2))

    local win_cfg = {
      relative = "editor",
      row = row,
      col = col,
      width = width,
      height = height,
      style = "minimal",
      border = (self.opts.ui and self.opts.ui.border) or "rounded",
      zindex = 90,
      title = " Chatbox Sessions (<CR> Restore · d Delete · q Close) ",
      title_pos = "left",
    }

    local pwin = vim.api.nvim_open_win(pbuf, true, win_cfg)
    vim.wo[pwin].cursorline = true
    vim.wo[pwin].wrap = false
    vim.wo[pwin].number = false
    vim.wo[pwin].signcolumn = "no"
    vim.wo[pwin].winhl = "Normal:ChatboxNormal,FloatBorder:ChatboxBorder,FloatTitle:ChatboxTitle"

    local function render_picker()
      vim.bo[pbuf].modifiable = true
      vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, format_entries(items))
      vim.bo[pbuf].modifiable = false
    end

    local function close_picker()
      if vim.api.nvim_win_is_valid(pwin) then
        pcall(vim.api.nvim_win_close, pwin, true)
      end
      if is_valid_win(self.in_win) then
        pcall(vim.api.nvim_set_current_win, self.in_win)
      end
    end

    render_picker()

    vim.keymap.set("n", "<CR>", function()
      local idx = vim.api.nvim_win_get_cursor(pwin)[1]
      local item = items[idx]
      if not item then
        return
      end
      local record, err = storage.load(item.id, self.opts)
      close_picker()
      if not record then
        vim.notify("Chatbox: failed to load session (" .. tostring(err) .. ")", vim.log.levels.ERROR)
        return
      end
      if self.on_restore_session then
        self.on_restore_session(record)
      end
    end, { buffer = pbuf, silent = true, nowait = true })

    local function delete_selected()
      local idx = vim.api.nvim_win_get_cursor(pwin)[1]
      local item = items[idx]
      if not item then
        return
      end
      storage.delete(item.id, self.opts)
      table.remove(items, idx)
      if #items == 0 then
        close_picker()
        vim.notify("Chatbox: all saved sessions deleted", vim.log.levels.INFO)
        return
      end
      render_picker()
      local next_row = math.min(idx, #items)
      pcall(vim.api.nvim_win_set_cursor, pwin, { next_row, 0 })
    end

    vim.keymap.set("n", "d", delete_selected, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set("n", "q", close_picker, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set("n", "<Esc>", close_picker, { buffer = pbuf, silent = true, nowait = true })
  end

  function self:reposition()
    if not (is_valid_win(self.out_win) and is_valid_win(self.in_win)) then
      return
    end
    local ui = self.opts.ui or config.defaults.ui
    if self._layout_mode == "sidebar" then
      local sidebar_w = M.compute_sidebar_width(self.opts)
      local input_h = clamp(ui.input_height or 4, 2, 10)
      pcall(vim.api.nvim_win_set_width, self.out_win, sidebar_w)
      pcall(vim.api.nvim_win_set_height, self.in_win, input_h)
      update_titles()
      return
    end

    local layout = M.compute_layout(self.session and self.session.ctx, self.opts)
    local border = ui.border or "rounded"

    pcall(vim.api.nvim_win_set_config, self.out_win, {
      relative = "editor",
      row = layout.output.row,
      col = layout.output.col,
      width = layout.output.width,
      height = layout.output.height,
      border = border,
    })
    pcall(vim.api.nvim_win_set_config, self.in_win, {
      relative = "editor",
      row = layout.input.row,
      col = layout.input.col,
      width = layout.input.width,
      height = layout.input.height,
      border = border,
    })
    update_titles()
  end

  function self:close()
    if self._closing then
      return
    end
    self._closing = true

    if self.session and self.session:is_busy() then
      self.session:cancel()
    end

    if self._augroup then
      pcall(vim.api.nvim_del_augroup_by_id, self._augroup)
      self._augroup = nil
    end

    clear_selection_highlight()

    vim.cmd("stopinsert")
    local function safe_close_win(win)
      if is_valid_win(win) and #vim.api.nvim_list_wins() > 1 then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    safe_close_win(self.in_win)
    safe_close_win(self.out_win)
    self.in_win = nil
    self.out_win = nil
    self._layout_mode = nil

    if self._prev_win and is_valid_win(self._prev_win) then
      pcall(vim.api.nvim_set_current_win, self._prev_win)
    end
    self._closing = false
  end

  local function bind_keymaps()
    local km = self.opts.keymaps or config.defaults.keymaps

    local function map_list(modes, lhs_spec, rhs, buf, desc)
      if not lhs_spec or lhs_spec == false then
        return
      end
      local list = type(lhs_spec) == "table" and lhs_spec or { lhs_spec }
      for _, lhs in ipairs(list) do
        if type(lhs) == "string" and lhs ~= "" then
          vim.keymap.set(modes, lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
        end
      end
    end

    for _, buf in ipairs({ self.out_buf, self.in_buf }) do
      map_list("n", km.close, function()
        self:close()
      end, buf, "Chatbox: close")

      map_list({ "n", "i" }, km.cancel, function()
        self:cancel()
      end, buf, "Chatbox: cancel generation")

      map_list("n", km.clear, function()
        self:clear()
      end, buf, "Chatbox: clear conversation")

      map_list("n", km.switch_focus, function()
        self:switch_focus()
      end, buf, "Chatbox: switch pane")
    end

    -- Scroll output pane from Prompt (Normal & Insert) or Output (Normal) without losing focus
    map_list({ "n", "i" }, km.scroll_up, function()
      self:scroll_output("up")
    end, self.in_buf, "Chatbox: scroll output up")

    map_list({ "n", "i" }, km.scroll_down, function()
      self:scroll_output("down")
    end, self.in_buf, "Chatbox: scroll output down")

    map_list("n", km.scroll_up, function()
      self:scroll_output("up")
    end, self.out_buf, "Chatbox: scroll output up")

    map_list("n", km.scroll_down, function()
      self:scroll_output("down")
    end, self.out_buf, "Chatbox: scroll output down")

    -- Output buffer specific keymaps
    map_list("n", km.copy_code, function()
      self:copy_code()
    end, self.out_buf, "Chatbox: copy code block")

    map_list("n", km.focus_input, function()
      self:focus_input(true)
    end, self.out_buf, "Chatbox: focus prompt in insert mode")

    -- Input buffer specific keymaps
    map_list("n", km.submit_normal, function()
      self:submit()
    end, self.in_buf, "Chatbox: send prompt")

    map_list("i", km.submit_insert, function()
      self:submit()
    end, self.in_buf, "Chatbox: send prompt")

    map_list({ "n", "i" }, km.submit_alt, function()
      self:submit()
    end, self.in_buf, "Chatbox: send prompt")

    if type(km.newline_insert) == "string" and km.newline_insert ~= "" then
      vim.keymap.set("i", km.newline_insert, "<CR>", {
        buffer = self.in_buf,
        noremap = true,
        silent = true,
        desc = "Chatbox: insert newline",
      })
    end
  end

  function self:open(session, opts)
    self.session = session
    self.opts = opts or config.get()
    self._auto_scroll = true
    local ui = self.opts.ui or config.defaults.ui
    -- Never pop a floating window if the sidebar is already open or configured as sidebar mode.
    local sidebar_active = is_valid_win(self.out_win) and is_valid_win(self.in_win) and self._layout_mode == "sidebar"
    local desired_layout = (sidebar_active or ui.layout ~= "float") and "sidebar" or "float"

    local cur_win = vim.api.nvim_get_current_win()
    if cur_win ~= self.out_win and cur_win ~= self.in_win then
      self._prev_win = cur_win
    end

    -- Fast path: if already open in the same layout mode, update in place without flickering.
    if is_valid_win(self.out_win) and is_valid_win(self.in_win) and self._layout_mode == desired_layout then
      apply_selection_highlight(session and session.ctx)
      self:render()
      update_placeholder()
      vim.api.nvim_set_current_win(self.in_win)
      if ui.start_insert ~= false then
        vim.cmd("startinsert")
      end
      return
    end

    if self:is_open() then
      self:close()
    end

    if not is_valid_buf(self.out_buf) then
      self.out_buf = vim.api.nvim_create_buf(false, true)
      vim.bo[self.out_buf].buftype = "nofile"
      vim.bo[self.out_buf].bufhidden = "hide"
      vim.bo[self.out_buf].swapfile = false
      vim.bo[self.out_buf].filetype = "markdown"
      vim.bo[self.out_buf].modifiable = false
    end

    if not is_valid_buf(self.in_buf) then
      self.in_buf = vim.api.nvim_create_buf(false, true)
      vim.bo[self.in_buf].buftype = "nofile"
      vim.bo[self.in_buf].bufhidden = "hide"
      vim.bo[self.in_buf].swapfile = false
      vim.bo[self.in_buf].filetype = "markdown"
      vim.bo[self.in_buf].modifiable = true
    end

    self._layout_mode = desired_layout

    if desired_layout == "sidebar" then
      local sidebar_w = M.compute_sidebar_width(self.opts)
      local input_h = clamp(ui.input_height or 4, 2, 10)

      vim.cmd("botright vertical " .. sidebar_w .. "split")
      self.out_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(self.out_win, self.out_buf)
      vim.wo[self.out_win].winfixwidth = true

      vim.cmd("belowright " .. input_h .. "split")
      self.in_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(self.in_win, self.in_buf)
      vim.wo[self.in_win].winfixwidth = true
      vim.wo[self.in_win].winfixheight = true

      pcall(vim.api.nvim_win_set_width, self.out_win, sidebar_w)
      pcall(vim.api.nvim_win_set_height, self.in_win, input_h)

      local winhl = "Normal:ChatboxNormal,EndOfBuffer:ChatboxNormal,WinBar:ChatboxBar,WinBarNC:ChatboxBar,WinSeparator:ChatboxBorder"
      for _, win in ipairs({ self.out_win, self.in_win }) do
        vim.wo[win].wrap = true
        vim.wo[win].linebreak = true
        vim.wo[win].number = false
        vim.wo[win].relativenumber = false
        vim.wo[win].signcolumn = "no"
        vim.wo[win].foldenable = false
        vim.wo[win].cursorline = false
        vim.wo[win].winhl = winhl
      end
      vim.wo[self.out_win].conceallevel = 2
    else
      local layout = M.compute_layout(session and session.ctx, self.opts)
      local border = ui.border or "rounded"
      local zindex = ui.zindex or 60
      local has_border = border ~= "none" and border ~= false

      local out_cfg = {
        relative = "editor",
        row = layout.output.row,
        col = layout.output.col,
        width = layout.output.width,
        height = layout.output.height,
        style = "minimal",
        border = border,
        zindex = zindex,
        focusable = true,
      }
      if has_border then
        out_cfg.title = build_title()
        out_cfg.title_pos = "left"
        if vim.fn.has("nvim-0.10") == 1 then
          out_cfg.footer = build_footer(layout.output.width)
          out_cfg.footer_pos = "right"
        end
      end

      local in_cfg = {
        relative = "editor",
        row = layout.input.row,
        col = layout.input.col,
        width = layout.input.width,
        height = layout.input.height,
        style = "minimal",
        border = border,
        zindex = zindex,
        focusable = true,
      }
      if has_border then
        in_cfg.title = " Prompt "
        in_cfg.title_pos = "left"
      end

      self.out_win = vim.api.nvim_open_win(self.out_buf, false, out_cfg)
      self.in_win = vim.api.nvim_open_win(self.in_buf, true, in_cfg)

      local winhl = "Normal:ChatboxNormal,FloatBorder:ChatboxBorder,FloatTitle:ChatboxTitle,FloatFooter:ChatboxFooter"
      for _, win in ipairs({ self.out_win, self.in_win }) do
        vim.wo[win].wrap = true
        vim.wo[win].linebreak = true
        vim.wo[win].number = false
        vim.wo[win].relativenumber = false
        vim.wo[win].signcolumn = "no"
        vim.wo[win].foldenable = false
        vim.wo[win].cursorline = false
        vim.wo[win].winhl = winhl
      end
      vim.wo[self.out_win].conceallevel = 2
    end

    bind_keymaps()
    apply_selection_highlight(session and session.ctx)
    self:render()
    update_placeholder()

    self._augroup = vim.api.nvim_create_augroup("ChatboxUI", { clear = true })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = self._augroup,
      buffer = self.in_buf,
      callback = update_placeholder,
    })
    vim.api.nvim_create_autocmd("CursorMoved", {
      group = self._augroup,
      buffer = self.out_buf,
      callback = sync_auto_scroll,
    })
    vim.api.nvim_create_autocmd("WinScrolled", {
      group = self._augroup,
      callback = function(ev)
        if tonumber(ev.match) == self.out_win then
          sync_auto_scroll()
        end
      end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
      group = self._augroup,
      callback = function(ev)
        local closed = tonumber(ev.match)
        if closed == self.out_win or closed == self.in_win then
          vim.schedule(function()
            self:close()
          end)
        end
      end,
    })
    vim.api.nvim_create_autocmd("VimResized", {
      group = self._augroup,
      callback = function()
        self:reposition()
      end,
    })

    if ui.start_insert ~= false then
      vim.cmd("startinsert")
    end
  end

  return self
end

return M
