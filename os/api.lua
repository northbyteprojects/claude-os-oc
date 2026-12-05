-- Anthropic Messages API client: request body, streamed response assembly, usage/cost.
-- Raw HTTP (no SDK exists for OC Lua): POST /v1/messages with x-api-key and
-- anthropic-version: 2026-10-21, stream: true, adaptive thinking with an effort level,
-- automatic prompt caching (top-level cache_control), optional server-side refusal
-- fallbacks (beta server-side-fallback-2026-07-01, fallbacks: "default").
local json = require("json")
local http = require("http")
local api = {}

api.URL = "https://api.anthropic.com/v1/messages"
api.VERSION = "2026-10-21"
api.FALLBACK_BETA = "server-side-fallback-2026-07-01"

-- Prices in USD per million tokens: input, output, cache read. Cache writes (5 min) are
-- 1.25x input. Check https://www.anthropic.com/pricing; edit here if they change.
api.MODELS = {
  { id = "claude-opus-5-5", name = "Opus 5.5", price = { 4, 20, 0.20 }, fallbacks = true },
  { id = "claude-sonnet-5-5", name = "Sonnet 5.5", price = { 2, 10, 0.10 }, fallbacks = true },
  { id = "claude-haiku-5-5", name = "Haiku 5.5", price = { 0.10, 0.50, 0.01 }, fallbacks = false },
  { id = "claude-fable-5-2", name = "Fable 5.2", price = { 8, 40, 0.20 }, fallbacks = true },
}
api.EFFORTS = { "low", "medium", "high", "xhigh", "max" }

function api.model(id)
  for _, m in ipairs(api.MODELS) do if m.id == id then return m end end
  return { id = id, name = id, price = { 4, 20, 0.20 }, fallbacks = false }
end

function api.cost(model, u)
  local p = api.model(model).price
  return ((u.input or 0) * p[1] + (u.cache_write or 0) * p[1] * 1.25 + (u.cache_read or 0) * p[3]
    + (u.output or 0) * p[2]) / 1e6
end

-- o = { model, max_tokens, effort, show_thinking, fallbacks, system (encoded JSON array),
--       tools (encoded JSON array), messages (array of encoded message strings) }
-- Returns body, beta header value (or nil).
function api.body(o)
  local m = api.model(o.model)
  local fb = o.fallbacks and m.fallbacks
  local parts = {
    '{"model":', json.encode(o.model),
    ',"max_tokens":', string.format("%.0f", o.max_tokens),
    ',"stream":true',
    ',"thinking":{"type":"adaptive"', o.show_thinking and ',"display":"summarized"' or '', '}',
    ',"output_config":{"effort":', json.encode(o.effort or "high"), '}',
    ',"cache_control":{"type":"ephemeral"}',
  }
  if o.system then parts[#parts + 1] = ',"system":'; parts[#parts + 1] = o.system end
  if o.tools then parts[#parts + 1] = ',"tools":'; parts[#parts + 1] = o.tools end
  if fb then parts[#parts + 1] = ',"fallbacks":"default"' end
  parts[#parts + 1] = ',"messages":['
  parts[#parts + 1] = table.concat(o.messages, ",")
  parts[#parts + 1] = ']}'
  return table.concat(parts), fb and api.FALLBACK_BETA or nil
end

local function num(v) return type(v) == "number" and v or nil end

local function mergeUsage(dst, u)
  if type(u) ~= "table" then return end
  dst.input = num(u.input_tokens) or dst.input
  dst.output = num(u.output_tokens) or dst.output
  dst.cache_write = num(u.cache_creation_input_tokens) or dst.cache_write
  dst.cache_read = num(u.cache_read_input_tokens) or dst.cache_read
end

-- Final, sendable copy of a streamed block (drops our private _fields).
local function finalize(b)
  local out = json.object({})
  for k, v in pairs(b) do
    if type(k) == "string" and k:sub(1, 1) ~= "_" then out[k] = v end
  end
  if b.type == "text" then
    out.text = table.concat(b._parts)
  elseif b.type == "thinking" then
    out.thinking = table.concat(b._parts)
    out.signature = table.concat(b._sig)
  elseif b.type == "tool_use" then
    local s = table.concat(b._json)
    if s == "" then
      out.input = json.object({})
    else
      local ok, v = pcall(json.decode, s)
      if ok and type(v) == "table" and getmetatable(v) == json.object_mt then
        out.input = v
      else
        out.input = json.object({})
        b._bad = s -- answered with an INVALID_JSON error result
      end
    end
  end
  return out
end

-- Text accumulated so far in a streaming block (for the screen).
function api.partial(b)
  if b._parts then
    if b._cache_n ~= #b._parts then
      b._cache = table.concat(b._parts)
      b._parts = { b._cache }
      b._cache_n = 1
    end
    return b._cache or ""
  end
  if b._json then return table.concat(b._json) end
  return ""
end

-- Runs one streamed request. Call from a task coroutine.
-- cb.wait()        yields to the app's scheduler (called while waiting for data)
-- cb.cancelled()   true when the user pressed Ctrl+C
-- cb.event(kind, idx, block) kind = "start" | "delta" | "stop" | "message" | "usage"
-- Returns r:
--   r.ok, r.content (finalized blocks), r.raw (streamed blocks, with _bad), r.stop_reason,
--   r.stop_details, r.usage, r.model, r.id
--   or r.ok=false, r.status (HTTP code or nil), r.err, r.retry_after, r.kind
--   ("http" | "net" | "stream" | "cancel" | "stall"), r.partial (blocks so far)
function api.stream(key, body, beta, cb)
  local headers = { ["x-api-key"] = key, ["anthropic-version"] = api.VERSION,
    ["content-type"] = "application/json", ["accept"] = "text/event-stream" }
  if beta then headers["anthropic-beta"] = beta end
  local t0 = computer.uptime()
  local req, err = http.request(api.URL, body, headers, "POST")
  if not req then return { ok = false, kind = "net", err = err } end
  local bytes = #body
  body = nil

  -- wait for the response headers
  while true do
    local ok, perr = req:poll()
    if ok then break end
    if ok == nil then
      local code = req:response() or http.statusFromError(perr)
      local ra = tonumber(req:header("retry-after") or "")
      local rid = req:header("request-id")
      req:close()
      return { ok = false, kind = code and "http" or "net", status = code, err = perr, retry_after = ra, request_id = rid }
    end
    if cb.cancelled() then req:close(); return { ok = false, kind = "cancel", err = "cancelled" } end
    if computer.uptime() - t0 > 600 then req:close(); return { ok = false, kind = "stall", err = "no response in 10 min" } end
    cb.wait()
  end
  local code = req:response()
  local r = { ok = true, blocks = {}, usage = {}, request_id = req:header("request-id") }
  local blocks = r.blocks
  local streamErr

  local parser = http.sse(function(ev, data)
    if ev == "ping" then return end
    local ok, d = pcall(json.decode, data)
    if not ok or type(d) ~= "table" then
      streamErr = "bad event data: " .. tostring(d)
      return
    end
    local t = d.type
    if t == "content_block_delta" then
      local b = blocks[(d.index or 0) + 1]
      local dl = d.delta
      if not b or type(dl) ~= "table" then return end
      if dl.type == "text_delta" then b._parts[#b._parts + 1] = dl.text
      elseif dl.type == "thinking_delta" then b._parts[#b._parts + 1] = dl.thinking
      elseif dl.type == "signature_delta" then b._sig[#b._sig + 1] = dl.signature
      elseif dl.type == "input_json_delta" then b._json[#b._json + 1] = dl.partial_json
      elseif dl.type == "citations_delta" then
        b.citations = b.citations or json.array({})
        b.citations[#b.citations + 1] = dl.citation
      end
      cb.event("delta", d.index + 1, b)
    elseif t == "content_block_start" then
      local b = d.content_block
      if type(b) ~= "table" then return end
      if b.type == "text" then b._parts = { b.text or "" }
      elseif b.type == "thinking" then b._parts = { b.thinking or "" }; b._sig = { b.signature or "" }
      elseif b.type == "tool_use" then b._json = {} end
      blocks[(d.index or 0) + 1] = b
      cb.event("start", d.index + 1, b)
    elseif t == "content_block_stop" then
      local b = blocks[(d.index or 0) + 1]
      if b then b._done = true; cb.event("stop", d.index + 1, b) end
    elseif t == "message_start" then
      local m = d.message or {}
      r.id, r.model = m.id, m.model
      mergeUsage(r.usage, m.usage)
      cb.event("message", 0, m)
    elseif t == "message_delta" then
      local dl = d.delta or {}
      if dl.stop_reason and dl.stop_reason ~= json.null then r.stop_reason = dl.stop_reason end
      if dl.stop_details and dl.stop_details ~= json.null then r.stop_details = dl.stop_details end
      mergeUsage(r.usage, d.usage)
      cb.event("usage", 0, r.usage)
    elseif t == "message_stop" then
      r.stopped = true
    elseif t == "error" then
      local e = d.error or {}
      streamErr = tostring(e.type) .. ": " .. tostring(e.message)
      r.error_type = e.type
    end
  end)

  local last = computer.uptime()
  while true do
    local data, rerr = req:read()
    if data == nil then
      if rerr then streamErr = streamErr or ("read: " .. rerr) end
      break
    end
    if data ~= "" then
      bytes = bytes + #data
      parser:feed(data)
      last = computer.uptime()
      if streamErr then break end
    else
      if computer.uptime() - last > 180 then streamErr = "stalled: no data for 180 s"; r.kind = "stall"; break end
    end
    if cb.cancelled() then req:close(); r.ok = false; r.kind = "cancel"; r.err = "cancelled"; r.partial = blocks; return r end
    cb.wait()
  end
  parser:finish()
  req:close()
  r.seconds = computer.uptime() - t0
  r.status = code
  if streamErr or not r.stopped then
    r.ok = false
    r.kind = r.kind or "stream"
    r.err = streamErr or "stream ended early"
    r.partial = blocks
    return r
  end
  r.content = {}
  for i = 1, #blocks do
    local b = blocks[i]
    if b then
      local f = finalize(b)
      local skip = f.type == "text" and f.text == ""
      if not skip then r.content[#r.content + 1] = f end
      b._final = f
    end
  end
  return r
end

-- After a server-side fallback, blocks of these types before the last "fallback" block
-- must not be echoed back (model-migration guide, "Echoing fallback turns back").
function api.echoable(content)
  local last
  for i, b in ipairs(content) do if b.type == "fallback" then last = i end end
  if not last then return content end
  local out = {}
  for i, b in ipairs(content) do
    local t = b.type
    local drop = i < last and (t == "thinking" or t == "redacted_thinking" or t == "tool_use"
      or (t ~= "text" and t ~= "fallback" and t ~= "server_tool_use" and not t:find("_result$")))
    if not drop then out[#out + 1] = b end
  end
  return out
end

return api
