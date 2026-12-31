local M = {}

local function default_json_decode(str)
  if vim and vim.json and vim.json.decode then
    return vim.json.decode(str)
  end
  error("No JSON decoder available")
end

--- Create an incremental OpenAI-compatible SSE stream parser.
--- `opts`:
---   json_decode (optional): custom JSON decoder (defaults to vim.json.decode)
---   on_content(delta, full_content)
---   on_reasoning(delta, full_reasoning)
---   on_tool_call_delta(tool_call)
---   on_error(message)
function M.new(opts)
  opts = opts or {}
  local json_decode = opts.json_decode or default_json_decode

  local self = {
    _buf = "",
    _event_data = {},
    _non_sse_lines = {},
    _saw_sse = false,
    content = "",
    reasoning = "",
    tool_calls_by_index = {},
    tool_call_order = {},
    finish_reason = nil,
    error_message = nil,
    done = false,
  }

  local function record_tool_call_delta(tc)
    -- OpenAI streams 0-based `index`; fall back cleanly if a provider omits `index`.
    local idx = tc.index
    if idx == nil then
      if tc.id and tc.id ~= "" then
        idx = #self.tool_call_order
      else
        idx = math.max(0, #self.tool_call_order - 1)
      end
    end

    local entry = self.tool_calls_by_index[idx]
    if not entry then
      entry = {
        id = "",
        type = tc.type or "function",
        ["function"] = {
          name = "",
          arguments = "",
        },
      }
      self.tool_calls_by_index[idx] = entry
      self.tool_call_order[#self.tool_call_order + 1] = idx
    end

    if type(tc.id) == "string" and tc.id ~= "" then
      entry.id = tc.id
    end
    if type(tc.type) == "string" and tc.type ~= "" then
      entry.type = tc.type
    end
    if type(tc["function"]) == "table" then
      local fn = tc["function"]
      if type(fn.name) == "string" and fn.name ~= "" then
        -- Some providers resend the full name or stream pieces; append unless identical.
        if entry["function"].name == "" then
          entry["function"].name = fn.name
        elseif entry["function"].name ~= fn.name then
          entry["function"].name = entry["function"].name .. fn.name
        end
      end
      if type(fn.arguments) == "string" and fn.arguments ~= "" then
        entry["function"].arguments = entry["function"].arguments .. fn.arguments
      end
    end

    if opts.on_tool_call_delta then
      opts.on_tool_call_delta(entry)
    end
  end

  local function set_tool_call_final(idx, id, name, arguments)
    local entry = self.tool_calls_by_index[idx]
    if not entry then
      entry = {
        id = "",
        type = "function",
        ["function"] = {
          name = "",
          arguments = "",
        },
      }
      self.tool_calls_by_index[idx] = entry
      self.tool_call_order[#self.tool_call_order + 1] = idx
    end
    if type(id) == "string" and id ~= "" then
      entry.id = id
    end
    if type(name) == "string" and name ~= "" then
      entry["function"].name = name
    end
    if type(arguments) == "string" then
      entry["function"].arguments = arguments
    end
    if opts.on_tool_call_delta then
      opts.on_tool_call_delta(entry)
    end
  end

  local function handle_responses_event(obj)
    local etype = obj.type
    if etype == "response.output_text.delta" then
      if type(obj.delta) == "string" and obj.delta ~= "" then
        self.content = self.content .. obj.delta
        if opts.on_content then
          opts.on_content(obj.delta, self.content)
        end
      end
      return true
    elseif etype == "response.reasoning_summary_text.delta" then
      if type(obj.delta) == "string" and obj.delta ~= "" then
        self.reasoning = self.reasoning .. obj.delta
        if opts.on_reasoning then
          opts.on_reasoning(obj.delta, self.reasoning)
        end
      end
      return true
    elseif etype == "response.output_item.added" then
      local item = obj.item
      if type(item) == "table" and item.type == "function_call" then
        local idx = obj.output_index or #self.tool_call_order
        set_tool_call_final(idx, item.call_id or item.id or "", item.name or "", item.arguments or "")
      end
      return true
    elseif etype == "response.function_call_arguments.delta" then
      if type(obj.delta) == "string" and obj.delta ~= "" then
        local idx = obj.output_index or math.max(0, #self.tool_call_order - 1)
        record_tool_call_delta({
          index = idx,
          ["function"] = { arguments = obj.delta },
        })
      end
      return true
    elseif etype == "response.output_item.done" then
      local item = obj.item
      if type(item) == "table" and item.type == "function_call" then
        local idx = obj.output_index or math.max(0, #self.tool_call_order - 1)
        set_tool_call_final(idx, item.call_id or item.id or "", item.name or "", item.arguments or "{}")
      end
      return true
    elseif etype == "response.completed" then
      self.done = true
      self.finish_reason = "stop"
      return true
    elseif etype == "response.failed" then
      local err = obj.response and obj.response.error
      local msg = (type(err) == "table" and err.message) or "Response failed"
      self.error_message = tostring(msg)
      if opts.on_error then
        opts.on_error(self.error_message)
      end
      return true
    elseif etype == "error" then
      local msg = obj.message or (type(obj.error) == "table" and obj.error.message) or "Stream error"
      self.error_message = tostring(msg)
      if opts.on_error then
        opts.on_error(self.error_message)
      end
      return true
    end
    return false
  end

  local function handle_payload_object(obj)
    if type(obj) ~= "table" then
      return
    end

    if type(obj.type) == "string" and handle_responses_event(obj) then
      return
    end

    if type(obj.error) == "table" then
      local msg = obj.error.message or obj.error.type or "API error"
      self.error_message = tostring(msg)
      if opts.on_error then
        opts.on_error(self.error_message)
      end
      return
    elseif type(obj.error) == "string" and obj.error ~= "" then
      self.error_message = obj.error
      if opts.on_error then
        opts.on_error(self.error_message)
      end
      return
    end

    local choices = obj.choices
    if type(choices) ~= "table" or #choices == 0 then
      return
    end

    local choice = choices[1]
    if type(choice) ~= "table" then
      return
    end

    if type(choice.finish_reason) == "string" and choice.finish_reason ~= "" then
      self.finish_reason = choice.finish_reason
    end

    -- Support both streaming `delta` and non-streaming `message` payloads.
    local delta = choice.delta or choice.message
    if type(delta) ~= "table" then
      return
    end

    local reasoning = delta.reasoning_content or delta.reasoning
    if type(reasoning) == "string" and reasoning ~= "" then
      self.reasoning = self.reasoning .. reasoning
      if opts.on_reasoning then
        opts.on_reasoning(reasoning, self.reasoning)
      end
    end

    if type(delta.content) == "string" and delta.content ~= "" then
      self.content = self.content .. delta.content
      if opts.on_content then
        opts.on_content(delta.content, self.content)
      end
    end

    if type(delta.tool_calls) == "table" then
      for _, tc in ipairs(delta.tool_calls) do
        if type(tc) == "table" then
          record_tool_call_delta(tc)
        end
      end
    end
  end

  local function flush_event()
    if #self._event_data == 0 then
      return
    end
    local payload = table.concat(self._event_data, "\n")
    self._event_data = {}

    local trimmed = payload:match("^%s*(.-)%s*$")
    if trimmed == "" then
      return
    end
    if trimmed == "[DONE]" then
      self.done = true
      return
    end

    local ok, decoded = pcall(json_decode, trimmed)
    if ok and type(decoded) == "table" then
      handle_payload_object(decoded)
    end
  end

  local function process_line(line)
    line = line:gsub("\r$", "")

    if line == "" then
      flush_event()
      return
    end

    -- SSE comment / keepalive
    if line:sub(1, 1) == ":" then
      self._saw_sse = true
      return
    end

    if line:sub(1, 5) == "data:" then
      self._saw_sse = true
      local data = line:sub(6)
      if data:sub(1, 1) == " " then
        data = data:sub(2)
      end
      self._event_data[#self._event_data + 1] = data
      return
    end

    if line:match("^event:") or line:match("^id:") or line:match("^retry:") then
      self._saw_sse = true
      return
    end

    -- Non-SSE body (e.g. JSON error response from an API gateway)
    self._non_sse_lines[#self._non_sse_lines + 1] = line
  end

  function self:feed(chunk)
    if type(chunk) ~= "string" or chunk == "" then
      return
    end
    self._buf = self._buf .. chunk
    while true do
      local nl = self._buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = self._buf:sub(1, nl - 1)
      self._buf = self._buf:sub(nl + 1)
      process_line(line)
    end
  end

  function self:finish()
    if self._buf ~= "" then
      process_line(self._buf)
      self._buf = ""
    end
    flush_event()

    -- If the server returned a plain JSON response (error or non-streamed completion)
    if not self._saw_sse and #self._non_sse_lines > 0 then
      local raw = table.concat(self._non_sse_lines, "\n")
      local ok, decoded = pcall(json_decode, raw)
      if ok and type(decoded) == "table" then
        handle_payload_object(decoded)
      end
    end
  end

  function self:get_non_sse_body()
    return table.concat(self._non_sse_lines, "\n")
  end

  function self:get_tool_calls()
    table.sort(self.tool_call_order)
    local out = {}
    for idx_i, key in ipairs(self.tool_call_order) do
      local tc = self.tool_calls_by_index[key]
      if tc and tc["function"].name ~= "" then
        if tc.id == "" then
          tc.id = string.format("call_%d", idx_i)
        end
        local args_str = tc["function"].arguments
        if type(args_str) ~= "string" or args_str:match("^%s*$") then
          args_str = "{}"
        end
        out[#out + 1] = {
          id = tc.id,
          type = tc.type or "function",
          ["function"] = {
            name = tc["function"].name,
            arguments = args_str,
          },
        }
      end
    end
    return out
  end

  function self:get_result()
    return {
      content = self.content,
      reasoning = self.reasoning,
      tool_calls = self:get_tool_calls(),
      finish_reason = self.finish_reason,
      error = self.error_message,
      raw_non_sse = self:get_non_sse_body(),
    }
  end

  return self
end

return M
