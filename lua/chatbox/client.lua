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

--- Stream a chat completion request to an OpenAI-compatible endpoint using curl.
--- `params`:
---   messages: list of OpenAI message tables
---   tools: optional list of OpenAI tool definitions
---   opts: optional config override (defaults to config.get())
---   on_content(delta, full)
---   on_reasoning(delta, full)
---   on_tool_call_delta(tool_call)
---   on_complete(result)
---   on_error(err_msg)
function M.stream(params)
  local opts = params.opts or config.get()
  local endpoint = config.resolve_endpoint(opts)
  local model = config.resolve_model(opts)

  local on_content = schedule_wrap(params.on_content)
  local on_reasoning = schedule_wrap(params.on_reasoning)
  local on_tool_call_delta = schedule_wrap(params.on_tool_call_delta)
  local on_complete = schedule_wrap(params.on_complete)
  local on_error = schedule_wrap(params.on_error)

  local payload = {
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

return M
