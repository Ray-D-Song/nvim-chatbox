local config = require("chatbox.config")

local M = {}

local function get_storage_dir(opts)
  opts = opts or config.get()
  local custom = opts.storage and opts.storage.dir
  if type(custom) == "string" and custom ~= "" then
    return (custom:gsub("/+$", ""))
  end
  if vim and vim.fn and vim.fn.stdpath then
    return vim.fn.stdpath("data") .. "/chatbox/sessions"
  end
  return "/tmp/nvim-chatbox-sessions"
end

local function ensure_dir(dir)
  if vim and vim.fn and vim.fn.mkdir then
    vim.fn.mkdir(dir, "p")
    return true
  end
  local escaped = "'" .. dir:gsub("'", "'\\''") .. "'"
  os.execute("mkdir -p " .. escaped)
  return true
end

local function get_uv()
  return vim and (vim.uv or vim.loop) or nil
end

local function list_json_files(dir)
  local uv = get_uv()
  local files = {}
  if uv and uv.fs_scandir then
    local h = uv.fs_scandir(dir)
    if not h then
      return files
    end
    while true do
      local name, ftype = uv.fs_scandir_next(h)
      if not name then
        break
      end
      if (ftype == "file" or ftype == nil) and name:sub(-5) == ".json" then
        files[#files + 1] = dir .. "/" .. name
      end
    end
    return files
  end

  local escaped = "'" .. dir:gsub("'", "'\\''") .. "'"
  local pipe = io.popen("ls -1 " .. escaped .. " 2>/dev/null")
  if not pipe then
    return files
  end
  for name in pipe:lines() do
    if name:sub(-5) == ".json" then
      files[#files + 1] = dir .. "/" .. name
    end
  end
  pipe:close()
  return files
end

local function sanitize_ctx(ctx)
  if type(ctx) ~= "table" then
    return nil
  end
  return {
    filepath = ctx.filepath,
    relpath = ctx.relpath,
    root = ctx.root,
    filetype = ctx.filetype,
    start_line = ctx.start_line,
    end_line = ctx.end_line,
    text = ctx.text,
    has_selection = ctx.has_selection == true,
  }
end

local function sanitize_turns(turns)
  local out = {}
  for _, turn in ipairs(turns or {}) do
    local steps = {}
    for _, s in ipairs(turn.steps or {}) do
      steps[#steps + 1] = {
        kind = s.kind,
        id = s.id,
        name = s.name,
        label = s.label,
        summary = s.summary,
        status = s.status == "running" and "done" or s.status,
        text = s.text,
      }
    end
    local ctx_list = nil
    if type(turn.contexts) == "table" and #turn.contexts > 0 then
      ctx_list = {}
      for _, c in ipairs(turn.contexts) do
        ctx_list[#ctx_list + 1] = sanitize_ctx(c)
      end
    end
    out[#out + 1] = {
      user_text = turn.user_text,
      context = sanitize_ctx(turn.context),
      contexts = ctx_list,
      steps = steps,
      error = turn.error,
      status = (turn.status == "streaming" or turn.status == "running_tools") and "cancelled" or turn.status,
    }
  end
  return out
end

local function derive_title(session)
  local turns = session.turns or {}
  if #turns > 0 and type(turns[1].user_text) == "string" and turns[1].user_text ~= "" then
    local one_line = turns[1].user_text:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$")
    if #one_line > 64 then
      return one_line:sub(1, 61) .. "..."
    end
    return one_line
  end
  if session.ctx and session.ctx.relpath then
    return session.ctx.relpath
  end
  return "Untitled session"
end

function M.new_id()
  local ts = os.date("%Y%m%d-%H%M%S")
  local rand = math.random(1000, 9999)
  return string.format("%s-%04d", ts, rand)
end

function M.session_path(id, opts)
  local safe = tostring(id or ""):gsub("[^%w%-_]", "")
  if safe == "" then
    return nil
  end
  return get_storage_dir(opts) .. "/" .. safe .. ".json"
end

--- Save a session snapshot to disk (skips empty sessions with 0 turns).
function M.save(session, opts)
  opts = opts or (session and session.opts) or config.get()
  if opts.storage and opts.storage.enabled == false then
    return false
  end
  if not session or #(session.turns or {}) == 0 then
    return false
  end

  local dir = get_storage_dir(opts)
  ensure_dir(dir)

  local now = os.time()
  if not session.id or session.id == "" then
    session.id = M.new_id()
  end
  session.created_at = session.created_at or now
  session.updated_at = now
  session.title = derive_title(session)

  local record = {
    version = 1,
    id = session.id,
    title = session.title,
    root = (session.ctx and session.ctx.root) or "",
    model = config.resolve_model(opts),
    api_mode = session.api_mode or opts.api_mode or "auto",
    created_at = session.created_at,
    updated_at = session.updated_at,
    turn_count = #session.turns,
    ctx = sanitize_ctx(session.ctx),
    initial_ctx = sanitize_ctx(session._initial_ctx or session.ctx),
    messages = session.messages or {},
    turns = sanitize_turns(session.turns),
  }

  local ok_enc, encoded = pcall(vim.json.encode, record)
  if not ok_enc then
    return false, encoded
  end

  local path = M.session_path(session.id, opts)
  local tmp_path = path .. ".tmp"
  local f, err = io.open(tmp_path, "wb")
  if not f then
    return false, err
  end
  f:write(encoded)
  f:close()
  os.rename(tmp_path, path)

  M.prune(opts)
  return true, path
end

--- Load a full session record by ID.
function M.load(id, opts)
  local path = M.session_path(id, opts)
  if not path then
    return nil, "invalid session id"
  end
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err
  end
  local raw = f:read("*a")
  f:close()
  local ok_dec, decoded = pcall(vim.json.decode, raw)
  if not ok_dec or type(decoded) ~= "table" then
    return nil, "corrupt session file"
  end
  return decoded, nil
end

--- List persisted session summaries sorted newest-first.
function M.list(opts)
  opts = opts or config.get()
  local dir = get_storage_dir(opts)
  local files = list_json_files(dir)
  local items = {}

  for _, path in ipairs(files) do
    local f = io.open(path, "rb")
    if f then
      local raw = f:read("*a")
      f:close()
      local ok, data = pcall(vim.json.decode, raw)
      if ok and type(data) == "table" and data.id then
        items[#items + 1] = {
          id = data.id,
          title = data.title or "Untitled session",
          root = data.root or "",
          model = data.model or "",
          turn_count = data.turn_count or #(data.turns or {}),
          created_at = tonumber(data.created_at) or 0,
          updated_at = tonumber(data.updated_at) or 0,
          relpath = (type(data.ctx) == "table" and data.ctx.relpath) or "",
          path = path,
        }
      end
    end
  end

  table.sort(items, function(a, b)
    if a.updated_at ~= b.updated_at then
      return a.updated_at > b.updated_at
    end
    return tostring(a.id) > tostring(b.id)
  end)

  return items
end

--- Delete a persisted session by ID.
function M.delete(id, opts)
  local path = M.session_path(id, opts)
  if not path then
    return false
  end
  local ok = os.remove(path)
  return ok ~= nil
end

--- Keep at most `storage.max_sessions` files (removes oldest beyond limit).
function M.prune(opts)
  opts = opts or config.get()
  local max_sessions = (opts.storage and opts.storage.max_sessions) or 50
  if max_sessions <= 0 then
    return
  end
  local items = M.list(opts)
  if #items <= max_sessions then
    return
  end
  for i = max_sessions + 1, #items do
    pcall(os.remove, items[i].path)
  end
end

return M
