-- rbcp_dev_link.lua — a fake RBCP device for MAME whose pipes are joined to
-- files, for run_pc.py to relay to and from the client.
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
--
-- The device half is rbcp_dev_disk.lua's, without its fault injection.  It
-- serves the image from a RAM slot, so every byte it writes stays in the image
-- after command-response mode ends, and SLOT_POKE writes into the image.
--
-- The files are in RBCP_LINK:
--   to_amiga         bytes from the client, appended by the relay.
--                    PIPE_READ on pipe 1 returns them.
--   to_amiga.read    how many of them the Amiga has read, written here
--   from_amiga       bytes from the Amiga, appended here by PIPE_WRITE on
--                    pipe 0
--   from_amiga.sent  how many of them the relay has passed to the client
--   stop             ends the run when it appears
--   df0              changes the disk in DF0 when it appears: a path to load,
--                    nothing to remove the disk, or "create " and a path for
--                    a new unformatted disk.  It is removed, and df0.done
--                    written, once the change is made.
--   poke             writes into the served image when it appears, as
--                    `onerom control poke live` does: a hex offset into the
--                    image, then hex bytes, for example "3FAF7 DE AD BE EF".
--                    It is removed, and poke.done written, once the bytes are
--                    written.
--
-- A PIPE_WRITE fails while 3072 bytes are waiting for the relay, as it does
-- on One ROM when channel 0 is full.  The relay holds the client back to
-- 512 bytes waiting for the Amiga, the size of channel 1.
--
-- The 16-bit bus shapes the addresses the tap receives:
--   * the tap receives the even CPU address of a word, never a byte address
--   * one command byte is two CPU address bytes, so a command byte is bits 1
--     to 8 of the offset into the image, and the command page bits 9 up
--   * slot byte N is at CPU address base + (N xor 1), so a word read at an
--     even image offset I returns slot bytes I + 1 and I, high byte first

-- The tap covers the whole 512 KB socket.  A 256 KB build appears twice in it.
local ROM_BASE  = 0xF80000
-- This must match rbcp_config.s.
local CMD_ABS   = 0xFFFE00
local KNOCK     = { 0x21, 0x52, 0x42, 0x43, 0x50, 0x21 }

local DEBUG     = os.getenv("RBCP_DEBUG") ~= nil

-- Pipe 0 runs from the host to the device and pipe 1 the other way, as on
-- One ROM.
local PIPE_OUT   = 0
local PIPE_IN    = 1
local PIPE_COUNT = 2
local PIPE_CAP   = 255
local OUT_CHANNEL = 3072

-- The RAM slots.  The image is served from SERVED.  The others start as 0.
local SLOTS  = 3
local SERVED = 1

local LINK = os.getenv("RBCP_LINK")
if LINK == nil then error("RBCP_LINK is not set — use run_pc.py") end

-- ---------------------------------------------------------------------------
-- Dirty chip RAM, as in rbcp_dev_disk.lua
-- ---------------------------------------------------------------------------
local COLOR00    = 0xDFF180
local COL_YELLOW = 0x0FF0
local DIRTY_LOW  = 0x001000
local DIRTY_HIGH = 0x05FFFF
local DIRTY      = os.getenv("RBCP_DIRTY") or "count"
local dirty_byte
if DIRTY == "count" then
  dirty_byte = function(addr) return 0xFF - (addr % 255) end
elseif DIRTY ~= "off" then
  local b = tonumber(DIRTY, 16)
  if b == nil or b < 0 or b > 0xFF then
    error("RBCP_DIRTY is count, off, or a hex byte, for example FF")
  end
  dirty_byte = function() return b end
end
local dirtied = false

local mem = manager.machine.devices[":maincpu"].spaces["program"]

local function now() return manager.machine.time:as_double() end
local function log(fmt, ...) print("[dev] " .. string.format(fmt, ...)) end

-- ===========================================================================
-- The files
-- ===========================================================================

local in_file = assert(io.open(LINK .. "/to_amiga", "rb"))
local out_file = assert(io.open(LINK .. "/from_amiga", "ab"))
local in_off = 0                        -- bytes of to_amiga read so far
local in_read = 0                       -- of those, the bytes the Amiga read
local in_read_told = 0
local out_total = 0                     -- bytes the Amiga has written
local out_sent = 0                      -- of those, the bytes the relay sent

-- Writes a count for the relay.  The rename means it never reads half a file.
local function put_count(name, n)
  local f = assert(io.open(LINK .. "/" .. name .. ".tmp", "wb"))
  f:write(tostring(n))
  f:close()
  assert(os.rename(LINK .. "/" .. name .. ".tmp", LINK .. "/" .. name))
end

local function get_count(name)
  local f = io.open(LINK .. "/" .. name, "rb")
  if f == nil then return nil end
  local n = tonumber(f:read("a") or "")
  f:close()
  return n
end

-- ===========================================================================
-- The served image
-- ===========================================================================

-- MAME's copy of the socket, in CPU byte order.  The image's initial PC
-- places it: $FC0000 for a 256 KB build, $F80000 for 512 KB.
local region = manager.machine.memory.regions[":kickstart"]
if region == nil then error("MAME has no :kickstart region") end
local PC0 = (region:read_u8(4) << 24) | (region:read_u8(5) << 16)
            | (region:read_u8(6) << 8) | region:read_u8(7)
local IMG = 0x1000000 - (PC0 & 0xFC0000)
if IMG ~= 0x40000 and IMG ~= 0x80000 then
  error(string.format("the image's initial PC $%08X is not in a 256 or 512 KB ROM", PC0))
end
local I_CMD = CMD_ABS - (0x1000000 - IMG)

-- Each slot's bytes, as changes to what it started with.
local slot = {}
for n = 0, SLOTS - 1 do slot[n] = {} end

local function slot_byte(n, o)
  local v = slot[n][o]
  if v then return v end
  if n == SERVED then return region:read_u8(o ~ 1) end
  return 0
end

-- ===========================================================================
-- The device
-- ===========================================================================

local dev = {
  cmd_resp = false,
  knock_at = 0,
  knocked  = false,
  group    = nil,
  cmd      = nil,
  args     = {},
  want     = 0,
  page     = nil,                       -- the command page, in command-response mode
  bch      = nil,                       -- the back-channel region's slot offset
  size     = 0,
  complete = nil,                       -- complete and status-OK, from ENTER_CMD_RESP
  ok       = nil,
}

-- `inq` holds what the client has sent and the Amiga has not read, from
-- `inpos` on.  `outq` collects the Amiga's PIPE_WRITEs until the end of the
-- frame.
local pipe = { inq = "", inpos = 1, outq = {}, failed = 0 }

local function in_waiting() return #pipe.inq - pipe.inpos + 1 end

local function take_input()
  in_file:seek("set", in_off)
  local s = in_file:read(4096)
  if s then
    in_off = in_off + #s
    pipe.inq = pipe.inq:sub(pipe.inpos) .. s
    pipe.inpos = 1
  end
end

local ARGS = {                          -- [group][cmd] = argument count
  [0x00] = { [0x00] = 0, [0x01] = 9, [0x02] = 0, [0x03] = 0, [0x06] = 9 },
  [0x01] = { [0x03] = 0, [0x04] = 0, [0x05] = 0, [0x06] = 0 },
  [0x02] = { [0x00] = 5 },
  [0x04] = { [0x00] = 0, [0x01] = 1, [0x02] = 6, [0x03] = 2 },
  [0xAA] = { [0xAA] = 0 },
}

local function served(o, v) slot[SERVED][o] = v & 0xFF end

local function put_data(i, v)
  if 8 + i < dev.size then served(dev.bch + 8 + i, v) end
end

local function put_string(i, s)
  for n = 1, #s do put_data(i + n - 1, s:byte(n)) end
  put_data(i + #s, 0)
end

-- The command processing sequence.  It runs between two bus cycles, so the
-- Disk Manager ROM never reads it part done.
local function answer(ok)
  local b = dev.bch
  local token = ((slot_byte(SERVED, b + 2) | (slot_byte(SERVED, b + 3) << 8)) + 1) & 0xFFFF
  served(b + 2, token)
  served(b + 3, token >> 8)
  served(b + 0, dev.group)
  served(b + 1, dev.cmd)
  served(b + 5, ok and dev.ok or ~dev.ok)
  served(b + 4, dev.complete)
end

local resets = 0

local function pipe_read(a)
  local want = a[1] == 0 and 256 or a[1]
  if a[2] ~= PIPE_IN or 8 + 8 + want > dev.size then answer(false) return end
  if in_waiting() < want then take_input() end
  local n = math.min(want, in_waiting())
  for i = 0, n - 1 do put_data(8 + i, pipe.inq:byte(pipe.inpos + i)) end
  pipe.inpos = pipe.inpos + n
  in_read = in_read + n
  put_data(0, n == want and (want & 0xFF) or n)
  put_data(1, n == want and 0x02 or 0)
  local left = in_waiting()
  put_data(2, left > 0xFF and 0xFF or left)
  for i = 3, 7 do put_data(i, 0) end
  answer(true)
end

local function pipe_write(a)
  local n = a[6]
  if a[5] ~= PIPE_OUT or n < 1 or n > 4 then answer(false) return end
  if out_total + n - out_sent > OUT_CHANNEL then
    pipe.failed = pipe.failed + 1
    answer(false)
    return
  end
  out_total = out_total + n
  pipe.outq[#pipe.outq + 1] = string.char(table.unpack(a, 1, n))
  answer(true)
end

-- ENTER_CMD_RESP, with the argument checks rbcp.md defines.
-- ENTER_CMD_RESPs whose complete or status-OK value equals the byte already
-- at progress or response, which spec/rbcp.md forbids the host to send.
local bad_enter = 0

local function enter(a)
  local page = a[1] | (a[2] << 8)
  local bch = a[3] | (a[4] << 8) | (a[5] << 16)
  local size = a[6] | (a[7] << 8)
  local held_p, held_r = slot_byte(SERVED, bch + 4), slot_byte(SERVED, bch + 5)
  if a[8] == held_p or a[9] == held_r or a[8] == 0xAA or a[9] == 0xAA then
    bad_enter = bad_enter + 1
    log("FAIL ENTER_CMD_RESP complete $%02X status-OK $%02X, the region holds $%02X $%02X",
        a[8], a[9], held_p, held_r)
  end
  if a[8] == 0xAA or a[9] == 0xAA then return end
  if bch % 4 ~= 0 or bch + 8 > IMG or page > (IMG - 1) >> 9 then return end
  dev.bch, dev.size, dev.complete, dev.ok = bch, size, a[8], a[9]
  if bch + size > IMG then
    dev.size = IMG - bch
    answer(false)
    return
  end
  dev.page, dev.cmd_resp = page, true
  answer(true)
  served(bch + 6, 0)
  served(bch + 7, 0)
  if DEBUG then
    log("ENTER_CMD_RESP page=$%04X bch=$%06X size=%d complete $%02X status-OK $%02X",
        page, bch, size, a[8], a[9])
  end
end

local function slot_poke(a)
  local addr, n = a[2] | (a[3] << 8) | (a[4] << 16), a[5]
  if n >= SLOTS or addr >= IMG then return false end
  slot[n][addr] = a[1]
  return true
end

local function done()
  dev.group, dev.cmd, dev.want = nil, nil, 0
  if not dev.cmd_resp then dev.knocked = false end
end

local function execute()
  local g, c, a = dev.group, dev.cmd, dev.args
  local last = a[#a]
  if g == 0xAA then
    dev.cmd_resp = false
    resets = resets + 1
  elseif not dev.cmd_resp then
    -- Command mode, after a knock.  Only Control and Modify are valid, and
    -- the rest have their arguments read and are discarded.
    if g == 0x00 and c == 0x01 then
      enter(a)
    elseif g == 0x02 and c == 0x00 and last ~= 0xAA then
      slot_poke(a)
    end
  elseif #a > 0 and last == 0xAA and not (g == 0x00 and (c == 0x01 or c == 0x06)) then
    answer(false)
  elseif g == 0x00 and c == 0x00 then             -- NOP
    answer(true)
  elseif g == 0x00 and c == 0x01 then             -- ENTER_CMD_RESP
    answer(false)
  elseif g == 0x00 and c == 0x02 then             -- EXIT_CMD_RESP_ACK
    answer(true)
    dev.cmd_resp = false
  elseif g == 0x00 and c == 0x03 then             -- EXIT_CMD_RESP_SILENT
    dev.cmd_resp = false
  elseif g == 0x00 and c == 0x06 then             -- EXIT_CMD_RESP_RESTORE
    if a[9] >= 1 and a[9] <= 8 then
      for i = 1, a[9] do served(dev.bch + i - 1, a[i]) end
    end
    dev.cmd_resp = false
  elseif g == 0x01 and c == 0x03 then             -- GET_RAM_SLOT_INFO_ALL
    put_data(0, SLOTS)
    put_data(1, SERVED)
    put_data(2, IMG == 0x40000 and 0x21 or 0x13)  -- 27C200 or 27C400
    put_data(3, 0)
    answer(true)
  elseif g == 0x01 and c == 0x04 then             -- GET_DEVICE_TYPE
    put_string(0, "One ROM")
    answer(true)
  elseif g == 0x01 and c == 0x05 then             -- GET_DEVICE_VERSION
    put_string(0, "v0.7.2")
    answer(true)
  elseif g == 0x01 and c == 0x06 then             -- GET_PROTOCOL_VERSION
    put_data(0, 0) put_data(1, 1) put_data(2, 4) put_data(3, 0)
    answer(true)
  elseif g == 0x02 and c == 0x00 then             -- SLOT_POKE
    answer(slot_poke(a))
  elseif g == 0x04 and c == 0x00 then             -- GET_PIPE_CAPABILITY
    put_data(0, PIPE_COUNT)
    for i = 1, 7 do put_data(i, 0) end
    answer(true)
  elseif g == 0x04 and c == 0x01 then             -- GET_PIPE_INFO
    put_data(0, 0)                                -- raw
    put_data(4, 1)                                -- USB CDC
    for i = 5, 7 do put_data(i, 0) end
    if a[1] == PIPE_OUT then
      put_data(1, 0x01 | 0x04 | 0x08)             -- host to device, attached
      put_data(2, PIPE_CAP)
      put_data(3, 0)
    elseif a[1] == PIPE_IN then
      put_data(1, 0x02 | 0x04 | 0x08)             -- device to host, attached
      put_data(2, 0)
      local left = in_waiting()
      put_data(3, left > 0xFF and 0xFF or left)
    else
      answer(false)
      return done()
    end
    answer(true)
  elseif g == 0x04 and c == 0x03 then             -- PIPE_READ
    pipe_read(a)
  elseif g == 0x04 and c == 0x02 then             -- PIPE_WRITE
    pipe_write(a)
  end
  done()
end

local function byte_in(b)
  if DEBUG then
    log("byte $%02X (group=%s cmd=%s want=%d)", b, tostring(dev.group),
        tostring(dev.cmd), dev.want)
  end
  if dev.want > 0 then
    dev.args[#dev.args + 1] = b
    dev.want = dev.want - 1
    if dev.want == 0 then execute() end
    return
  end
  if dev.group == 0xAA and b ~= 0xAA and not dev.cmd_resp and not dev.knocked then
    dev.group = nil               -- a lone $AA in command mode is no command
  end
  if dev.group == nil then
    if not dev.cmd_resp and not dev.knocked then
      if b == KNOCK[dev.knock_at + 1] then
        dev.knock_at = dev.knock_at + 1
        if dev.knock_at == #KNOCK then
          dev.knocked = true
          dev.knock_at = 0
          return                  -- GROUP is the byte after the knock, not
        end                       -- the last byte of it
      else
        dev.knock_at = (b == KNOCK[1]) and 1 or 0
      end
      if b ~= 0xAA then return end
    end
    dev.group = b
    return
  end
  dev.cmd = b
  dev.args = {}
  local n = (ARGS[dev.group] or {})[dev.cmd]
  if n == nil then
    -- A GROUP and CMD the device doesn't implement have no arguments.  In
    -- command-response mode they complete with response failed.
    log("unknown command $%02X/$%02X", dev.group, dev.cmd)
    if dev.cmd_resp then answer(false) end
    return done()
  end
  dev.want = n
  if n == 0 then execute() end
end

-- The tap objects have to be kept, or Lua collects them.
if dirty_byte then
  dirty_tap = mem:install_write_tap(COLOR00, COLOR00 + 1, "dirty",
                                    function(offset, data, mask)
    if dirtied or data ~= COL_YELLOW then return data end
    dirtied = true
    for a = DIRTY_LOW, DIRTY_HIGH, 4 do
      mem:write_u32(a, (dirty_byte(a) << 24) | (dirty_byte(a + 1) << 16)
                     | (dirty_byte(a + 2) << 8) | dirty_byte(a + 3))
    end
    log("chip RAM $%06X-$%06X dirtied with %s", DIRTY_LOW, DIRTY_HIGH, DIRTY)
    return data
  end)
end

rbcp_tap = mem:install_read_tap(ROM_BASE, 0xFFFFFF, "rbcp", function(offset, data, mask)
  local i = (offset - ROM_BASE) % IMG
  if dev.cmd_resp then
    if (i >> 9) == dev.page then byte_in((i >> 1) & 0xFF) end
  elseif i >= I_CMD then
    byte_in((i >> 1) & 0xFF)
  end
  local over = slot[SERVED]
  local lo, hi = over[i], over[i + 1]
  if lo == nil and hi == nil then return data end
  return ((hi or (data >> 8) & 0xFF) << 8) | (lo or (data & 0xFF))
end)

-- ===========================================================================
-- Once a frame
-- ===========================================================================
local stopped = false
local next_report = 60

-- A file in RBCP_LINK, read and removed, or nil.
local function take_file(name)
  local f = io.open(LINK .. "/" .. name, "rb")
  if f == nil then return nil end
  local what = f:read("a")
  f:close()
  os.remove(LINK .. "/" .. name)
  return what
end

emu.register_frame_done(function()
  if stopped then return end
  if #pipe.outq > 0 then
    out_file:write(table.concat(pipe.outq))
    out_file:flush()
    pipe.outq = {}
  end
  out_sent = get_count("from_amiga.sent") or out_sent
  take_input()
  if in_read ~= in_read_told then
    put_count("to_amiga.read", in_read)
    in_read_told = in_read
  end
  if now() >= next_report then
    log("%.0f emulated seconds: %d bytes in, %d out, %d PIPE_WRITEs failed, "
        .. "%d RBCP resets, %d bad ENTER_CMD_RESPs", now(), in_read, out_total,
        pipe.failed, resets, bad_enter)
    next_report = next_report + 60
  end
  local what = take_file("df0")
  if what then
    local img = manager.machine.images[":fdc:0:35dd"]
    img:unload()
    if what:sub(1, 7) == "create " then
      img:create(what:sub(8))
    elseif what ~= "" then
      img:load(what)
    end
    log("DF0 now %s", what == "" and "empty" or what)
    io.open(LINK .. "/df0.done", "wb"):close()
  end
  what = take_file("poke")
  if what then
    local o, n = nil, 0
    for word in what:gmatch("%x+") do
      local v = tonumber(word, 16)
      if o == nil then
        o = v
      elseif o + n < IMG then
        slot[SERVED][o + n] = v & 0xFF
        n = n + 1
      end
    end
    log("poke live: %d bytes at $%06X", n, o or 0)
    io.open(LINK .. "/poke.done", "wb"):close()
  end
  local stop = io.open(LINK .. "/stop", "rb")
  if stop then
    stop:close()
    stopped = true
    if dirty_byte and not dirtied then
      log("chip RAM was never dirtied — rom_entry was not reached")
    end
    log("stopped at %.1f emulated seconds: %d bytes in, %d out, "
        .. "%d PIPE_WRITEs failed, %d RBCP resets, %d bad ENTER_CMD_RESPs", now(),
        in_read, out_total, pipe.failed, resets, bad_enter)
    manager.machine:exit()
  end
end)
