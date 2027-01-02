-- client.lua — a client for the disk manager protocol, for the MAME tests
--
-- PROTOCOL.md defines the frames and the requests.
--
-- Called with a table:
--
--   write(s)       Sends bytes to the ROM.
--   now()          The emulated time in seconds.
--   check(ok, fmt, ...)  Records a check.
--
-- Returns a table of functions.  The ones that wait must be called from the
-- coroutine that step() resumes.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local o = ...
local now, check = o.now, o.check

local M = { progress = {}, junk = 0, seq = math.random(0, 0xFFFF) }

M.STATUS = {
  OK = 0x00, BAD_FRAME = 0x01, UNKNOWN_COMMAND = 0x02, BAD_REQUEST = 0x03,
  NO_SESSION = 0x04, BAD_VERSION = 0x05, UNSUPPORTED = 0x06, SUSPENDED = 0x07,
  NOT_SUSPENDED = 0x08, NO_DRIVE = 0x10,
  OUT_OF_RANGE = 0x11, DRIVE_ERROR = 0x20, DRIVE_TIMEOUT = 0x21,
  DRIVE_ABSENT = 0x23,
}
M.TYPE = {
  HELLO = 0x01, NOP = 0x02, IDENTIFY = 0x03, READ = 0x04, WRITE = 0x05,
  FLUSH = 0x06, WRITE_TEST = 0x07, VERIFY_TEST = 0x08, BYE = 0x09,
  GET_CAPS = 0x0A, LIST_DRIVES = 0x0B, SUSPEND = 0x0C, RESUME = 0x0D,
  REBOOT = 0x0E, DRIVE_COMMAND = 0x0F,
  FORMAT_TRACK = 0x10, COPY_TRACK = 0x11,
}
local STATUS_NAME = {}
for k, v in pairs(M.STATUS) do STATUS_NAME[v] = k end
function M.status_name(s) return STATUS_NAME[s] or string.format("0x%02X", s) end

-- ---------------------------------------------------------------------------
-- Frames
-- ---------------------------------------------------------------------------

local T = {}
for i = 0, 255 do
  local c = i
  for _ = 1, 8 do c = c & 1 ~= 0 and c >> 1 ~ 0xEDB88320 or c >> 1 end
  T[i] = c
end

local function crc32(s)
  local c = 0xFFFFFFFF
  for i = 1, #s do c = c >> 8 ~ T[(c ~ s:byte(i)) & 0xFF] end
  return c ~ 0xFFFFFFFF
end

local function crc16(s)
  local c = 0xFFFF
  for i = 1, #s do
    c = c ~ s:byte(i) << 8
    for _ = 1, 8 do c = (c & 0x8000 ~= 0 and c << 1 ~ 0x1021 or c << 1) & 0xFFFF end
  end
  return c
end

assert(crc16("123456789") == 0x29B1 and crc32("123456789") == 0xCBF43926)

function M.frame(type, seq, payload)
  local h = string.pack(">BBI2BBI2", 0xA5, type, seq, 0, 0, #payload)
            .. ("\0"):rep(6)
  return h .. string.pack(">I2", crc16(h)) .. payload
         .. (#payload > 0 and string.pack(">I4", crc32(payload)) or "")
end

-- Bytes from the ROM, and the frame they are part of.
local buffer = {}
local got                               -- a complete frame, for wait_frame
local waiter                            -- the coroutine that waits for it

local function take_frame()
  local s = table.concat(buffer)
  buffer = { s }
  while true do
    local at = s:find("\xA5", 1, true)
    if not at then
      M.junk = M.junk + #s
      buffer = {}
      return
    end
    if at > 1 then M.junk = M.junk + at - 1 s = s:sub(at) buffer = { s } end
    if #s < 16 then return end
    local type, seq, status, flags, len = string.unpack(">BI2BBI2", s, 2)
    if crc16(s:sub(1, 14)) ~= string.unpack(">I2", s, 15) or len % 4 ~= 0 then
      check(false, "the ROM sent a header with a bad CRC or length")
      s = s:sub(2)
      buffer = { s }
    else
      local size = 16 + len + (len > 0 and 4 or 0)
      if #s < size then return end
      local payload = s:sub(17, 16 + len)
      if len > 0 and crc32(payload) ~= string.unpack(">I4", s, 17 + len) then
        check(false, "the ROM sent a payload with a bad CRC")
      end
      if flags ~= 0 or s:sub(9, 14) ~= ("\0"):rep(6) then
        check(false, "the ROM sent reserved fields that aren't 0")
      end
      buffer = { s:sub(size + 1) }
      return { type = type, seq = seq, status = status, payload = payload,
               raw = s:sub(1, size), at = now() }
    end
  end
end

-- A response that isn't complete is dropped when no byte has arrived for a second.  or-dm drops one that isn't
-- complete within T_PAYLOAD.  The computer was reset while it sent it.
local T_DROP = 1
local count, last = 0, 0
function M.byte(b)
  if now() - last > T_DROP then buffer, count = {}, 0 end
  last = now()
  buffer[#buffer + 1] = string.char(b)
  count = count + 1
  if count % 4 ~= 0 then return end     -- every frame is a multiple of 4
  local f = take_frame()
  if not f then return end
  if f.type == 0xFF then
    M.progress[#M.progress + 1] = f
    return
  end
  got = f
  if waiter then M.step() end
end

-- Resumes the test.  Called for each frame of the machine's video, and as a
-- response's last byte arrives, so the client takes no time to send its next
-- request.
local running = false
function M.step()
  if running or M.finished or not M.thread then return end
  running = true
  local ok, err = coroutine.resume(M.thread)
  running = false
  if not ok then print("FAIL " .. tostring(err)) M.failed = true end
  if coroutine.status(M.thread) == "dead" then M.finished = true end
end

function M.wait(seconds)
  local til = now() + seconds
  while now() < til do coroutine.yield() end
end

-- The next response, or nil after the timeout.
function M.response(timeout)
  local til = now() + timeout
  waiter = true
  while not got and now() < til do coroutine.yield() end
  waiter = false
  local f = got
  got = nil
  return f
end

-- ---------------------------------------------------------------------------
-- Requests
-- ---------------------------------------------------------------------------

-- Sends a request and returns its response.  The time allowed restarts at each
-- PROGRESS, as in the protocol.  o.seq repeats a SEQ.
function M.request(type, payload, opt)
  opt = opt or {}
  payload = payload or ""
  if not opt.seq then M.seq = (M.seq + 1) & 0xFFFF end
  local seq = opt.seq or M.seq
  M.progress = {}
  got = nil
  local start = now()
  o.write(M.frame(type, seq, payload))
  local limit = opt.timeout or 10
  local seen, last = 0, now()
  while true do
    local f = M.response(0.05)
    if f then
      f.time = f.at - start
      if f.type ~= type | 0x80 or f.seq ~= seq then
        check(false, "a response has type 0x%02X and SEQ %d", f.type, f.seq)
      end
      return f
    end
    if #M.progress > seen then
      seen, last = #M.progress, now()
      local p = M.progress[seen]
      if p.seq ~= seq or #p.payload ~= 12 or p.payload:byte(1) ~= 2
         or p.status ~= 0 then
        check(false, "PROGRESS isn't for the request")
      end
    end
    if now() - last > limit then
      return { status = -1, payload = "", time = now() - start }
    end
  end
end

function M.address(track, sector, side, number)
  return string.pack(">I2BBI2I2", track, side or 0, number or 0, sector, 0)
end

-- A sector range.  r has track, sector, count and optionally option, size,
-- side and number.
function M.range(drive, r)
  return string.pack(">BBI2I4", drive, r.option or 0, r.size or 256, r.count)
         .. M.address(r.track, r.sector, r.side, r.number)
end

function M.pattern(seed, mask)
  local x, out = seed, {}
  for i = 1, 64 do
    x = (x ~ x << 13) & 0xFFFFFFFF
    x = x ~ x >> 17
    x = (x ~ x << 5) & 0xFFFFFFFF
    out[i] = string.pack(">I4", x ~ mask)
  end
  return table.concat(out)
end

function M.test_request(drive, r, seed, mask)
  r.option = r.option or 2
  local params = string.pack(">I4I4", seed, mask)
  return M.range(drive, r) .. string.pack(">I2I2", #params, 0) .. params
end

-- A SUSPEND request.  r has mode, slot, offset, resume, reboot and restore.
function M.suspend(r)
  local function field(s) return string.pack(">I2I2", #s, 0) .. s .. ("\0"):rep(-#s % 4) end
  return string.pack(">BBI2I4", r.mode or 0, r.slot or 0, 0, r.offset)
         .. field(r.resume) .. field(r.reboot) .. field(r.restore)
end

function M.drive_command(drive, text, timeout)
  return string.pack(">BBI2I2I2", drive, 0, timeout or 30, #text, 0) .. text
         .. ("\0"):rep(-#text % 4)
end

-- The reply to DRIVE_COMMAND.
function M.reply(f)
  if #f.payload < 4 then return "" end
  return f.payload:sub(5, 4 + string.unpack(">I2", f.payload))
end

-- The fields of a drive's failure.
function M.failure(f)
  local p = f.payload
  if #p < 12 then return { message = "" } end
  local failed, done, elapsed, retries, len = string.unpack(">BI2I2I2I2", p, 4)
  return { failed = failed, done = done, elapsed = elapsed, retries = retries,
           message = p:sub(13, 12 + len) }
end

function M.bit(bitmap, n)
  return bitmap:byte(n // 8 + 1) >> n % 8 & 1 == 1
end

return M
