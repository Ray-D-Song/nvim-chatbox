local client = require("chatbox.client")
local config = require("chatbox.config")
local storage = require("chatbox.storage")
local tools = require("chatbox.tools")

local M = {}

local DEFAULT_SYSTEM_PROMPT = table.concat({
  "You are a concise, accurate code Q&A assistant embedded inside Neovim.",
  "Help the user understand, debug, review, or analyze the selected code and its surrounding codebase.",
  "You have read-only tools (`read_file`, `list_files`, `grep_search`, `get_diagnostics`, `lsp_query`) to autonomously inspect related definitions, callers, types, diagnostics, and project files.",
  "Proactively use these tools whenever additional codebase context is needed instead of guessing.",
  "Never fabricate file contents, symbols, or behavior you have not verified.",
  "Focus purely on answering questions and explaining clearly in Markdown. Reply in the same language as the user's question.",
}, "\n")

function M.format_context_block(ctx)
  if not ctx then
    return ""
  end
  local parts = {}
  if ctx.root and ctx.root ~= "" then
    parts[#parts + 1] = "- Project root: `" .. ctx.root .. "`"
  end
  if ctx.relpath and ctx.relpath ~= "" then
    parts[#parts + 1] = "- File: `" .. ctx.relpath .. "`"
  end
  if ctx.filetype and ctx.filetype ~= "" then
    parts[#parts + 1] = "- Language: `" .. ctx.filetype .. "`"
  end

  if ctx.has_selection and ctx.text and ctx.text ~= "" then
    parts[#parts + 1] = string.format("- Selected lines: %d-%d", ctx.start_line or 1, ctx.end_line or 1)
    parts[#parts + 1] = ""
    parts[#parts + 1] = "Selected code:"
    parts[#parts + 1] = "```" .. (ctx.filetype or "")
    parts[#parts + 1] = ctx.text
    parts[#parts + 1] = "```"
  elseif ctx.start_line then
    parts[#parts + 1] = string.format("- Cursor line: %d (no explicit visual selection)", ctx.start_line)
  end

  return table.concat(parts, "\n")
end

function M.build_system_prompt(ctx, opts)
  opts = opts or config.get()
  local base = (type(opts.system_prompt) == "string" and opts.system_prompt ~= "") and opts.system_prompt
    or DEFAULT_SYSTEM_PROMPT

  local sections = { base }

  local global_prompt = config.resolve_global_prompt(opts, ctx)
  if global_prompt and global_prompt ~= "" then
    sections[#sections + 1] = "## Global Instructions\n" .. global_prompt
  end

  if ctx then
    local block = M.format_context_block(ctx)
    if block ~= "" then
      sections[#sections + 1] = "## Current Editor Context\n" .. block
    end
  end

  return table.concat(sections, "\n\n")
end

local function context_fingerprint(ctx)
  if not ctx then
    return ""
  end
  return table.concat({
    tostring(ctx.filepath or ""),
    tostring(ctx.start_line or ""),
    tostring(ctx.end_line or ""),
    tostring(ctx.has_selection == true),
    tostring(ctx.text or ""),
  }, "\0")
end

--- Create a multi-turn chat session bound to a code context.
--- `deps` (optional, for testing): `{ client = ..., tools = ..., storage = ... }`
function M.new_session(ctx, opts, deps)
  opts = opts or config.get()
  deps = deps or {}
  local stream_client = deps.client or client
  local tool_runner = deps.tools or tools
  local store = deps.storage or storage

  local session = {
    id = store.new_id(),
    created_at = os.time(),
    updated_at = os.time(),
    title = nil,
    ctx = ctx,
    _initial_ctx = ctx,
    opts = opts,
    messages = {
      { role = "system", content = M.build_system_prompt(ctx, opts) },
    },
    turns = {},
    busy = false,
    status_text = "ready",
    api_mode = opts.api_mode or "auto",
    _pending_contexts = {},
    _last_ctx_fp = context_fingerprint(ctx),
    _active_handle = nil,
    _run_id = 0,
  }
  if ctx and ctx.has_selection then
    session._pending_contexts[1] = ctx
  end

  local function decode_args_safe(raw)
    if type(raw) == "table" then
      return raw
    end
    if type(raw) ~= "string" or raw == "" then
      return {}
    end
    local ok, decoded = pcall(vim.json.decode, raw)
    if ok and type(decoded) == "table" then
      return decoded
    end
    return {}
  end

  function session:save()
    return store.save(self, self.opts)
  end

  function session:is_busy()
    return self.busy
  end

  function session:cancel()
    self._run_id = self._run_id + 1
    if self._active_handle and self._active_handle.cancel then
      self._active_handle.cancel()
    end
    self._active_handle = nil
    if self.busy then
      self.busy = false
      self.status_text = "cancelled"
      local last = self.turns[#self.turns]
      if last and (last.status == "streaming" or last.status == "running_tools") then
        last.status = "cancelled"
      end
      self:save()
      return true
    end
    return false
  end

  function session:clear()
    self:cancel()
    if #self.turns > 0 then
      self:save()
    end
    self.id = store.new_id()
    self.created_at = os.time()
    self.updated_at = self.created_at
    self.title = nil
    self._initial_ctx = self.ctx
    self.messages = {
      { role = "system", content = M.build_system_prompt(self.ctx, self.opts) },
    }
    self.turns = {}
    self._pending_contexts = {}
    self._last_ctx_fp = context_fingerprint(self.ctx)
    self.status_text = "ready"
  end

  --- Attach a new code selection / buffer context without clearing existing conversation history.
  --- Multiple visual selections accumulate until the next prompt is sent.
  function session:update_context(new_ctx)
    if not new_ctx then
      return
    end
    self.ctx = new_ctx
    local fp = context_fingerprint(new_ctx)

    if new_ctx.has_selection then
      for _, existing in ipairs(self._pending_contexts) do
        if context_fingerprint(existing) == fp then
          return
        end
      end
      self._pending_contexts[#self._pending_contexts + 1] = new_ctx
      if #self.turns == 0 and #self._pending_contexts == 1 then
        self._initial_ctx = new_ctx
        self.messages = {
          { role = "system", content = M.build_system_prompt(new_ctx, self.opts) },
        }
        self._last_ctx_fp = fp
      end
      return
    end

    if #self.turns == 0 and #self._pending_contexts == 0 then
      self._initial_ctx = new_ctx
      self.messages = {
        { role = "system", content = M.build_system_prompt(new_ctx, self.opts) },
      }
      self._last_ctx_fp = fp
      return
    end

    if fp ~= self._last_ctx_fp and #self._pending_contexts == 0 then
      self._pending_contexts[1] = new_ctx
    end
  end

  function session:set_context(new_ctx)
    self.ctx = new_ctx
    self:clear()
  end

  function session:ask(prompt, callbacks)
    callbacks = callbacks or {}
    local trimmed = (prompt or ""):match("^%s*(.-)%s*$")
    if trimmed == "" then
      return false
    end

    if self.busy then
      self:cancel()
    end

    self._run_id = self._run_id + 1
    local my_run_id = self._run_id
    self.busy = true
    self.status_text = "thinking..."

    local attached_list = self._pending_contexts or {}
    local api_content = trimmed
    local turn_contexts = nil

    if #attached_list > 0 then
      -- On the very first turn with a single selection, it's already in the system prompt unless multiple were added.
      local need_inline = (#self.turns > 0) or (#attached_list > 1) or (context_fingerprint(attached_list[1]) ~= self._last_ctx_fp)
      if need_inline then
        local blocks = {}
        for idx, actx in ipairs(attached_list) do
          local block = M.format_context_block(actx)
          if block ~= "" then
            local hdr = #attached_list > 1 and string.format("[Attached Code Context #%d]", idx) or "[Attached Code Context]"
            blocks[#blocks + 1] = hdr .. "\n" .. block
          end
        end
        if #blocks > 0 then
          api_content = table.concat(blocks, "\n\n") .. "\n\n" .. trimmed
        end
      end
      turn_contexts = attached_list
      self._last_ctx_fp = context_fingerprint(attached_list[#attached_list])
      self._pending_contexts = {}
    end

    local turn = {
      user_text = trimmed,
      contexts = turn_contexts,
      steps = {},
      error = nil,
      status = "streaming",
    }
    self.turns[#self.turns + 1] = turn
    self.messages[#self.messages + 1] = {
      role = "user",
      content = api_content,
    }

    local function notify_update()
      if callbacks.on_update then
        callbacks.on_update(self)
      end
    end

    notify_update()

    local max_rounds = (self.opts.tools and self.opts.tools.max_rounds) or 8
    local tool_schemas = tool_runner.get_schemas(self.opts)

    local function run_round(round)
      if my_run_id ~= self._run_id then
        return
      end

      -- If we exceeded max tool rounds, do one final synthesis round without tools.
      local allow_tools = (#tool_schemas > 0) and (round <= max_rounds)
      local round_reasoning_step = nil
      local round_text_step = nil

      turn.status = "streaming"
      self.status_text = round > 1 and string.format("thinking (step %d)...", round) or "thinking..."
      notify_update()

      self._active_handle = stream_client.stream({
        messages = self.messages,
        tools = allow_tools and tool_schemas or nil,
        opts = self.opts,
        api_mode = self.api_mode,
        on_mode_switch = function(new_mode)
          self.api_mode = new_mode
        end,
        on_reasoning = function(_, full_reasoning)
          if my_run_id ~= self._run_id then
            return
          end
          if not round_reasoning_step then
            round_reasoning_step = { kind = "reasoning", text = "" }
            turn.steps[#turn.steps + 1] = round_reasoning_step
          end
          round_reasoning_step.text = full_reasoning
          self.status_text = "reasoning..."
          notify_update()
        end,
        on_content = function(_, full_content)
          if my_run_id ~= self._run_id then
            return
          end
          if not round_text_step then
            round_text_step = { kind = "assistant", text = "" }
            turn.steps[#turn.steps + 1] = round_text_step
          end
          round_text_step.text = full_content
          self.status_text = "streaming..."
          notify_update()
        end,
        on_tool_call_delta = function(tc)
          if my_run_id ~= self._run_id then
            return
          end
          local fname = tc["function"] and tc["function"].name or ""
          if fname ~= "" then
            self.status_text = "preparing " .. fname .. "..."
            notify_update()
          end
        end,
        on_error = function(err_msg)
          if my_run_id ~= self._run_id then
            return
          end
          self._active_handle = nil
          self.busy = false
          self.status_text = "error"
          turn.status = "error"
          turn.error = tostring(err_msg)
          self:save()
          notify_update()
          if callbacks.on_error then
            callbacks.on_error(err_msg, self)
          end
        end,
        on_complete = function(result)
          if my_run_id ~= self._run_id then
            return
          end
          self._active_handle = nil

          local assistant_msg = {
            role = "assistant",
            content = result.content or "",
          }
          local tool_calls = result.tool_calls or {}
          if #tool_calls > 0 then
            assistant_msg.tool_calls = tool_calls
          end
          self.messages[#self.messages + 1] = assistant_msg

          if #tool_calls == 0 then
            self.busy = false
            self.status_text = "ready"
            turn.status = "done"
            self:save()
            notify_update()
            if callbacks.on_done then
              callbacks.on_done(self)
            end
            return
          end

          -- Execute tool calls sequentially and feed results back into the conversation.
          turn.status = "running_tools"
          local function run_tool_at(idx)
            if my_run_id ~= self._run_id then
              return
            end
            if idx > #tool_calls then
              run_round(round + 1)
              return
            end

            local tc = tool_calls[idx]
            local fn = tc["function"] or {}
            local name = fn.name or "unknown"
            local parsed_args = decode_args_safe(fn.arguments)
            local label = tool_runner.format_call_label(name, parsed_args)

            local step = {
              kind = "tool",
              id = tc.id,
              name = name,
              label = label,
              summary = "",
              status = "running",
            }
            turn.steps[#turn.steps + 1] = step
            self.status_text = "running " .. name .. "..."
            notify_update()

            tool_runner.execute(name, fn.arguments, self.ctx, self.opts, function(output, summary)
              if my_run_id ~= self._run_id then
                return
              end
              step.summary = summary or "ok"
              step.status = (tostring(output):sub(1, 6) == "Error:") and "error" or "done"
              self.messages[#self.messages + 1] = {
                role = "tool",
                tool_call_id = tc.id,
                content = tostring(output or ""),
              }
              notify_update()
              run_tool_at(idx + 1)
            end)
          end

          run_tool_at(1)
        end,
      })
    end

    run_round(1)
    return true
  end

  return session
end

--- Restore a persisted session record into a live session object.
function M.restore_session(record, opts, deps)
  local ctx = (type(record.ctx) == "table" and record.ctx) or {}
  local session = M.new_session(ctx, opts, deps)
  session.id = record.id or session.id
  session.created_at = tonumber(record.created_at) or session.created_at
  session.updated_at = tonumber(record.updated_at) or session.updated_at
  session.title = record.title
  session.api_mode = record.api_mode or session.api_mode
  session._initial_ctx = (type(record.initial_ctx) == "table" and record.initial_ctx) or ctx
  if type(record.messages) == "table" and #record.messages > 0 then
    session.messages = record.messages
    -- Refresh system prompt so updated global_prompt instructions also apply to restored sessions.
    if session.messages[1] and session.messages[1].role == "system" then
      session.messages[1].content = M.build_system_prompt(session._initial_ctx, opts)
    end
  end
  if type(record.turns) == "table" then
    session.turns = record.turns
  end
  session._pending_contexts = {}
  session._last_ctx_fp = context_fingerprint(ctx)
  session.status_text = "ready"
  return session
end

return M
