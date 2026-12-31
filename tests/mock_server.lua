-- Pure LuaJIT minimal local OpenAI-compatible SSE mock HTTP server for end-to-end tests.
-- Usage: luajit tests/mock_server.lua [port]

local ffi = require("ffi")

ffi.cdef([[
  typedef unsigned short sa_family_t;
  struct in_addr { uint32_t s_addr; };
  struct sockaddr_in {
    sa_family_t sin_family;
    uint16_t sin_port;
    struct in_addr sin_addr;
    uint8_t sin_zero[8];
  };
  int socket(int domain, int type, int protocol);
  int setsockopt(int sockfd, int level, int optname, const void *optval, uint32_t optlen);
  int bind(int sockfd, const void *addr, uint32_t addrlen);
  int listen(int sockfd, int backlog);
  int accept(int sockfd, void *addr, uint32_t *addrlen);
  int getsockname(int sockfd, void *addr, uint32_t *addrlen);
  long read(int fd, void *buf, size_t count);
  long write(int fd, const void *buf, size_t count);
  int close(int fd);
  uint16_t htons(uint16_t hostshort);
  uint16_t ntohs(uint16_t netshort);
  uint32_t htonl(uint32_t hostlong);
]])

local AF_INET = 2
local SOCK_STREAM = 1
local SOL_SOCKET = 1
local SO_REUSEADDR = 2

local sfd = ffi.C.socket(AF_INET, SOCK_STREAM, 0)
assert(sfd >= 0, "socket() failed")

local opt = ffi.new("int[1]", 1)
ffi.C.setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, opt, ffi.sizeof(opt))

local addr = ffi.new("struct sockaddr_in")
addr.sin_family = AF_INET
addr.sin_port = ffi.C.htons(tonumber(arg[1]) or 0)
addr.sin_addr.s_addr = ffi.C.htonl(0x7F000001) -- 127.0.0.1

assert(ffi.C.bind(sfd, addr, ffi.sizeof(addr)) == 0, "bind() failed")
assert(ffi.C.listen(sfd, 16) == 0, "listen() failed")

local bound = ffi.new("struct sockaddr_in")
local blen = ffi.new("uint32_t[1]", ffi.sizeof(bound))
assert(ffi.C.getsockname(sfd, bound, blen) == 0, "getsockname() failed")
io.write(tostring(ffi.C.ntohs(bound.sin_port)) .. "\n")
io.flush()

local function write_all(fd, data)
  local offset = 0
  local total = #data
  local ptr = ffi.cast("const char *", data)
  while offset < total do
    local n = tonumber(ffi.C.write(fd, ptr + offset, total - offset))
    if not n or n <= 0 then
      break
    end
    offset = offset + n
  end
end

local function read_http_request(fd)
  local chunks = {}
  local buf = ffi.new("char[4096]")
  local content_len = nil
  local header_end = nil
  local raw = ""

  while true do
    local n = tonumber(ffi.C.read(fd, buf, 4096))
    if not n or n <= 0 then
      break
    end
    chunks[#chunks + 1] = ffi.string(buf, n)
    raw = table.concat(chunks)

    if not header_end then
      local s, e = raw:find("\r\n\r\n", 1, true)
      if s then
        header_end = e
        local cl = raw:sub(1, s):lower():match("content%-length:%s*(%d+)")
        content_len = tonumber(cl) or 0
      end
    end

    if header_end and (#raw - header_end) >= content_len then
      break
    end
  end

  local first_line = raw:match("^([^\r\n]+)") or ""
  local path = first_line:match("^%S+%s+(%S+)") or "/"
  local body = header_end and raw:sub(header_end + 1, header_end + (content_len or 0)) or ""
  return path, body
end

while true do
  local cfd = ffi.C.accept(sfd, nil, nil)
  if cfd >= 0 then
    local path, body = read_http_request(cfd)

    if path:sub(1, 9) == "/v1/error" then
      local resp_body = '{"error":{"message":"Invalid API key"}}'
      local resp = table.concat({
        "HTTP/1.1 401 Unauthorized",
        "Content-Type: application/json",
        "Content-Length: " .. tostring(#resp_body),
        "Connection: close",
        "",
        resp_body,
      }, "\r\n")
      write_all(cfd, resp)
    else
      local has_tool = body:find('"role":"tool"', 1, true) ~= nil
      local header = table.concat({
        "HTTP/1.1 200 OK",
        "Content-Type: text/event-stream",
        "Cache-Control: no-cache",
        "Connection: close",
        "",
        "",
      }, "\r\n")
      write_all(cfd, header)

      if not has_tool then
        local events = {
          'data: {"choices":[{"delta":{"reasoning_content":"Let me inspect the helper file."}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_read_1","type":"function","function":{"name":"read_file","arguments":"{\\"path\\":"}}]}}]}\n\n',
          'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"helper.lua\\",\\"start_line\\":1,\\"end_line\\":10}"}}]},"finish_reason":"tool_calls"}]}\n\n',
          "data: [DONE]\n\n",
        }
        for _, ev in ipairs(events) do
          write_all(cfd, ev)
        end
      else
        local found_secret = body:find("MAGIC_VALUE = 42", 1, true) ~= nil
        local ans = found_secret and "`MAGIC_VALUE = 42`." or "something unknown."
        local events = {
          'data: {"choices":[{"delta":{"content":"The helper module defines "}}]}\n\n',
          'data: {"choices":[{"delta":{"content":"' .. ans .. '"}}]}\n\n',
          'data: {"choices":[{"delta":{"content":"\\n\\n```lua\\nreturn 42\\n```"}}]}\n\n',
          'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n',
          "data: [DONE]\n\n",
        }
        for _, ev in ipairs(events) do
          write_all(cfd, ev)
        end
      end
    end

    ffi.C.close(cfd)
  end
end
