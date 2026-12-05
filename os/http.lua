-- HTTP over the internet card, plus a Server-Sent Events parser.
--
-- What the card does (read from OpenComputers 1.12.71 InternetCard.HTTPRequest):
--   request(url, body, headers, method) returns a handle at once; the request runs on a
--   background thread. finishConnect() is false until the response headers are in, then
--   true; it raises the connection error if there was one. read(n) returns "" while no
--   data is buffered yet, nil at end of stream, and at most maxReadBuffer (2048) bytes.
--   For HTTP status >= 400 Java's getInputStream() throws, so finishConnect() raises
--   "Server returned HTTP response code: N ..." and the error body is NOT readable, but
--   response() still returns code, message and headers. read and finishConnect are not
--   direct calls: each takes one server tick. The POST body is written with the JVM's
--   default charset, so json.lua sends pure ASCII.
local http = {}

local function internet()
  local a = component.list("internet")()
  if not a then return nil, "no internet card" end
  return a
end

-- Starts a request. Returns a request object or nil, err.
function http.request(url, body, headers, method)
  local net, err = internet()
  if not net then return nil, err end
  local ok, h, reason = pcall(component.invoke, net, "request", url, body, headers, method)
  if not ok then return nil, tostring(h) end
  if not h then return nil, tostring(reason or "request failed") end
  return setmetatable({ h = h, url = url }, { __index = http.Req })
end

http.Req = {}
local Req = http.Req

-- Polls once. Returns true when connected, false while waiting, nil, err on failure.
function Req:poll()
  local ok, res = pcall(self.h.finishConnect)
  if ok then return res and true or false end
  self.err = tostring(res)
  return nil, self.err
end

-- code, message, headers (headers: name -> {values...}); nil before the response is in.
function Req:response()
  local ok, code, msg, headers = pcall(self.h.response)
  if ok and code then return code, msg, headers end
  return nil
end

function Req:header(name)
  local _, _, headers = self:response()
  if not headers then return nil end
  name = name:lower()
  for k, v in pairs(headers) do
    if type(k) == "string" and k:lower() == name then
      if type(v) == "table" then return v[1] end
      return v
    end
  end
end

-- "" = nothing yet, string = data, nil = end of stream; nil, err on error.
function Req:read()
  local ok, data = pcall(self.h.read, 2048)
  if not ok then return nil, tostring(data) end
  return data
end

function Req:close() pcall(self.h.close) end

-- Pulls out the status code from the card's error text when finishConnect failed.
function http.statusFromError(err)
  return tonumber(tostring(err):match("response code: (%d+)"))
end

-- Simple blocking GET/POST for small responses (setup's key check). `wait` is called
-- between polls and should yield (kernel.sleep). Returns code, body, err.
function http.fetch(url, body, headers, method, wait, timeout)
  local req, err = http.request(url, body, headers, method)
  if not req then return nil, nil, err end
  local deadline = computer.uptime() + (timeout or 30)
  while true do
    local ok, perr = req:poll()
    if ok then break end
    if ok == nil then
      local code = req:response() or http.statusFromError(perr)
      req:close()
      return code, nil, perr
    end
    if computer.uptime() > deadline then req:close(); return nil, nil, "timeout" end
    wait(0.05)
  end
  local code = req:response()
  local buf = {}
  while true do
    local data, rerr = req:read()
    if data == nil then
      if rerr then req:close(); return code, table.concat(buf), rerr end
      break
    end
    if data ~= "" then buf[#buf + 1] = data else wait(0.05) end
    if computer.uptime() > deadline then req:close(); return code, table.concat(buf), "timeout" end
  end
  req:close()
  return code, table.concat(buf)
end

-------------------------------------------------------------------- SSE
-- p = http.sse(function(event, data) ... end); p:feed(chunk) ... ; p:finish()
-- Handles \n and \r\n line ends, chunks split anywhere, multi-line data, comments.
-- Uses plain finds only (OC's pattern engine is slow on strings of 500+ bytes).
function http.sse(onEvent)
  local p = { rest = "", event = nil, data = nil, n = 0 }
  function p:line(l)
    if l:sub(-1) == "\r" then l = l:sub(1, -2) end
    if l == "" then
      if self.data then
        self.n = self.n + 1
        onEvent(self.event or "message", self.data)
      end
      self.event, self.data = nil, nil
      return
    end
    if l:sub(1, 1) == ":" then return end
    local c = l:find(":", 1, true)
    local field, value
    if c then
      field, value = l:sub(1, c - 1), l:sub(c + 1)
      if value:sub(1, 1) == " " then value = value:sub(2) end
    else
      field, value = l, ""
    end
    if field == "event" then self.event = value
    elseif field == "data" then
      self.data = self.data and (self.data .. "\n" .. value) or value
    end
  end
  function p:feed(chunk)
    local s = self.rest .. chunk
    local i = 1
    while true do
      local j = s:find("\n", i, true)
      if not j then break end
      self:line(s:sub(i, j - 1))
      i = j + 1
    end
    self.rest = s:sub(i)
  end
  function p:finish()
    if self.rest ~= "" then self:line(self.rest); self.rest = "" end
    self:line("")
  end
  return p
end

return http
