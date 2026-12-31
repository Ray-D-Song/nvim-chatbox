local config = require("chatbox.config")
local sse = require("chatbox.sse")

local M = {}

local STATUS_MARKER = "__CHATBOX_HTTP_STATUS__:"

local function escape_curl_value(val)
  return (tostring(val):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("[\r\n]", " "))
end

local function write_private_temp(content)
  local path
  if vim and vim.fn and vim.fn.tempname then
    path = vim.fn.tempname()
  else
    path = os.tmpname()
  end

  local uv = vim and (vim.uv or vim.loop)
  if uv and uv.fs_open then
    local fd, err = uv.fs_open(path, "w", 384) -- 0600 permissions
    if not fd then
      return nil, err
    end
    local ok, werr = uv.fs_write(fd, content, 0)
    uv.fs_close(fd)
    if not ok then
      pcall(os.remove, path)
      return nil, werr
    end
    return path
  end

  local f, err = io.open(path, "wb")
  if not f then
    return nil, err
  end
  f:write(content)
  f:close()
  return path
end

local function build_header_config(opts)
  local lines = {
    'header = "Content-Type: application/json"',
    'header = "Accept: text/event-stream"',
  }

  local api_key = config.resolve_api_key(opts)
  if api_key and api_key ~= "" then
    lines[#lines + 1] = string.format('header = "Authorization: Bearer %s"', escape_curl_value(api_key))
  end

  if type(opts.headers) == "table" then
    for k, v in pairs(opts.headers) do
      if type(k) == "string" and v ~= nil then
        lines[#lines + 1] = string.format('header = "%s: %s"', escape_curl_value(k), escape_curl_value(v))
      end
    end
  end

  return table.concat(lines, "\n") .. "\n"
end

local function schedule_wrap(fn)
  if not fn then
    return nil
  end
  if vim and vim.schedule then
    return function(...)
      local args = { ... }
      local n = select("#", ...)
      vim.schedule(function()
        fn(unpack(args, 1, n))
      end)
    end
  end
  return fn
end

local function build_responses_payload(messages, tools_list, model, opts)
  local instructions = nil
  local input = {}

  for _, msg in ipairs(messages or {}) do
    if msg.role == "system" and not instructions then
      instructions = msg.content or ""
    elseif msg.role == "user" then
      input[#input + 1] = {
        role = "user",
        content = msg.content or "",
      }
    elseif msg.role == "assistant" then
      if type(msg.content) == "string" and msg.content ~= "" then
        input[#input + 1] = {
          role = "assistant",
          content = msg.content,
        }
      end
      if type(msg.tool_calls) == "table" then
        for _, tc in ipairs(msg.tool_calls) do
          local fn = tc["function"] or {}
          input[#input + 1] = {
            type = "function_call",
            call_id = tc.id,
            name = fn.name or "",
            arguments = (type(fn.arguments) == "string" and fn.arguments ~= "") and fn.arguments or "{}",
          }
        end
      end
    elseif msg.role == "tool" then
      input[#input + 1] = {
        type = "function_call_output",
        call_id = msg.tool_call_id,
        output = tostring(msg.content or ""),
      }
    end
  end

  local payload = {
    model = model,
    input = input,
    stream = true,
  }
  if instructions and instructions ~= "" then
    payload.instructions = instructions
  end

  if type(tools_list) == "table" and #tools_list > 0 then
    local resp_tools = {}
    for _, t in ipairs(tools_list) do
      local fn = t["function"] or {}
      resp_tools[#resp_tools + 1] = {
        type = "function",
        name = fn.name,
        description = fn.description,
        parameters = fn.parameters,
        strict = false,
      }
    end
    payload.tools = resp_tools
    payload.tool_choice = "auto"
  end

  if type(opts.extra_body) == "table" then
    for k, v in pairs(opts.extra_body) do
      if payload[k] == nil then
        payload[k] = v
      end
    end
  end

  return payload
end

local function should_fallback_to_responses(http_status, err_msg)
  if http_status ~= 400 or type(err_msg) ~= "string" then
    return false
  end
  local lower = err_msg:lower()
  return lower:find("/v1/responses", 1, true) ~= nil
    or (lower:find("reasoning_effort", 1, true) ~= nil and lower:find("tools", 1, true) ~= nil)
end

local function run_stream_once(params, mode)
  local opts = params.opts or config.get()
  local use_responses = (mode == "responses")
  local endpoint = use_responses and config.resolve_responses_endpoint(opts) or config.resolve_endpoint(opts)
  local model = config.resolve_model(opts)

  local on_content = schedule_wrap(params.on_content)
  local on_reasoning = schedule_wrap(params.on_reasoning)
  local on_tool_call_delta = schedule_wrap(params.on_tool_call_delta)
  local on_complete = schedule_wrap(params.on_complete)
  local on_error = schedule_wrap(params.on_error)

  local payload
  if use_responses then
    payload = build_responses_payload(params.messages, params.tools, model, opts)
  else
    payload = {
      model = model,
      messages = params.messages,
      stream = true,
    }
    if type(params.tools) == "table" and #params.tools > 0 then
      payload.tools = params.tools
      payload.tool_choice = "auto"
    end
    if type(opts.extra_body) == "table" then
      for k, v in pairs(opts.extra_body) do
        if payload[k] == nil then
          payload[k] = v
        end
      end
    end
  end

  local ok_json, body_json = pcall(vim.json.encode, payload)
  if not ok_json then
    if on_error then
      on_error("Failed to encode request payload: " .. tostring(body_json))
    end
    return { cancel = function() end, is_active = function() return false end }
  end

  local body_file, berr = write_private_temp(body_json)
  if not body_file then
    if on_error then
      on_error("Failed to create request temp file: " .. tostring(berr))
    end
    return { cancel = function() end, is_active = function() return false end }
  end

  local header_file, herr = write_private_temp(build_header_config(opts))
  if not header_file then
    pcall(os.remove, body_file)
    if on_error then
      on_error("Failed to create header temp file: " .. tostring(herr))
    end
    return { cancel = function() end, is_active = function() return false end }
  end

  local max_time = math.max(5, math.floor((opts.timeout_ms or 120000) / 1000))
  local cmd = {
    "curl",
    "-sS",
    "-N",
    "--no-buffer",
    "--connect-timeout",
    "15",
    "--max-time",
    tostring(max_time),
    "-X",
    "POST",
    "-K",
    header_file,
    "--data-binary",
    "@" .. body_file,
    "-w",
    "\n" .. STATUS_MARKER .. "%{http_code}\n",
    endpoint,
  }

  local cancelled = false
  local active = true
  local stderr_chunks = {}
  local http_status = nil

  local parser = sse.new({
    on_content = function(delta, full)
      if not cancelled and on_content then
        on_content(delta, full)
      end
    end,
    on_reasoning = function(delta, full)
      if not cancelled and on_reasoning then
        on_reasoning(delta, full)
      end
    end,
    on_tool_call_delta = function(tc)
      if not cancelled and on_tool_call_delta then
        on_tool_call_delta(tc)
      end
    end,
  })

  local function cleanup_files()
    if body_file then
      pcall(os.remove, body_file)
      body_file = nil
    end
    if header_file then
      pcall(os.remove, header_file)
      header_file = nil
    end
  end

  -- Stream stdout line-by-line so SSE tokens flush with zero lag while filtering out the trailing status marker.
  local line_buf = ""
  local function dispatch_line(line)
    local clean = line:gsub("\r$", "")
    local status_str = clean:match("^" .. STATUS_MARKER .. "(%d+)$")
    if status_str then
      http_status = tonumber(status_str)
      return
    end
    parser:feed(line .. "\n")
  end

  local function handle_stdout_chunk(chunk)
    if cancelled or not chunk or chunk == "" then
      return
    end
    line_buf = line_buf .. chunk
    while true do
      local nl = line_buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = line_buf:sub(1, nl - 1)
      line_buf = line_buf:sub(nl + 1)
      dispatch_line(line)
    end
  end

  local function finalize(exit_code)
    active = false
    cleanup_files()
    if cancelled then
      return
    end

    if line_buf ~= "" then
      dispatch_line(line_buf)
      line_buf = ""
    end

    parser:finish()
    local result = parser:get_result()

    if exit_code ~= 0 then
      local err_text = table.concat(stderr_chunks, ""):match("^%s*(.-)%s*$")
      if err_text == "" then
        err_text = string.format("curl exited with code %d", exit_code)
      end
      if on_error then
        on_error(err_text)
      end
      return
    end

    if result.error and result.error ~= "" then
      if not use_responses and params._allow_responses_fallback and should_fallback_to_responses(http_status, result.error) then
        if params._on_fallback_responses then
          params._on_fallback_responses()
          return
        end
      end
      local prefix = http_status and http_status >= 400 and (string.format("HTTP %d: ", http_status)) or ""
      if on_error then
        on_error(prefix .. result.error)
      end
      return
    end

    if http_status and http_status >= 400 then
      local detail = result.raw_non_sse or ""
      detail = detail:match("^%s*(.-)%s*$")
      if #detail > 400 then
        detail = detail:sub(1, 400) .. "..."
      end
      local msg = detail ~= "" and string.format("HTTP %d: %s", http_status, detail)
        or string.format("HTTP %d from %s", http_status, endpoint)
      if on_error then
        on_error(msg)
      end
      return
    end

    if on_complete then
      on_complete(result)
    end
  end

  local proc = nil
  local job_id = nil

  if vim.system then
    proc = vim.system(cmd, {
      text = false,
      stdout = function(err, data)
        if not err and data then
          handle_stdout_chunk(data)
        end
      end,
      stderr = function(err, data)
        if not err and data then
          stderr_chunks[#stderr_chunks + 1] = data
        end
      end,
    }, function(obj)
      finalize(obj.code or 0)
    end)
  elseif vim.fn and vim.fn.jobstart then
    job_id = vim.fn.jobstart(cmd, {
      stdout_buffered = false,
      stderr_buffered = false,
      on_stdout = function(_, data)
        if type(data) == "table" then
          handle_stdout_chunk(table.concat(data, "\n"))
        end
      end,
      on_stderr = function(_, data)
        if type(data) == "table" then
          stderr_chunks[#stderr_chunks + 1] = table.concat(data, "\n")
        end
      end,
      on_exit = function(_, code)
        finalize(code or 0)
      end,
    })
    if job_id <= 0 then
      active = false
      cleanup_files()
      if on_error then
        on_error("Failed to start curl job")
      end
    end
  else
    active = false
    cleanup_files()
    if on_error then
      on_error("Neither vim.system nor vim.fn.jobstart is available")
    end
  end

  return {
    cancel = function()
      if cancelled then
        return
      end
      cancelled = true
      active = false
      if proc and proc.kill then
        pcall(function()
          proc:kill(15)
        end)
      elseif job_id and job_id > 0 and vim.fn and vim.fn.jobstop then
        pcall(vim.fn.jobstop, job_id)
      end
      cleanup_files()
    end,
    is_active = function()
      return active and not cancelled
    end,
  }
end

--- Stream a request to an OpenAI-compatible endpoint (/chat/completions or /responses).
--- In `api_mode = "auto"`, transparently switches to /responses if the model reports a
--- Chat Completions tools + reasoning_effort conflict.
function M.stream(params)
  local opts = params.opts or config.get()
  local requested_mode = params.api_mode or opts.api_mode or "auto"
  local base_url = config.resolve_base_url(opts)

  local initial_mode = "chat_completions"
  if requested_mode == "responses" or base_url:match("/responses$") then
    initial_mode = "responses"
  end

  local allow_fallback = (requested_mode == "auto" and initial_mode == "chat_completions")
  local cancelled = false
  local current_handle = nil

  local wrapper_params = {}
  for k, v in pairs(params) do
    wrapper_params[k] = v
  end
  wrapper_params._allow_responses_fallback = allow_fallback
  wrapper_params._on_fallback_responses = schedule_wrap(function()
    if cancelled then
      return
    end
    if params.on_mode_switch then
      params.on_mode_switch("responses")
    end
    local retry_params = {}
    for k, v in pairs(params) do
      retry_params[k] = v
    end
    retry_params._allow_responses_fallback = false
    current_handle = run_stream_once(retry_params, "responses")
  end)

  current_handle = run_stream_once(wrapper_params, initial_mode)

  return {
    cancel = function()
      cancelled = true
      if current_handle and current_handle.cancel then
        current_handle.cancel()
      end
    end,
    is_active = function()
      return not cancelled and current_handle ~= nil and current_handle.is_active()
    end,
  }
end

return M
