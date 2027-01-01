-- rbcp_dev_disk.lua — a fake RBCP device for MAME whose pipes are joined to
-- a client written in Lua.
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>
--
-- The device half is a One ROM with the host-control plugin.  It serves the
-- Disk Manager ROM's image from RAM slot 1 of three, as the image the ROM
-- socket holds.  Every byte it writes, the back-channel region included, is
-- written into that slot, so a byte stays as it was written after
-- command-response mode ends.  PIPE_READ on pipe 1 returns what the client
-- sends and PIPE_WRITE on pipe 0 collects what the Disk Manager ROM sends back.
-- It also writes into the served image as `onerom control poke live` does,
-- reboots as One ROM does, and can stop responding altogether.
--
-- The client half runs as a coroutine, resumed once a frame and timed in
-- emulated seconds.  It sends the requests in `script` and checks every
-- response and notification against PROTOCOL.md.  Sector data are checked
-- against the disk image the run started with, as changed by the WRITEs and
-- test patterns that succeeded.
--
-- At the end it writes what each disk must now hold, for run.sh to compare
-- with the image MAME wrote to.
--
-- With RBCP_FLOPPY=1 it also runs the floppy checks on DF0 to DF3, which
-- run.sh sets up as an ADF, a read-only ADF, a drive with no disk and no
-- drive.  It changes the disks through MAME's image interface, which writes a
-- changed ADF back to its file when the disk is taken out.
--
-- The 16-bit bus shapes the addresses the tap receives:
--   * the tap receives the even CPU address of a word, never a byte address
--   * one command byte is two CPU address bytes, so a command byte is bits 1
--     to 8 of the offset into the image, and the command page bits 9 up
--   * slot byte N is at CPU address base + (N xor 1), so a word read at an
--     even image offset I returns slot bytes I + 1 and I, high byte first

-- The tap covers the whole 512 KB socket.  A 256 KB build appears twice in it.
local ROM_BASE  = 0xF80000
-- These must match rbcp_config.s.
local CMD_ABS   = 0xFFFE00
local BCH_ABS   = 0xFFFC00
local BCH_SIZE  = 512                   -- device bytes
local KNOCK     = { 0x21, 0x52, 0x42, 0x43, 0x50, 0x21 }
local RESET_SEQ = { 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
                    0xAA, 0xAA, 0x21, 0x52, 0x42, 0x43, 0x50, 0x21, 0xAA, 0xAA }

local DEBUG     = os.getenv("RBCP_DEBUG") ~= nil
local VERBOSE   = os.getenv("RBCP_VERBOSE") ~= nil
local LIMIT     = tonumber(os.getenv("RBCP_SECONDS") or "3000")
local IDE_BUSY  = tonumber(os.getenv("RBCP_IDE_BUSY_MS") or "500") / 1000
local SUSPEND_CHECKS = os.getenv("RBCP_SUSPEND") ~= "0"

-- Pipe 0 runs from the host to the device and pipe 1 the other way, as on
-- One ROM.
local PIPE_OUT   = 0
local PIPE_IN    = 1
local PIPE_COUNT = 2
local PIPE_CAP   = 255

-- The RAM slots.  The image is served from SERVED.  The others start as 0.
local SLOTS  = 3
local SERVED = 1

-- What the Disk Manager ROM keeps in chip RAM.  These must match
-- ../amiga_defs.s.
local DM_COUNTS  = 0x2450
-- The word scr_state writes into the copper list for the state at the top
-- right: COP_BAR_STATE, and the first colour of bar_state_rgb for each state.
local COP_BAR_STATE = 0x1196
local RGB_NOT_CONNECTED, RGB_CONNECTED = 0x0999, 0x05D5
-- The status line as last drawn, DM_SH_L1 and DM_SH_L2.  Each is a pen byte,
-- then the text and a 0.
local SH_L1, SH_L2 = 0x2552, 0x257C
-- DM_FL0 + FL_DISK, $FF while DF0 has a disk.
local FL_DISK_DF0 = 0x2905
-- DM_ACT_OP and DM_ACT_DRIVE, what the status line and the spinner display.
-- DM_MAP_UNIT and DM_FL_MAP, the track map: its drive, then a byte a track,
-- side 0's cylinders and then side 1's.
local ACT_OP, ACT_DRIVE, MAP_UNIT, FL_MAP = 0x24E5, 0x24E6, 0x24E8, 0x2822
local SCREEN = 0x24E0                   -- DM_SCREEN: 0 Home, 1 Drives, 2 About
local OP_READ, OP_WRITE, MAP_NONE, MAP_DONE, MAP_ERR = 1, 2, 0, 1, 3
local IX_DF0 = 2                        -- DM_ACT_DRIVE for DF0
local ID_DATA    = { HD0 = 0x3400, HD1 = 0x3600 }
local COUNT_NAMES = { "requests", "sectors read", "sectors written",
                      "bad frames", "failed", "drive errors", "resets" }

-- The hardware registers the checks watch.
local IDE_COMMAND = 0xDA201C
local DSKLEN      = 0xDFF024
local ATA_WRITES  = { [0x30] = true, [0x31] = true, [0x34] = true, [0x35] = true,
                      [0x39] = true, [0x3D] = true, [0xC5] = true, [0xCA] = true }

-- The protocol.  These are from PROTOCOL.md.
local SOF = 0xA5
local HELLO, NOP, IDENTIFY, READ, WRITE, FLUSH = 0x01, 0x02, 0x03, 0x04, 0x05, 0x06
local WRITE_TEST_PATTERN, VERIFY_TEST_PATTERN, BYE = 0x07, 0x08, 0x09
local GET_CAPABILITIES, LIST_DRIVES = 0x0A, 0x0B
local SUSPEND, RESUME, REBOOT = 0x0C, 0x0D, 0x0E
local FORMAT_TRACK, COPY_TRACK = 0x10, 0x11
local NOTIFICATION = 0xFF
local MEDIA_CHANGED, PROGRESS = 0x01, 0x02
local RANDOM, RANDOM_SECTOR = 0x01, 0x02
local TYPE_ATA, TYPE_FLOPPY = 0x01, 0x02
local ADDR_LBA, ADDR_TRACK = 0x01, 0x02
local TYPE_NAME = {
  [HELLO] = "HELLO", [NOP] = "NOP", [IDENTIFY] = "IDENTIFY", [READ] = "READ",
  [WRITE] = "WRITE", [FLUSH] = "FLUSH", [WRITE_TEST_PATTERN] = "WRITE_TEST_PATTERN",
  [VERIFY_TEST_PATTERN] = "VERIFY_TEST_PATTERN", [BYE] = "BYE",
  [GET_CAPABILITIES] = "GET_CAPABILITIES", [LIST_DRIVES] = "LIST_DRIVES",
  [SUSPEND] = "SUSPEND", [RESUME] = "RESUME", [REBOOT] = "REBOOT",
  [FORMAT_TRACK] = "FORMAT_TRACK", [COPY_TRACK] = "COPY_TRACK",
}
local ST = {
  OK = 0x00, BAD_FRAME = 0x01, UNKNOWN_COMMAND = 0x02, BAD_REQUEST = 0x03,
  NO_SESSION = 0x04, BAD_VERSION = 0x05, UNSUPPORTED = 0x06, SUSPENDED = 0x07,
  NOT_SUSPENDED = 0x08, NO_DRIVE = 0x10, OUT_OF_RANGE = 0x11, NO_MEDIA = 0x12,
  MEDIA_CHANGED = 0x13, WRITE_PROTECTED = 0x14, DRIVE_ERROR = 0x20,
  DRIVE_TIMEOUT = 0x21, TRACK_ERROR = 0x22, DRIVE_ABSENT = 0x23,
}
local ST_NAME = {}
for k, v in pairs(ST) do ST_NAME[v] = k end
local SECTOR       = 512
local FL_CAP       = 1760               -- a DD disk's sectors
local FL_SPT       = 11
local MAX_COUNT    = 65536              -- the Disk Manager ROM's
local MAX_DATA     = 127 * 512          -- the Disk Manager ROM's
local ENTRY_LEN    = 72
local HELLO_RSP    = "\1\0\0\0Amiga" .. string.rep(" ", 11)
local FAILURE_LEN  = 12                 -- a drive failure's payload
local T_RESP       = 10
local T_RESP_SHORT = 1
local T_IDLE       = 1
local T_STALL      = 1
local T_SESSION    = 30
local MEDIA_POLL   = 2                  -- the Disk Manager ROM checks this often
local SHORT = {
  [HELLO] = true, [NOP] = true, [GET_CAPABILITIES] = true,
  [BYE] = true, [SUSPEND] = true, [RESUME] = true, [REBOOT] = true,
}
local function t_payload(len) return 1 + 0.0002 * (len + 4) end

-- The disks, from run.sh.
local DISK = {}
for d = 0, 1 do
  local path = os.getenv("RBCP_DISK" .. d)
  if path then
    DISK["HD" .. d] = { path = path, expect = os.getenv("RBCP_EXPECT" .. d) }
  end
end
if DISK.HD0 == nil then error("RBCP_DISK0 is not set — use run.sh") end

-- The floppy disks, from run.sh.  ADF0 is in DF0 and ADF1, read-only, in DF1.
-- ALT goes into DF0 when the disk is changed and ADF2 into DF2.  BLANK is a
-- file name for MAME to create an unformatted disk at.
local FLOPPY = os.getenv("RBCP_FLOPPY") == "1"
local ADF = {}
if FLOPPY then
  for _, k in ipairs({ "ADF0", "ADF1", "ADF2", "ADF_ALT", "ADF_BLANK" }) do
    ADF[k] = os.getenv("RBCP_" .. k)
    if not ADF[k] then error("RBCP_" .. k .. " is not set — use run.sh") end
  end
end

-- ---------------------------------------------------------------------------
-- Dirty chip RAM
--
-- MAME starts an A600 with chip RAM zeroed, and a real one starts with whatever
-- the last program left.  Without this fill, a variable that is read before it
-- is written passes every run in MAME and fails on a real Amiga.
--
-- The fill runs at the COL_YELLOW write to COLOR00 in rom_entry, after
-- a500_hw_init and before screen_init and the copy of the RAM section.  It
-- covers the variables, both frame buffers and the RAM code.
--
-- RBCP_DIRTY selects the byte.  "count" steps $FF down to $01 and starts again,
-- so no byte is 0 and neighbouring bytes differ.  A hex byte fills with that
-- byte throughout.  "off" leaves chip RAM as MAME zeroes it.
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

local cpu = manager.machine.devices[":maincpu"]
local mem = cpu.spaces["program"]

local function now() return manager.machine.time:as_double() end
local function log(fmt, ...) print("[dev] " .. string.format(fmt, ...)) end
local function say(fmt, ...) print("[client] " .. string.format(fmt, ...)) end

-- ===========================================================================
-- The served image
-- ===========================================================================

-- MAME's copy of the socket, in CPU byte order.  The image's initial PC
-- places it: $FC0000 for a 256 KB build, $F80000 for 512 KB.
local region = manager.machine.memory.regions[":kickstart"]
if region == nil then error("MAME has no :kickstart region") end
local function rom_u32(i)
  return (region:read_u8(i) << 24) | (region:read_u8(i + 1) << 16)
         | (region:read_u8(i + 2) << 8) | region:read_u8(i + 3)
end
local SSP0     = rom_u32(0)
local PC0      = rom_u32(4)
local IMG_BASE = PC0 & 0xFC0000
local IMG      = 0x1000000 - IMG_BASE
if IMG ~= 0x40000 and IMG ~= 0x80000 then
  error(string.format("the image's initial PC $%08X is not in a 256 or 512 KB ROM", PC0))
end
local ENTRY    = PC0 & 0xFFFFFF
local I_CMD    = CMD_ABS - IMG_BASE     -- image offsets of the command page
local I_BCH    = BCH_ABS - IMG_BASE     -- and of the back-channel region
local CMD_PAGE = I_CMD >> 9

local image = {}                        -- slot bytes of the image, from 0
for o = 0, IMG - 1 do image[o] = region:read_u8(o ~ 1) end

-- Each slot's bytes, as changes to what it started with.
local slot = {}
for n = 0, SLOTS - 1 do slot[n] = {} end

local function slot_byte(n, o)
  local v = slot[n][o]
  if v then return v end
  if n == SERVED then return image[o] end
  return 0
end

local function slot_bytes(n, o, len)
  local t = {}
  for k = 0, len - 1 do t[#t + 1] = string.char(slot_byte(n, o + k)) end
  return table.concat(t)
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
  before   = nil,                       -- the region before the last ENTER_CMD_RESP
  dead     = false,                     -- set: no command byte is seen
  no_pipes = false,                     -- set: GET_PIPE_CAPABILITY reports no pipes
  boot_until = nil,                     -- set: One ROM is rebooting until then
}

-- The pipes.  `inq` holds what the client has sent and the Amiga has not
-- read, from `inpos` on.  `outq` collects the Amiga's PIPE_WRITEs.
local pipe = {
  inq = "", inpos = 1,
  outq = {},
  reads = 0,
  overrun = false,                      -- set the flag on the next read
  overrun_empty = false,                -- that read may return no bytes
  fail_read = false,                    -- fail the next PIPE_READ
  fail_write_after = nil,               -- fail the PIPE_WRITE after this many
  fail_writes_until = nil,                   -- fail PIPE_WRITEs until this time
  writes = 0,
  last_write_at = 0,
  in_left = nil,                        -- what inq held at the first write
}

local function in_waiting() return #pipe.inq - pipe.inpos + 1 end

-- Every command other than a pipe command, in order.
local events = {}
local function event(kind, t)
  t = t or {}
  t.kind, t.at = kind, now()
  events[#events + 1] = t
  if VERBOSE then log("%s at %.3f", kind, t.at) end
end

-- The command bytes the device receives while `raw` is a table.
local raw = nil

-- Commands the device doesn't implement.
local unknown = {}

-- The ROM reads the Disk Manager ROM makes in suspend mode.  See watch_arm.
local watch = nil

-- The fetch of the image's first instruction after a reboot.
local boot = nil

local ARGS = {                          -- [group][cmd] = argument count
  [0x00] = { [0x00] = 0, [0x01] = 9, [0x02] = 0, [0x03] = 0, [0x06] = 9 },
  [0x01] = { [0x03] = 0, [0x04] = 0, [0x05] = 0, [0x06] = 0 },
  [0x02] = { [0x00] = 5 },
  [0x04] = { [0x00] = 0, [0x01] = 1, [0x02] = 6, [0x03] = 2 },
  [0xAA] = { [0xAA] = 0 },
}

local function served(o, v) slot[SERVED][o] = v & 0xFF end
local function region_byte(i) return slot_byte(SERVED, dev.bch + i) end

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
  local token = ((region_byte(2) | (region_byte(3) << 8)) + 1) & 0xFFFF
  served(dev.bch + 4, ~dev.complete)
  served(dev.bch + 2, token)
  served(dev.bch + 3, token >> 8)
  served(dev.bch + 0, dev.group)
  served(dev.bch + 1, dev.cmd)
  served(dev.bch + 5, ok and dev.ok or ~dev.ok)
  served(dev.bch + 4, dev.complete)
end

local resets = 0

local function pipe_read(a)
  local want = a[1] == 0 and 256 or a[1]
  if a[2] ~= PIPE_IN or 8 + 8 + want > dev.size then answer(false) return end
  if pipe.fail_read then
    pipe.fail_read = false
    log("PIPE_READ failed on purpose")
    answer(false)
    return
  end
  local n = math.min(want, in_waiting())
  for i = 0, n - 1 do put_data(8 + i, pipe.inq:byte(pipe.inpos + i)) end
  pipe.inpos = pipe.inpos + n
  local flags = n == want and 0x02 or 0
  if pipe.overrun and (n > 0 or pipe.overrun_empty) then
    flags = flags | 0x01
    pipe.overrun, pipe.overrun_empty = false, false
    log("PIPE_READ reports bytes discarded, %d bytes returned", n)
  end
  put_data(0, n == want and (want & 0xFF) or n)
  put_data(1, flags)
  local left = in_waiting()
  put_data(2, left > 0xFF and 0xFF or left)
  for i = 3, 7 do put_data(i, 0) end
  pipe.reads = pipe.reads + 1
  answer(true)
end

local function pipe_write(a)
  local n = a[6]
  if a[5] ~= PIPE_OUT or n < 1 or n > 4 then answer(false) return end
  if pipe.fail_writes_until and now() < pipe.fail_writes_until then
    answer(false)
    return
  end
  if pipe.fail_write_after then
    if pipe.fail_write_after == 0 then
      pipe.fail_write_after = nil
      log("PIPE_WRITE failed on purpose")
      answer(false)
      dev.cmd_resp = false                -- as a device that has gone away
      return
    end
    pipe.fail_write_after = pipe.fail_write_after - 1
  end
  if pipe.in_left == nil then pipe.in_left = in_waiting() end
  pipe.writes = pipe.writes + 1
  pipe.last_write_at = now()
  pipe.outq[#pipe.outq + 1] = string.char(table.unpack(a, 1, n))
  if watch and watch.pending then
    watch.pending = watch.pending - n
    if watch.pending <= 0 then
      watch.pending = nil
      watch.from = now()
    end
  end
  answer(true)
end

-- ENTER_CMD_RESP.  The arguments are checked as rbcp.md defines, and the
-- region as it stood is kept for the restore check.
-- ENTER_CMD_RESPs whose complete or status-OK value equals the byte already
-- at progress or response, which spec/rbcp.md forbids the host to send.
local bad_enter = {}

local function enter(a)
  local page = a[1] | (a[2] << 8)
  local bch = a[3] | (a[4] << 8) | (a[5] << 16)
  local size = a[6] | (a[7] << 8)
  local held_p, held_r = slot_byte(SERVED, bch + 4), slot_byte(SERVED, bch + 5)
  if a[8] == held_p or a[9] == held_r or a[8] == 0xAA or a[9] == 0xAA then
    bad_enter[#bad_enter + 1] = string.format("$%02X/$%02X over $%02X/$%02X at %.3f s",
                                              a[8], a[9], held_p, held_r, now())
    log("ENTER_CMD_RESP complete $%02X status-OK $%02X, the region holds $%02X $%02X",
        a[8], a[9], held_p, held_r)
  end
  if a[8] == 0xAA or a[9] == 0xAA then return end
  if bch % 4 ~= 0 or bch + 8 > IMG or page > (IMG - 1) >> 9 then return end
  local t = {}
  for i = 0, size - 1 do t[i] = slot_byte(SERVED, bch + i) end
  local prev_complete, prev_ok = dev.complete, dev.ok
  dev.bch, dev.size, dev.complete, dev.ok = bch, size, a[8], a[9]
  if bch + size > IMG then
    dev.size = IMG - bch
    answer(false)
    return
  end
  dev.page, dev.before, dev.cmd_resp = page, t, true
  answer(true)
  served(bch + 6, 0)
  served(bch + 7, 0)
  event("enter", { page = page, bch = bch, size = size, complete = a[8], ok = a[9],
                   held_p = held_p, held_r = held_r, prev_complete = prev_complete,
                   prev_ok = prev_ok })
  log("ENTER_CMD_RESP page=$%04X bch=$%06X size=%d", page, bch, size)
end

local function slot_poke(a)
  local addr, n = a[2] | (a[3] << 8) | (a[4] << 16), a[5]
  local ok = n < SLOTS and addr < IMG
  if ok then slot[n][addr] = a[1] end
  event("poke", { slot = n, addr = addr, byte = a[1], cmd_resp = dev.cmd_resp, ok = ok })
  return ok
end

local function done()
  dev.group, dev.cmd, dev.want = nil, nil, 0
  if not dev.cmd_resp then dev.knocked = false end
end

local function execute()
  local g, c, a = dev.group, dev.cmd, dev.args
  local last = a[#a]
  if g == 0xAA then
    event("reset", { cmd_resp = dev.cmd_resp, knocked = dev.knocked })
    dev.cmd_resp = false
    resets = resets + 1
  elseif not dev.cmd_resp then
    -- Command mode, after a knock.  Only Control and Modify are valid, and
    -- the rest have their arguments read and are discarded.
    if g == 0x00 and c == 0x01 then
      enter(a)
    elseif g == 0x02 and c == 0x00 and last ~= 0xAA then
      slot_poke(a)
    elseif g == 0x00 and c == 0x06 then
      event("restore", { count = 0, cmd_resp = false })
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
    event("exit", { how = "EXIT_CMD_RESP_ACK" })
  elseif g == 0x00 and c == 0x03 then             -- EXIT_CMD_RESP_SILENT
    dev.cmd_resp = false
    event("exit", { how = "EXIT_CMD_RESP_SILENT" })
  elseif g == 0x00 and c == 0x06 then             -- EXIT_CMD_RESP_RESTORE
    local n = a[9]
    local bytes = {}
    if n >= 1 and n <= 8 then
      for i = 1, n do
        served(dev.bch + i - 1, a[i])
        bytes[i] = a[i]
      end
    end
    dev.cmd_resp = false
    event("restore", { count = n, bytes = bytes, cmd_resp = true })
    event("exit", { how = "EXIT_CMD_RESP_RESTORE" })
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
    put_data(0, dev.no_pipes and 0 or PIPE_COUNT)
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

-- A GROUP and CMD the device doesn't implement have no arguments.  In
-- command-response mode they complete with response failed.
local function unknown_cmd()
  unknown[#unknown + 1] = string.format("$%02X/$%02X", dev.group, dev.cmd)
  log("unknown command $%02X/$%02X", dev.group, dev.cmd)
  if dev.cmd_resp then answer(false) end
  done()
end

local function byte_in(b)
  if raw then raw[#raw + 1] = b end
  if DEBUG then
    log("byte $%02X (group=%s cmd=%s want=%d)", b, tostring(dev.group),
        tostring(dev.cmd), dev.want)
  end
  if dev.dead then return end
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
  if n == nil then return unknown_cmd() end
  dev.want = n
  if n == 0 then execute() end
end

-- A One ROM reboot.  The slot is loaded from flash again, the pipes are
-- emptied and the device starts in command mode.  For `secs` the socket
-- returns undefined data and the device receives no command byte.
local noise_state = 0x2545F491
local function noise()
  local x = noise_state
  x = x ~ ((x << 13) & 0xFFFFFFFF)
  x = x ~ (x >> 17)
  x = x ~ ((x << 5) & 0xFFFFFFFF)
  noise_state = x
  return x & 0xFFFF
end

local function onerom_reboot(secs)
  for n = 0, SLOTS - 1 do slot[n] = {} end
  dev.cmd_resp, dev.knocked, dev.knock_at = false, false, 0
  dev.group, dev.cmd, dev.want = nil, nil, 0
  dev.boot_until = now() + secs
  pipe.inq, pipe.inpos, pipe.outq = "", 1, {}
  event("onerom_reboot")
  log("One ROM reboots")
end

-- `onerom control poke live`: bytes written into the served image at slot
-- offset o.
local function poke_live(o, s)
  for k = 1, #s do slot[SERVED][o + k - 1] = s:byte(k) end
  log("poke live $%06X: %s", o, (s:gsub(".", function(c)
    return string.format("%02X ", c:byte()) end)))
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

-- MAME's drives are ready the instant SRST is released.  A real one may stay
-- busy for up to 31 seconds, and while it is every command block register reads
-- as Status.  These hold the drives busy for IDE_BUSY after each reset, so a
-- Disk Manager ROM that reads the drives too soon doesn't detect them.
--
-- MAME's drives also read every sector without error.  A sector of the IDE
-- master in `ata_bad` fails as a real drive's does: Status reads BSY for
-- ATA_BAD_SECS, then DRDY and ERR, with its value there in the Error register.
-- A sector in `ata_hang` holds BSY until the next reset.  The sectors of the
-- command before the failing one are read as usual.  MAME's drive still has the
-- rest to send, so the taps read them from the data register and discard them.
--
-- A sector in `ata_wbad` fails a write the same way, once it has been sent,
-- with its value there in the Error register.  The rest of the command's
-- sectors are sent to MAME's drive as zeros.  `ata_refuse` fails every read and
-- write command before its first sector, with its `status` and `error`.
local IDE_DATA, IDE_ERROR, IDE_NSECT = 0xDA2000, 0xDA2004, 0xDA2008
local IDE_LBA0, IDE_LBA1, IDE_LBA2, IDE_SELECT = 0xDA200C, 0xDA2010, 0xDA2014, 0xDA2018
local IDE_DEVCTL, IDE_SRST = 0xDA3018, 0x04
local IDE_REGS_LO, IDE_REGS_HI = 0xDA2004, 0xDA201F
local ATA_BSY, ATA_DRDY, ATA_DRQ, ATA_ERR, ATA_UNC = 0x80, 0x40, 0x08, 0x01, 0x40
local ATA_IDNF, ATA_ABRT, ATA_DF = 0x10, 0x04, 0x20
local ATA_READS = { [0x20] = true, [0x21] = true }
local ATA_BAD_SECS = 1.5
local ata_bad, ata_hang, ata_wbad, ata_refuse = {}, {}, {}, nil
local ata_fault = nil
local ide_reg = {}
local ide_srst, ide_busy_until = false, 0
local draining = false

local function ide_byte(data, mask)
  return (mask & 0xFF00 ~= 0) and ((data >> 8) & 0xFF) or (data & 0xFF)
end

ide_reset_tap = mem:install_write_tap(IDE_DEVCTL, IDE_DEVCTL + 1, "idereset",
                                      function(offset, data, mask)
  local srst = (data >> 8) & IDE_SRST ~= 0
  if ide_srst and not srst then
    ide_busy_until = now() + IDE_BUSY
    ata_fault = nil
  end
  ide_srst = srst
  return data
end)

ide_regs_tap = mem:install_write_tap(IDE_NSECT, IDE_SELECT + 1, "ideregs",
                                     function(offset, data, mask)
  ide_reg[offset & ~1] = ide_byte(data, mask)
  return data
end)

ide_data_tap = mem:install_read_tap(IDE_DATA, IDE_DATA + 1, "idedata",
                                    function(offset, data, mask)
  if ata_fault and not draining then ata_fault.words = ata_fault.words + 1 end
  return data
end)

ide_data_out_tap = mem:install_write_tap(IDE_DATA, IDE_DATA + 1, "idedataout",
                                         function(offset, data, mask)
  if ata_fault and not draining then ata_fault.words = ata_fault.words + 1 end
  return data
end)

-- The status a failing sector reads as, once the command has reached it.
local function fault_status(data)
  local f = ata_fault
  if f.at == nil then
    f.at = now()
    f.log = true
  end
  -- Whatever MAME's drive still has to send is read and discarded, and what it
  -- still has to receive is sent as zeros, a sector at a time as it becomes
  -- ready.
  local real = (data >> 8) & 0xFF
  if real & ATA_DRQ ~= 0 and real & ATA_BSY == 0 then
    draining = true
    for _ = 1, 256 do
      if f.write then mem:write_u16(IDE_DATA, 0) else mem:read_u16(IDE_DATA) end
    end
    draining = false
  end
  if f.hang or now() < f.at + ATA_BAD_SECS then return ATA_BSY end
  return f.status
end

ide_status_tap = mem:install_read_tap(IDE_REGS_LO, IDE_REGS_HI, "idestatus",
                                      function(offset, data, mask)
  if now() < ide_busy_until then return 0x8000 | (data & 0x00FF) end
  local f = ata_fault
  if f == nil or draining or f.words < f.from then return data end
  if (offset & ~1) == IDE_COMMAND then
    return (fault_status(data) << 8) | (data & 0x00FF)
  elseif (offset & ~1) == IDE_ERROR and f.at and not f.hang then
    return (f.error << 8) | (data & 0x00FF)
  end
  return data
end)

-- Every ATA command, and the ATA writes among them.
local ata = { commands = 0, writes = 0, faults = 0 }
ide_command_tap = mem:install_write_tap(IDE_COMMAND, IDE_COMMAND + 1, "idecmd",
                                        function(offset, data, mask)
  local v = ide_byte(data, mask)
  ata.commands = ata.commands + 1
  if ATA_WRITES[v] then ata.writes = ata.writes + 1 end
  ata_fault = nil
  local sel = ide_reg[IDE_SELECT] or 0
  local write = ATA_WRITES[v] or false
  if (ATA_READS[v] or write) and ata_refuse then
    ata_fault = { words = 0, from = 0, write = write, status = ata_refuse.status,
                  error = ata_refuse.error }
    ata.faults = ata.faults + 1
  elseif (ATA_READS[v] or write) and sel & 0x10 == 0 then
    local lba = (ide_reg[IDE_LBA0] or 0) | ((ide_reg[IDE_LBA1] or 0) << 8)
                | ((ide_reg[IDE_LBA2] or 0) << 16) | ((sel & 0x0F) << 24)
    local n = ide_reg[IDE_NSECT] or 0
    if n == 0 then n = 256 end
    for k = 0, n - 1 do
      if write and ata_wbad[lba + k] then
        ata_fault = { words = 0, from = (k + 1) * 256, write = true,
                      status = ATA_DRDY | ATA_ERR, error = ata_wbad[lba + k] }
        ata.faults = ata.faults + 1
        break
      elseif not write and (ata_bad[lba + k] or ata_hang[lba + k]) then
        ata_fault = { words = 0, from = k * 256, hang = ata_hang[lba + k],
                      status = ATA_DRDY | ATA_ERR, error = ata_bad[lba + k] }
        ata.faults = ata.faults + 1
        break
      end
    end
  end
  return data
end)

-- Each drive's motor.  A drive latches the motor line when its select line
-- falls, so the motor of a drive that is not selected stays as it was.
-- MAME's fdc_led output follows only the drive selected last, which the media
-- change check moves to another drive.
local CIAB_PRB, PRB_MTR, PRB_SEL0 = 0xBFD100, 0x80, 0x08
local motor = { [0] = false, false, false, false }
local motor_starts = 0
local prb = 0xFF
ciab_prb_tap = mem:install_write_tap(CIAB_PRB, CIAB_PRB + 1, "ciabprb",
                                     function(offset, data, mask)
  if mask & 0xFF00 == 0 then return data end
  local v = (data >> 8) & 0xFF
  for n = 0, 3 do
    local sel = PRB_SEL0 << n
    if prb & sel ~= 0 and v & sel == 0 then
      local on = v & PRB_MTR == 0
      if on and not motor[n] then motor_starts = motor_starts + 1 end
      motor[n] = on
    end
  end
  prb = v
  return data
end)

local function motors_on()
  local t = {}
  for n = 0, 3 do if motor[n] then t[#t + 1] = "DF" .. n end end
  return table.concat(t, " ")
end

-- Floppy faults.  Each disk read or write takes the next entry of its list and
-- is spoiled when that is true.  A spoiled read doesn't have a sector that
-- decodes, and DSKBLK doesn't come for a spoiled write.  An entry that is a set
-- of sectors spoils a read of those sectors only.
local faults = { read = {}, write = {} }
local spoil = { read = false, write = false }
local function no_faults()
  faults.read, faults.write = {}, {}
  spoil.read, spoil.write = false, false
end

-- Every start of floppy DMA.  A transfer starts on the second write of
-- DSKLEN, and bit 14 is set for a write.
local disk_dma = 0
local dsklen_armed = false
dsklen_tap = mem:install_write_tap(DSKLEN, DSKLEN + 1, "dsklen",
                                   function(offset, data, mask)
  if data & 0x8000 ~= 0 then
    disk_dma = disk_dma + 1
    if dsklen_armed then
      local kind = data & 0x4000 ~= 0 and "write" or "read"
      spoil.read, spoil.write, spoil.bodies = false, false, nil
      spoil[kind] = table.remove(faults[kind], 1) or false
    end
    dsklen_armed = not dsklen_armed
  end
  return data
end)

local FL_RBUF, FL_RBUF_LEN, INTREQR, INTF_DSKBLK = 0x60000, 6800 * 4, 0xDFF01E, 0x0002

-- Where the sectors in `set` start in the MFM read, each after its sync words.
-- A DD read fills half of the buffer.
local MFM_SYNC, MFM_BODY, MFM_BITS = 0x4489, 1080, 0x55555555
local scanning = false
local function find_bodies(set)
  scanning = true
  spoil.bodies = {}
  local last = FL_RBUF + FL_RBUF_LEN // 2 - 8
  for a = FL_RBUF, last - 2, 2 do
    if mem:read_u16(a) == MFM_SYNC and mem:read_u16(a + 2) ~= MFM_SYNC then
      local info = ((mem:read_u32(a + 2) & MFM_BITS) << 1) | (mem:read_u32(a + 6) & MFM_BITS)
      if set[(info >> 8) & 0xFF] then spoil.bodies[#spoil.bodies + 1] = a + 2 end
    end
  end
  scanning = false
end

fl_rbuf_tap = mem:install_read_tap(FL_RBUF, FL_RBUF + FL_RBUF_LEN - 1, "flrbuf",
                                   function(offset, data, mask)
  if scanning then return data end
  if type(spoil.read) == "table" then
    -- The first read of the buffer comes once the transfer has finished.
    if spoil.bodies == nil then find_bodies(spoil.read) end
    for _, a in ipairs(spoil.bodies) do
      if offset >= a and offset < a + MFM_BODY then return 0 end
    end
  elseif spoil.read then return 0 end
  return data
end)
intreqr_tap = mem:install_read_tap(INTREQR, INTREQR + 1, "intreqr",
                                   function(offset, data, mask)
  if spoil.write then return data & ~INTF_DSKBLK end
  return data
end)

-- A ROM read in suspend mode is allowed at the command page, the back-channel
-- region and the instruction location.
local function watch_read(i, offset)
  if i >= I_BCH or watch.loc[i] then
    if watch.loc[i] then
      watch.loc_reads = watch.loc_reads + 1
      watch.loc_at = now()
    end
    return
  end
  watch.bad = watch.bad + 1
  if watch.first == nil then
    watch.first = string.format("$%06X at %.4f s, PC $%06X", offset,
                                now() - watch.from, cpu.state["PC"].value)
  end
end

rbcp_tap = mem:install_read_tap(ROM_BASE, 0xFFFFFF, "rbcp", function(offset, data, mask)
  local i = (offset - ROM_BASE) % IMG
  if boot and boot.at == nil and offset == ENTRY then
    boot.at, boot.sp = now(), cpu.state["SP"].value & 0xFFFFFFFF
  end
  if watch and watch.from then watch_read(i, offset) end
  if dev.boot_until then
    if now() < dev.boot_until then return noise() end
    dev.boot_until = nil
  end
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
-- The client
-- ===========================================================================

-- The client is a function of its own because Lua allows a function
-- 200 local variables.
local function adm_client()

  -- CRC-16/IBM-3740 and CRC-32/ISO-HDLC, as PROTOCOL.md defines them.
  local function crc16(s)
    local crc = 0xFFFF
    for i = 1, #s do
      crc = crc ~ (s:byte(i) << 8)
      for _ = 1, 8 do
        if crc & 0x8000 ~= 0 then crc = ((crc << 1) ~ 0x1021) & 0xFFFF
        else crc = (crc << 1) & 0xFFFF end
      end
    end
    return crc
  end

  local CRC32 = {}
  for n = 0, 255 do
    local c = n
    for _ = 1, 8 do
      if c & 1 ~= 0 then c = (c >> 1) ~ 0xEDB88320 else c = c >> 1 end
    end
    CRC32[n] = c
  end

  local function crc32(s)
    local crc = 0xFFFFFFFF
    for i = 1, #s do crc = CRC32[(crc ~ s:byte(i)) & 0xFF] ~ (crc >> 8) end
    return crc ~ 0xFFFFFFFF
  end

  if crc16("123456789") ~= 0x29B1 or crc32("123456789") ~= 0xCBF43926 then
    error("the CRCs fail their check values")
  end

  local function be16(v) return string.char((v >> 8) & 0xFF, v & 0xFF) end
  local function be32(v)
    return string.char((v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)
  end
  local function be64(v) return be32((v >> 32) & 0xFFFFFFFF) .. be32(v & 0xFFFFFFFF) end
  local function u16(s, i) return (s:byte(i) << 8) | s:byte(i + 1) end
  local function u32(s, i) return (u16(s, i) << 16) | u16(s, i + 2) end
  local function u64(s, i) return (u32(s, i) << 32) | u32(s, i + 4) end
  local function hex(s)
    return (s:gsub(".", function(c) return string.format("%02X ", c:byte()) end))
  end

  -- xorshift32, so every run sends the same bytes.
  local rng_state = tonumber(os.getenv("RBCP_SEED") or "1")
  if rng_state == 0 then rng_state = 1 end
  local function rand_byte()
    local x = rng_state
    x = x ~ ((x << 13) & 0xFFFFFFFF)
    x = x ~ (x >> 17)
    x = x ~ ((x << 5) & 0xFFFFFFFF)
    rng_state = x
    return x & 0xFF
  end

  -- Random bytes.  `no_sof` leaves out $A5, for a frame that is damaged on
  -- purpose, so the only frame starts the search finds are the ones intended.
  local function rand_bytes(n, no_sof)
    local t = {}
    for i = 1, n do
      local b = rand_byte()
      if no_sof and b == SOF then b = 0x5A end
      t[i] = b
    end
    local parts = {}
    for i = 1, n, 4096 do
      parts[#parts + 1] = string.char(table.unpack(t, i, math.min(i + 4095, n)))
    end
    return table.concat(parts)
  end

  -- A frame.  `o` may set STATUS, FLAGS and the reserved bytes 8 to 13.
  local function header(mtype, seq, len, o)
    o = o or {}
    local h = string.char(SOF, mtype) .. be16(seq)
              .. string.char(o.status or 0, o.flags or 0) .. be16(len)
              .. (o.rsv or "\0\0\0\0\0\0")
    return h .. be16(crc16(h))
  end

  local function frame(mtype, seq, payload, o)
    local h = header(mtype, seq, #payload, o)
    if #payload == 0 then return h end
    return h .. payload .. be32(crc32(payload))
  end

  -- How many $A5 the bytes hold.
  local function sofs(s)
    local _, n = s:gsub("\xA5", "")
    return n
  end

  -- True when the bytes after the first hold no $A5.
  local function one_sof(s) return s:find("\xA5", 2, true) == nil end

  -- -------------------------------------------------------------------------
  -- Results
  -- -------------------------------------------------------------------------
  local passed, failed = 0, 0
  local section_name = ""
  local notes = {}                        -- notifications not yet accounted for

  local counts, expect

  local function check(cond, fmt, ...)
    if cond then
      passed = passed + 1
      if VERBOSE then say("ok   %s", string.format(fmt, ...)) end
    else
      failed = failed + 1
      say("FAIL %s", string.format(fmt, ...))
    end
    return cond
  end

  local function describe(f)
    local p = f.payload
    local n = #p >= 1 and p:byte(1) or -1
    if n == MEDIA_CHANGED and #p >= 5 then
      return string.format("MEDIA_CHANGED for drive %d, SEQ $%04X", p:byte(5), f.seq)
    elseif n == PROGRESS and #p >= 12 then
      return string.format("PROGRESS %d of %d, SEQ $%04X", u32(p, 5), u32(p, 9), f.seq)
    end
    return string.format("type %d, %d bytes, SEQ $%04X", n, #p, f.seq)
  end

  local function section(name)
    for _, f in ipairs(notes) do
      check(false, "%s: an unexpected notification, %s", section_name, describe(f))
    end
    notes = {}
    if VERBOSE and expect then
      local c = counts()
      say("   counts %d %d %d %d %d %d %d, sent %d %d %d %d %d %d %d", c[1], c[2],
          c[3], c[4], c[5], c[6], c[7], expect.requests, expect.read,
          expect.written, expect.bad_frames, expect.failed, expect.drive_errors,
          expect.resets)
    end
    section_name = name
    say("-- %s", name)
  end

  -- What the counts in chip RAM must come to.
  local function zero_counts()
    expect = {
      requests = 0, read = 0, written = 0, bad_frames = 0,
      failed = 0, drive_errors = 0, resets = 0,
    }
  end
  zero_counts()

  -- -------------------------------------------------------------------------
  -- Disks
  -- -------------------------------------------------------------------------

  local function read_file(path)
    local f = io.open(path, "rb")
    if not f then error("can't open " .. path) end
    local all = f:read("a")
    f:close()
    return all
  end

  local function sectors_of(all, path)
    if #all == 0 or #all % SECTOR ~= 0 then
      error(path .. " is not a whole number of sectors")
    end
    local s = {}
    for i = 0, #all // SECTOR - 1 do
      s[i] = all:sub(i * SECTOR + 1, (i + 1) * SECTOR)
    end
    return s, #all // SECTOR
  end

  local function load_disk(d)
    d.sect, d.cap = sectors_of(read_file(d.path), d.path)
  end

  local function save_disk(d)
    if not d.expect then return end
    local t = {}
    for i = 0, d.cap - 1 do t[#t + 1] = d.sect[i] end
    local f = io.open(d.expect, "wb")
    f:write(table.concat(t))
    f:close()
  end

  local function swab(s)
    return (s:gsub("(.)(.)", "%2%1"))
  end

  -- -------------------------------------------------------------------------
  -- Sending and receiving
  -- -------------------------------------------------------------------------
  local rxbuf = ""                        -- bytes from the Amiga not yet parsed
  local rx_hdr_at = nil                   -- when the header in rxbuf arrived
  local stray = 0                         -- bytes outside any frame
  local bad_rx = 0                        -- frame starts that failed a check
  local bad_fields = 0                    -- frames with bit 7, FLAGS or reserved wrong
  local bad_fields_first = nil
  local seq = (rand_byte() << 8) | rand_byte()
  local last_seq = nil                    -- the SEQ of the last request sent
  local outstanding = nil                 -- the SEQ of the request awaiting a response
  local progress = {}                     -- PROGRESS for the outstanding request

  local function send(bytes)
    pipe.inq = pipe.inq:sub(pipe.inpos) .. bytes
    pipe.inpos = 1
  end

  local function pump()
    if #pipe.outq > 0 then
      rxbuf = rxbuf .. table.concat(pipe.outq)
      pipe.outq = {}
    end
  end

  -- The next whole frame from the Amiga, or nil while there is none.  This is
  -- PROTOCOL.md's receiver.
  local function next_frame()
    pump()
    while true do
      local at = rxbuf:find("\xA5", 1, true)
      if at == nil then
        stray = stray + #rxbuf
        rxbuf = ""
        return nil
      end
      if at > 1 then
        stray = stray + at - 1
        rxbuf = rxbuf:sub(at)
      end
      if #rxbuf < 16 then return nil end
      local len = u16(rxbuf, 7)
      if crc16(rxbuf:sub(1, 14)) ~= u16(rxbuf, 15) or len % 4 ~= 0 then
        bad_rx = bad_rx + 1
        rxbuf = rxbuf:sub(2)
        rx_hdr_at = nil
      else
        rx_hdr_at = rx_hdr_at or now()
        local total = 16 + len + (len > 0 and 4 or 0)
        if #rxbuf < total then return nil end
        local payload = rxbuf:sub(17, 16 + len)
        local hdr_at = rx_hdr_at
        rx_hdr_at = nil
        if len > 0 and crc32(payload) ~= u32(rxbuf, 17 + len) then
          bad_rx = bad_rx + 1
          rxbuf = rxbuf:sub(total + 1)
        else
          local f = { mtype = rxbuf:byte(2), seq = u16(rxbuf, 3),
                      status = rxbuf:byte(5), flags = rxbuf:byte(6),
                      rsv = rxbuf:sub(9, 14), payload = payload, at = now(),
                      hdr_at = hdr_at }
          rxbuf = rxbuf:sub(total + 1)
          if f.mtype & 0x80 == 0 or f.flags ~= 0 or f.rsv ~= "\0\0\0\0\0\0" then
            bad_fields = bad_fields + 1
            bad_fields_first = bad_fields_first or string.format(
              "MESSAGE_TYPE $%02X FLAGS $%02X reserved %s", f.mtype, f.flags, hex(f.rsv))
          end
          return f
        end
      end
    end
  end

  -- A notification as it arrives.  PROGRESS for the outstanding request goes
  -- to `progress` and every other one to `notes`.
  local function note_in(f)
    local p = f.payload
    check(f.status == 0 and #p >= 4 and p:sub(2, 4) == "\0\0\0",
          "%s: notification STATUS $%02X, %d bytes, reserved bytes 1-3 0",
          section_name, f.status, #p)
    local n = #p >= 1 and p:byte(1) or 0
    if n == PROGRESS then
      check(#p == 12, "%s: PROGRESS is %d bytes, wanted 12", section_name, #p)
      if check(outstanding ~= nil and f.seq == outstanding,
               "%s: PROGRESS SEQ $%04X, the outstanding request's is %s",
               section_name, f.seq,
               outstanding and string.format("$%04X", outstanding) or "none") then
        progress[#progress + 1] = f
        return
      end
    elseif n == MEDIA_CHANGED then
      check(#p == 8 and p:sub(6, 8) == "\0\0\0",
            "%s: MEDIA_CHANGED is %d bytes with reserved bytes 5-7 %s, wanted 8 and 0",
            section_name, #p, hex(p:sub(6, 8)))
      -- With a request outstanding the notification may have been sent before
      -- the Disk Manager ROM read it.
      check(f.seq == last_seq or (outstanding ~= nil and f.seq == f.prev_seq),
            "%s: MEDIA_CHANGED SEQ $%04X, the last request's $%04X", section_name,
            f.seq, last_seq or 0)
    else
      check(false, "%s: a notification of type %d", section_name, n)
    end
    notes[#notes + 1] = f
  end

  local prev_seq = nil

  -- While `watching` is a table, each DM_ACT_OP x 256 + DM_ACT_DRIVE is added
  -- to it as a request runs, in order.  A value counts once two frames running
  -- have it, because the Disk Manager ROM writes the two bytes one after the
  -- other.
  local watching, watched = nil, nil
  local function watch_activity()
    local v = mem:read_u8(ACT_OP) * 256 + mem:read_u8(ACT_DRIVE)
    if v == watched and v ~= watching[#watching] then watching[#watching + 1] = v end
    watched = v
  end

  local function hdr_pending()
    if rx_hdr_at == nil or #rxbuf < 16 then return nil end
    return rx_hdr_at + t_payload(u16(rxbuf, 7))
  end

  -- The next frame that is not a notification, or nil after `secs`.  A
  -- PROGRESS for `outstanding` restarts the time, and a header that has arrived
  -- has T_PAYLOAD for the rest of its frame.
  local function await(secs)
    local deadline = now() + secs
    while true do
      local f = next_frame()
      if f then
        if f.mtype == NOTIFICATION then
          f.prev_seq = prev_seq
          note_in(f)
          if outstanding and f.seq == outstanding and #f.payload >= 1
             and f.payload:byte(1) == PROGRESS then
            deadline = f.hdr_at + secs
          end
        else
          return f
        end
      else
        local limit = hdr_pending() or deadline
        if now() >= limit then return nil end
        if watching then watch_activity() end
        coroutine.yield()
      end
    end
  end

  local function wait(secs)
    local t = now() + secs
    while now() < t do coroutine.yield() end
  end

  -- Frames for `secs`.  Notifications are kept and any other frame fails.
  local function poll(secs, what)
    local t = now() + secs
    while true do
      local f = next_frame()
      if f then
        if f.mtype == NOTIFICATION then
          f.prev_seq = prev_seq
          note_in(f)
        else
          check(false, "%s: an unexpected frame, MESSAGE_TYPE $%02X SEQ $%04X STATUS $%02X",
                what, f.mtype, f.seq, f.status)
        end
      elseif now() >= t then
        return
      else
        coroutine.yield()
      end
    end
  end

  -- Nothing at all comes back for `secs`.
  local function silent(secs, what)
    wait(secs)
    pump()
    check(#rxbuf == 0, "%s: no response (%d bytes arrived)", what, #rxbuf)
    rxbuf = ""
    rx_hdr_at = nil
  end

  local function next_seq()
    seq = (seq + 1) & 0xFFFF
    return seq
  end

  local function tname(t)
    return TYPE_NAME[t] or string.format("MESSAGE_TYPE $%02X", t)
  end

  local function sent_request(s)
    prev_seq, last_seq = last_seq, s
  end

  -- The counts a response adds to.  `o.reject` is a frame the receiver
  -- rejected and `o.kept` a retransmission the kept response answers, which
  -- is not executed and adds to no count.
  local function count_response(f, o)
    if o.kept then return end
    if o.reject then
      expect.bad_frames = expect.bad_frames + 1
    else
      expect.requests = expect.requests + 1
      if f.status > 0 and f.status < 0x20 then
        expect.failed = expect.failed + 1
      elseif f.status >= 0x20 then
        expect.drive_errors = expect.drive_errors + 1
      end
    end
  end

  -- A request with its response.  `o` may hold:
  --   seq      the SEQ to send, if not the next one
  --   bytes    the bytes to send, if not the request's
  --   hdr      header fields for frame()
  --   reject   the response comes from the receiver, not from the command
  --   kept     the response is the kept one
  --   timeout  seconds to wait, if not T_RESP or T_RESP_SHORT
  -- Returns the response, which is checked to be one, or nil.
  local function transact(mtype, payload, o)
    o = o or {}
    local s = o.seq or next_seq()
    local sent = now()
    outstanding, progress = s, {}
    send(o.bytes or frame(mtype, s, payload, o.hdr))
    sent_request(s)
    local f = await(o.timeout or (SHORT[mtype] and T_RESP_SHORT or T_RESP))
    outstanding = nil
    if not check(f ~= nil, "%s: a response to %s SEQ $%04X within %.0f s",
                 section_name, tname(mtype), s,
                 o.timeout or (SHORT[mtype] and T_RESP_SHORT or T_RESP)) then
      return nil
    end
    check(f.mtype == (mtype | 0x80) and f.seq == s,
          "%s: response MESSAGE_TYPE $%02X SEQ $%04X is to %s SEQ $%04X",
          section_name, f.mtype, f.seq, tname(mtype), s)
    f.sent, f.progress, f.last_write = sent, progress, pipe.last_write_at
    count_response(f, o)
    return f
  end

  local status_is

  -- The next response to bytes already sent, which must be to MESSAGE_TYPE and
  -- SEQ with STATUS.
  local function next_is(mtype, sq, st, o, what)
    o = o or {}
    outstanding, progress = sq, {}
    local f = await(o.timeout or T_RESP)
    outstanding = nil
    if not check(f ~= nil, "%s: a response", what) then return end
    check(f.mtype == mtype | 0x80 and f.seq == sq,
          "%s: response to MESSAGE_TYPE $%02X SEQ $%04X, wanted $%02X $%04X", what,
          f.mtype, f.seq, mtype | 0x80, sq)
    status_is(f, st, what)
    count_response(f, o)
    return f
  end

  function status_is(f, st, what)
    if f == nil then return false end
    return check(f.status == st, "%s: status %s, wanted %s", what,
                 ST_NAME[f.status] or string.format("$%02X", f.status),
                 ST_NAME[st])
  end

  local function len_is(f, n, what)
    if f == nil then return false end
    return check(#f.payload == n, "%s: payload %d bytes, wanted %d", what,
                 #f.payload, n)
  end

  -- -------------------------------------------------------------------------
  -- Requests and responses
  --
  -- The parsers read the fields this client implements and ignore any bytes
  -- after them.  The length checks against a Disk Manager ROM of this version
  -- are made separately.
  -- -------------------------------------------------------------------------
  local function hello(major, minor, rsv)
    return string.char(major, minor) .. (rsv or "\0\0")
  end

  local function drive_req(h, rsv) return string.char(h) .. (rsv or "\0\0\0") end

  -- A TRACK address.
  local function chs(track, side, sector, number, rsv)
    return be16(track) .. string.char(side, number or 0) .. be16(sector) .. (rsv or "\0\0")
  end

  -- The address of sector `n` of `d`, counted from the start of its image.
  local function at(d, n)
    if d.ata then return be64(n) end
    return chs(n // (2 * FL_SPT), n // FL_SPT % 2, n % FL_SPT)
  end

  -- A sector range: `opt` is the byte at offset 1, and `address` 8 bytes or an
  -- LBA.
  local function rw_req(h, count, address, opt, size)
    return string.char(h, opt or 0) .. be16(size or SECTOR) .. be32(count)
           .. (type(address) == "string" and address or be64(address))
  end

  local function copy_req(from, count, address, to, to_address)
    return rw_req(from, count, address, to) .. to_address
  end

  local function random_params(seed, mask) return be32(seed) .. be32(mask) end

  -- A WRITE_TEST_PATTERN or VERIFY_TEST_PATTERN request.  `o` may set
  -- PARAMS_LEN, SECTOR_SIZE and the reserved bytes.
  local function pat_req(h, gen, count, address, params, o)
    o = o or {}
    return rw_req(h, count, address, gen, o.size)
           .. be16(o.params_len or #params) .. (o.rsv18 or "\0\0") .. params
  end

  -- RANDOM or RANDOM_SECTOR with SEED and MASK over COUNT sectors, by
  -- xorshift32 as PROTOCOL.md defines it.  One string a sector, from 0.
  local function pattern_sectors(gen, seed, mask, count)
    local x, sect = seed, {}
    for n = 0, count - 1 do
      if gen == RANDOM_SECTOR then x = seed end
      local longs = {}
      for i = 1, SECTOR // 4 do
        x = x ~ ((x << 13) & 0xFFFFFFFF)
        x = x ~ (x >> 17)
        x = x ~ ((x << 5) & 0xFFFFFFFF)
        longs[i] = be32(x ~ mask)
      end
      sect[n] = table.concat(longs)
    end
    return sect
  end

  -- A BYE request: REASON, then MESSAGE padded with spaces to 40 bytes.
  local function bye_req(reason, msg)
    return string.char(reason, 0, 0, 0) .. msg .. string.rep(" ", 40 - #msg)
  end

  -- A SUSPEND request.  `o` may set each byte field's LENGTH, the reserved
  -- bytes and bytes after RESTORE.
  local function bytefield(s, len, rsv)
    local p = (#s + 3) // 4 * 4
    return be16(len or #s) .. (rsv or "\0\0") .. s .. string.rep("\0", p - #s)
  end

  local function suspend_req(cmd_resp, ram_slot, offset, resume, reboot, restore, o)
    o = o or {}
    return string.char(cmd_resp, ram_slot) .. (o.rsv or "\0\0") .. be32(offset)
           .. bytefield(resume, o.resume_len, o.field_rsv)
           .. bytefield(reboot, o.reboot_len, o.field_rsv)
           .. bytefield(restore, o.restore_len, o.field_rsv) .. (o.extra or "")
  end

  local function bit(s, n)
    local b = s:byte(n // 8 + 1)
    return b ~= nil and (b >> (n % 8)) & 1 == 1
  end

  -- A bitmap of COUNT bits with the bits in `set`, B bytes long.
  local function bmp_len(count) return (count + 31) // 32 * 4 end
  local function bitmap(count, set)
    local t = {}
    for i = 1, bmp_len(count) do t[i] = 0 end
    for _, n in ipairs(set) do
      t[n // 8 + 1] = t[n // 8 + 1] | (1 << (n % 8))
    end
    return string.char(table.unpack(t))
  end

  local function all_bits(count)
    local set = {}
    for n = 0, count - 1 do set[#set + 1] = n end
    return set
  end

  local function parse_hello(p)
    return { major = p:byte(1), minor = p:byte(2), rsv = p:sub(3, 4), machine = p:sub(5, 20) }
  end

  local function parse_identify(p)
    return { type = p:byte(1), flags = p:byte(2), sector = u16(p, 3), detects = p:byte(5),
             density = p:byte(6), rsv = p:sub(7, 8), cap = u64(p, 9), cyl = u16(p, 17), heads = p:byte(19),
             spt = p:byte(20), model = p:sub(21, 60), serial = p:sub(61, 80),
             fw = p:sub(81, 88) }
  end

  local function parse_capabilities(p)
    return { commands = p:sub(1, 16), notifications = p:sub(17, 48), max_count = u32(p, 49),
             max_data = u32(p, 53) }
  end

  -- The entries of a LIST_DRIVES response, or nil and the fault.
  local function parse_drives(p)
    local t, at = {}, 1
    while at <= #p do
      if at + 1 > #p then return nil, "a LENGTH cut short" end
      local len = u16(p, at)
      if len < ENTRY_LEN or len % 4 ~= 0 or at + len - 1 > #p then
        return nil, string.format("entry %d has LENGTH %d with %d bytes left",
                                  #t + 1, len, #p - at + 1)
      end
      t[#t + 1] = { len = len, h = p:byte(at + 2), type = p:byte(at + 3),
                    addressing = p:byte(at + 4), rsv = p:sub(at + 5, at + 7),
                    name = p:sub(at + 8, at + 23), commands = p:sub(at + 24, at + 39),
                    generators = p:sub(at + 40, at + 71) }
      at = at + len
    end
    return t
  end

  local function parse_verify(p, count)
    local b = bmp_len(count)
    return { result_len = u16(p, 1), retries = u16(p, 3), unreadable = p:sub(5, 4 + b),
             differs = p:sub(5 + b, 4 + 2 * b), result = p:sub(5 + 2 * b, 4 + 2 * b + u16(p, 1)) }
  end

  local function fails(mtype, payload, st, what, o)
    local f = transact(mtype, payload, o)
    if status_is(f, st, what) then
      local n = 0
      if st == ST.BAD_VERSION or st == ST.SUSPENDED then n = #HELLO_RSP
      elseif st >= 0x20 then n = FAILURE_LEN
      elseif st >= 0x10 and mtype == COPY_TRACK then n = 4 end
      len_is(f, n, what)
    end
    return f
  end

  -- A COPY_TRACK that fails before the media is accessed.  `to` is FAILED: 0
  -- when the status is for DRIVE and 1 when it is for TO_DRIVE.
  local function copy_fails(payload, st, to, what)
    local f = fails(COPY_TRACK, payload, st, what)
    if f and f.status == st and #f.payload == 4 then
      check(f.payload == string.char(to, 0, 0, 0), "%s: payload %s, wanted FAILED %d", what,
            hex(f.payload), to)
    end
  end

  -- The payload of a drive's failure.  `w` holds the bytes at 0 to 3, DONE,
  -- RETRIES and the least ELAPSED_MS, which is never more than the time from
  -- sending the request to its response.
  local function failure_ok(f, st, w, what)
    if not status_is(f, st, what) or not len_is(f, FAILURE_LEN, what) then return end
    local p = f.payload
    if w.head then
      check(p:sub(1, 4) == w.head, "%s: ATA_COMMAND, ATA_STATUS, ATA_ERROR and FAILED %s, wanted %s",
            what, hex(p:sub(1, 4)), hex(w.head))
    end
    check(u16(p, 5) == (w.done or 0), "%s: DONE %d, wanted %d", what, u16(p, 5), w.done or 0)
    local ms, took = u16(p, 7), (f.at - f.sent) * 1000
    check(ms >= (w.ms or 1) and ms <= took, "%s: ELAPSED_MS %d, wanted %.0f to %.0f", what, ms,
          w.ms or 1, took)
    check(u16(p, 9) == (w.retries or 0), "%s: RETRIES %d, wanted %d", what, u16(p, 9),
          w.retries or 0)
    check(u16(p, 11) == 0, "%s: MESSAGE_LEN %d", what, u16(p, 11))
    say("%s: ELAPSED_MS %d, %.0f ms from request to response", what, ms, took)
    return p
  end

  -- -------------------------------------------------------------------------
  -- The counts in chip RAM
  -- -------------------------------------------------------------------------
  function counts()
    local c = {}
    for i = 1, #COUNT_NAMES do c[i] = mem:read_u32(DM_COUNTS + (i - 1) * 4) end
    return c
  end

  local function counts_are(what)
    wait(0.2)
    local c = counts()
    local want = { expect.requests, expect.read, expect.written, expect.bad_frames,
                   expect.failed, expect.drive_errors, expect.resets }
    for i = 1, #COUNT_NAMES do
      check(c[i] == want[i], "%s: %s %d on the Amiga, %d sent", what, COUNT_NAMES[i],
            c[i], want[i])
    end
  end

  local function status_text(addr)
    local t = {}
    for i = 1, 41 do
      local b = mem:read_u8(addr + i)
      if b == 0 then break end
      t[#t + 1] = string.char(b)
    end
    return table.concat(t)
  end

  -- The status line's two lines.  `l2` nil matches any second line.
  local function status_line_is(l1, l2, what)
    wait(0.5)
    local g1, g2 = status_text(SH_L1), status_text(SH_L2)
    check(g1 == l1 and (l2 == nil or g2 == l2), "%s: the status line '%s' '%s', wanted '%s' '%s'",
          what, g1, g2, l1, l2 or "any")
  end

  -- -------------------------------------------------------------------------
  -- The drives
  -- -------------------------------------------------------------------------
  local DRV = {}                          -- by NAME, from LIST_DRIVES
  local ABSENT = {}                       -- handles no drive has

  local function wanted_names()
    local t = { "HD0" }
    if DISK.HD1 then t[#t + 1] = "HD1" end
    t[#t + 1] = "DF0"
    if FLOPPY then t[#t + 1] = "DF1" t[#t + 1] = "DF2" end
    return t
  end

  local function present(name) return DRV[name] ~= nil end

  local function identify_ok(d)
    local what = "IDENTIFY " .. d.name
    local f = transact(IDENTIFY, drive_req(d.h))
    if not status_is(f, ST.OK, what) then return end
    if not len_is(f, 88, what) then return end
    local r = parse_identify(f.payload)
    local id = ID_DATA[d.name]
    local function w(n)                   -- a word of the drive's IDENTIFY data
      return mem:read_u8(id + n * 2) | (mem:read_u8(id + n * 2 + 1) << 8)
    end
    local function text(first, words)     -- reading order
      local t = {}
      for n = first, first + words - 1 do
        t[#t + 1] = string.char(w(n) >> 8, w(n) & 0xFF)
      end
      return table.concat(t)
    end
    check(r.type == TYPE_ATA, "%s: TYPE $%02X, wanted ATA", what, r.type)
    check(r.flags == 0x02, "%s: FLAGS $%02X, wanted present", what, r.flags)
    check(r.sector == SECTOR, "%s: SECTOR_SIZE %d", what, r.sector)
    check(r.cap == d.cap, "%s: CAPACITY %d, the image holds %d", what, r.cap, d.cap)
    check(r.cap == (w(61) << 16 | w(60)), "%s: CAPACITY %d, words 60-61 %d", what,
          r.cap, w(61) << 16 | w(60))
    check(r.cyl == w(1) and r.heads == w(3) and r.spt == w(6),
          "%s: geometry %d/%d/%d, words 1, 3 and 6 %d/%d/%d", what, r.cyl, r.heads,
          r.spt, w(1), w(3), w(6))
    check(r.cyl * r.heads * r.spt == r.cap, "%s: %d x %d x %d is not CAPACITY %d",
          what, r.cyl, r.heads, r.spt, r.cap)
    check(r.detects == 0x02 and r.density == 0, "%s: DETECTS $%02X and DENSITY %d, wanted $02 and 0",
          what, r.detects, r.density)
    check(r.rsv == "\0\0", "%s: reserved bytes 6-7 not 0", what)
    check(r.model == text(27, 20), "%s: MODEL '%s' is not words 27-46", what, r.model)
    check(r.serial == text(10, 10), "%s: SERIAL '%s' is not words 10-19", what, r.serial)
    check(r.fw == text(23, 4), "%s: FIRMWARE '%s' is not words 23-26", what, r.fw)
    check(r.model:sub(1, 5) == "MAME ", "%s: MODEL '%s' is out of order", what, r.model)
    check(not (r.model .. r.serial .. r.fw):find("[^\x20-\x7E]"),
          "%s: a string holds a character that is not printable ASCII", what)
    d.max = MAX_DATA // SECTOR
    say("%s: '%s' serial '%s' firmware '%s', %d sectors, %d/%d/%d",
        what, r.model:gsub(" +$", ""), r.serial:gsub("^ +", ""), r.fw:gsub(" +$", ""),
        r.cap, r.cyl, r.heads, r.spt)
  end

  local function read_ok(d, lba, count, what, o)
    local f = transact(READ, rw_req(d.h, count, o and o.address or at(d, lba), o and o.rsv1), o)
    if not status_is(f, ST.OK, what) then return false end
    if not len_is(f, count * SECTOR, what) then return false end
    if not (o and o.kept) then expect.read = expect.read + count end
    local wrong, swapped = 0, 0
    for i = 0, count - 1 do
      local got = f.payload:sub(i * SECTOR + 1, (i + 1) * SECTOR)
      local want = d.sect[lba + i]
      if got ~= want then
        wrong = wrong + 1
        if want and got == swab(want) then swapped = swapped + 1 end
        if wrong == 1 then
          say("%s: sector %d differs from the image", what, lba + i)
        end
      end
    end
    return check(wrong == 0, "%s: %d of %d sectors from %d differ%s", what,
                 wrong, count, lba,
                 swapped > 0 and string.format(", %d of them byte swapped", swapped) or ""), f
  end

  -- WRITE.  `extra` is sent after DATA and must be ignored.
  local function write_ok(d, lba, data, what, o)
    o = o or {}
    local count = #data // SECTOR
    local f = transact(WRITE, rw_req(d.h, count, at(d, lba)) .. data .. (o.extra or ""), o)
    if not status_is(f, ST.OK, what) then return false end
    len_is(f, 0, what)
    if not o.kept then expect.written = expect.written + count end
    for i = 0, count - 1 do
      d.sect[lba + i] = data:sub(i * SECTOR + 1, (i + 1) * SECTOR)
    end
    return true
  end

  -- The most sectors a request for `d` can have from `lba`: a floppy request
  -- is for one track.
  local function most(d, lba)
    return d.ata and math.min(d.max, d.cap - lba) or FL_SPT - lba % FL_SPT
  end

  -- The whole disk, in requests of every size from 1 to the most.
  local function read_all(d)
    local m = d.max
    local sizes = d.ata and { 1, m, 7, 64, 2, 100, 33, m, 3, 16, m - 1, 5 }
                        or { 1, 11, 7, 3, 11, 5, 2, 11, 10, 4, 6, 9, 8, 11 }
    local lba, i = 0, 1
    local before = failed
    local t0 = now()
    while lba < d.cap do
      local n = math.max(1, math.min(sizes[i], most(d, lba)))
      if not read_ok(d, lba, n, "READ " .. d.name) then break end
      lba = lba + n
      i = i % #sizes + 1
    end
    local secs = now() - t0
    check(lba == d.cap, "READ %s: stopped at sector %d of %d", d.name, lba, d.cap)
    if failed == before then
      say("%s: %d sectors read in %.1f emulated seconds, %.0f bytes a second",
          d.name, d.cap, secs, d.cap * SECTOR / secs)
    end
  end

  -- Sectors first to last - 1.
  local function read_range(d, first, last, what)
    while first < last do
      local n = math.min(most(d, first), last - first)
      read_ok(d, first, n, what)
      first = first + n
    end
  end

  local function writes(d)
    local cap, m = d.cap, d.max
    local spots = {
      { 0, 1 }, { 1, m }, { cap // 2 - 3, 9 }, { cap - 5, 5 },
      { cap - m, m }, { 300, 40 },
    }
    for _, s in ipairs(spots) do
      local what = string.format("WRITE %s, %d at %d", d.name, s[2], s[1])
      if write_ok(d, s[1], rand_bytes(s[2] * SECTOR), what) then
        read_range(d, math.max(s[1] - 1, 0), math.min(s[1] + s[2] + 1, cap),
                   what .. ", read back")
      end
    end
  end

  -- -------------------------------------------------------------------------
  -- Test patterns
  -- -------------------------------------------------------------------------

  -- PROGRESS for the request `f` answers: TOTAL, DONE in order, and no gap of
  -- T_RESP from the request to the first, between two or from the last to the
  -- response.  `need` requires at least one.
  local function progress_ok(f, total, what, need)
    local gap, last, done = 0, f.sent, 0
    local ok = true
    for _, n in ipairs(f.progress) do
      local p = n.payload
      if #p >= 12 then
        if u32(p, 9) ~= total or u32(p, 5) < done or u32(p, 5) > total then
          ok = false
        end
        done = u32(p, 5)
      end
      gap = math.max(gap, n.hdr_at - last)
      last = n.hdr_at
    end
    gap = math.max(gap, f.hdr_at - last)
    check(ok, "%s: PROGRESS TOTAL %d with DONE rising to it", what, total)
    if need then
      check(#f.progress > 0, "%s: PROGRESS while the command ran", what)
    end
    check(gap < T_RESP, "%s: %.1f s without PROGRESS, T_RESP is %d", what, gap, T_RESP)
    if #f.progress > 0 then
      say("%s: %d PROGRESS, the longest gap %.1f s, %.1f s to the response", what,
          #f.progress, gap, f.at - f.sent)
    end
  end

  -- WRITE_TEST_PATTERN of `o.gen`, which must succeed with `o.retries` and the
  -- bits in `o.unwritten` set and no others.  The disk then holds the pattern,
  -- and what an unwritten sector holds isn't known.
  local function pattern_write(d, lba, count, seed, mask, what, o)
    o = o or {}
    local gen = o.gen or RANDOM
    local f = transact(WRITE_TEST_PATTERN,
                       pat_req(d.h, gen, count, at(d, lba), (o.params or random_params(seed, mask)), o.req),
                       o)
    if not status_is(f, ST.OK, what) then return f end
    local unwritten = bitmap(count, o.unwritten or {})
    if not len_is(f, 4 + #unwritten, what) then return f end
    check(f.payload:sub(1, 2) == "\0\0" and u16(f.payload, 3) == (o.retries or 0),
          "%s: reserved %s, RETRIES %d, wanted 0 and %d", what, hex(f.payload:sub(1, 2)),
          u16(f.payload, 3), o.retries or 0)
    check(f.payload:sub(5) == unwritten, "%s: UNWRITTEN %s, wanted %s", what,
          #unwritten <= 16 and hex(f.payload:sub(5)) or "differs", #unwritten <= 16 and hex(unwritten) or "")
    progress_ok(f, count, what, o.progress)
    local sect = pattern_sectors(gen, seed, mask, count)
    for i = 0, count - 1 do
      if bit(unwritten, i) then d.sect[lba + i] = nil
      else
        d.sect[lba + i] = sect[i]
        if not o.kept then expect.written = expect.written + 1 end
      end
    end
    return f
  end

  -- VERIFY_TEST_PATTERN of `o.gen`, which must succeed with `o.retries` and the
  -- bits in `unreadable` and `differs` set and no others.
  local function pattern_verify(d, lba, count, seed, mask, unreadable, differs, what, o)
    o = o or {}
    local f = transact(VERIFY_TEST_PATTERN,
                       pat_req(d.h, o.gen or RANDOM, count, at(d, lba), random_params(seed, mask), o.req), o)
    if not status_is(f, ST.OK, what) then return f end
    local b = bmp_len(count)
    if not len_is(f, 4 + 2 * b, what) then return f end
    progress_ok(f, count, what, o.progress)
    local r = parse_verify(f.payload, count)
    check(r.result_len == 0 and r.retries == (o.retries or 0), "%s: RESULT_LEN %d, RETRIES %d, wanted 0 and %d",
          what, r.result_len, r.retries, o.retries or 0)
    local wu, wd = bitmap(count, unreadable), bitmap(count, differs)
    check(r.unreadable == wu, "%s: UNREADABLE %s, wanted %s", what,
          #r.unreadable <= 16 and hex(r.unreadable) or "differs", #wu <= 16 and hex(wu) or "")
    check(r.differs == wd, "%s: DIFFERS %s, wanted %s", what,
          #r.differs <= 16 and hex(r.differs) or "differs", #wd <= 16 and hex(wd) or "")
    if not o.kept then
      for n = 0, count - 1 do
        if not bit(r.unreadable, n) then expect.read = expect.read + 1 end
      end
    end
    return f
  end

  local function seed_of(n) return (n * 0x9E3779B1 + 1) & 0xFFFFFFFF end

  -- The failure statuses and their order, as PROTOCOL.md's Test patterns lists
  -- them.
  -- `nomedia` is a drive without media, nil for none.
  local function pattern_failures(d, nomedia)
    local cap, max_test = d.cap, MAX_COUNT
    local first, second, last, past = at(d, 0), at(d, 1), at(d, cap - 1), at(d, cap)
    local p = random_params(1, 0)
    local absent = ABSENT[1]
    for _, c in ipairs({ WRITE_TEST_PATTERN, VERIFY_TEST_PATTERN }) do
      local n = tname(c) .. " " .. d.name
      fails(c, "", ST.BAD_REQUEST, n .. " with LEN 0")
      fails(c, pat_req(d.h, RANDOM, 1, first, ""):sub(1, 16), ST.BAD_REQUEST, n .. " with LEN 16")
      fails(c, pat_req(d.h, RANDOM, 1, first, "", { params_len = 8 }), ST.BAD_REQUEST,
            n .. " with LEN 20 and PARAMS_LEN 8")
      fails(c, pat_req(d.h, RANDOM, 1, first, p):sub(1, 24), ST.BAD_REQUEST,
            n .. " with LEN 24 and PARAMS_LEN 8")
      fails(c, pat_req(absent, RANDOM, 1, first, p):sub(1, 16), ST.BAD_REQUEST,
            tname(c) .. " to no drive with LEN 16")
      fails(c, pat_req(absent, RANDOM, 1, first, p), ST.NO_DRIVE, tname(c) .. " to no drive")
      fails(c, pat_req(absent, 0x00, 1, first, p), ST.NO_DRIVE,
            tname(c) .. " to no drive with GENERATOR $00")
      for _, len in ipairs({ 1, 6, 7 }) do
        fails(c, pat_req(absent, RANDOM, 1, first, p, { params_len = len }), ST.BAD_REQUEST,
              string.format("%s to no drive with PARAMS_LEN %d", tname(c), len))
      end
      fails(c, pat_req(d.h, RANDOM, 1, first, p .. "\0\0\0\0", { params_len = 9 }), ST.BAD_REQUEST,
            n .. " with PARAMS_LEN 9")
      fails(c, pat_req(d.h, 0x03, 1, first, p, { params_len = 6 }), ST.BAD_REQUEST,
            n .. " with GENERATOR $03 and PARAMS_LEN 6")
      for _, g in ipairs({ 0x00, 0x03, 0xFF }) do
        fails(c, pat_req(d.h, g, 1, first, p), ST.UNSUPPORTED,
              string.format("%s with GENERATOR $%02X", n, g))
      end
      fails(c, pat_req(d.h, 0x03, 0, past, random_params(0, 0)), ST.UNSUPPORTED,
            n .. " with GENERATOR $03, COUNT 0, SEED 0 at CAPACITY")
      if nomedia then
        local m = tname(c) .. " " .. nomedia.name
        fails(c, pat_req(nomedia.h, 0x03, 1, first, p), ST.UNSUPPORTED,
              m .. ", with no disk, GENERATOR $03")
        fails(c, pat_req(nomedia.h, RANDOM, 1, first, p), ST.NO_MEDIA, m .. ", with no disk")
        fails(c, pat_req(nomedia.h, RANDOM, 1, first, p, { params_len = 6 }), ST.BAD_REQUEST,
              m .. ", with no disk, PARAMS_LEN 6")
        fails(c, pat_req(nomedia.h, RANDOM, 0, past, random_params(0, 0)), ST.NO_MEDIA,
              m .. ", with no disk, COUNT 0, SEED 0 at CAPACITY")
      end
      fails(c, pat_req(d.h, RANDOM, 1, first, random_params(0, 0)), ST.BAD_REQUEST, n .. " SEED 0")
      fails(c, pat_req(d.h, RANDOM, 1, first, be32(1)), ST.BAD_REQUEST, n .. " PARAMS_LEN 4")
      fails(c, pat_req(d.h, RANDOM, 1, first, ""), ST.BAD_REQUEST, n .. " PARAMS_LEN 0")
      fails(c, pat_req(d.h, RANDOM, 0, first, p), ST.BAD_REQUEST, n .. " COUNT 0")
      fails(c, pat_req(d.h, RANDOM, max_test + 1, first, p), ST.BAD_REQUEST,
            n .. " COUNT MAX_COUNT + 1")
      fails(c, pat_req(d.h, RANDOM, 0, past, p), ST.BAD_REQUEST, n .. " COUNT 0 at CAPACITY")
      fails(c, pat_req(d.h, RANDOM, 1, past, random_params(0, 0)), ST.BAD_REQUEST,
            n .. " SEED 0 at CAPACITY")
      fails(c, pat_req(d.h, RANDOM, max_test + 1, 1 << 40, p), ST.BAD_REQUEST,
            n .. " COUNT MAX_COUNT + 1 at 2^40")
      for _, size in ipairs({ 0, 256, 508, 1024, 0xFE00 }) do
        fails(c, pat_req(d.h, RANDOM, 1, past, p, { size = size }), ST.BAD_REQUEST,
              string.format("%s SECTOR_SIZE %d at CAPACITY", n, size))
      end
      fails(c, pat_req(d.h, RANDOM_SECTOR, 1, first, random_params(0, 0)), ST.BAD_REQUEST,
            n .. " RANDOM_SECTOR SEED 0")
      fails(c, pat_req(d.h, RANDOM_SECTOR, 1, first, be32(1)), ST.BAD_REQUEST,
            n .. " RANDOM_SECTOR PARAMS_LEN 4")
      fails(c, pat_req(d.h, RANDOM_SECTOR, 1, past, p), ST.OUT_OF_RANGE, n .. " RANDOM_SECTOR at CAPACITY")
      fails(c, pat_req(d.h, RANDOM, 1, past, p), ST.OUT_OF_RANGE, n .. " at CAPACITY")
      fails(c, pat_req(d.h, RANDOM, 2, last, p), ST.OUT_OF_RANGE, n .. " past the end")
      fails(c, pat_req(d.h, RANDOM, math.min(max_test, cap), second, p), ST.OUT_OF_RANGE,
            n .. " the whole disk from LBA 1")
      if max_test > cap then
        fails(c, pat_req(d.h, RANDOM, max_test, first, p), ST.OUT_OF_RANGE,
              n .. " COUNT MAX_COUNT")
      end
      fails(c, pat_req(d.h, RANDOM, 1, 1 << 32, p), ST.OUT_OF_RANGE, n .. " at 2^32")
      fails(c, pat_req(d.h, RANDOM, 1, -1, p), ST.OUT_OF_RANGE, n .. " at 2^64 - 1")
      fails(c, pat_req(d.h, RANDOM, 16, -8, p), ST.OUT_OF_RANGE,
            n .. " that wraps past 2^64")
    end
  end

  -- Test patterns over ranges of `d`: aligned to a track or not, COUNTs that
  -- are not a multiple of 8 or 32, extra bytes and reserved bytes.
  local function pattern_ranges(d, ranges)
    for k, r in ipairs(ranges) do
      local lba, count = r[1], r[2]
      local seed, mask = seed_of(lba + k), k % 2 == 1 and 0xFFFFFFFF or 0x5A5A0F0F
      local what = string.format("%s, %d at %d", d.name, count, lba)
      pattern_write(d, lba, count, seed, mask, "WRITE_TEST_PATTERN " .. what)
      pattern_verify(d, lba, count, seed, mask, {}, {}, "VERIFY_TEST_PATTERN " .. what)
      read_range(d, math.max(lba - 1, 0), math.min(lba + count + 1, d.cap),
                 "READ " .. what)
    end
    local lba = ranges[1][1]
    local what = d.name .. " with PARAMS_LEN 12, reserved bytes set and 4 bytes after PARAMS"
    local o = { req = { rsv18 = "\xFF\xFF" },
                params = random_params(0x13579BDF, 0x2468ACE0) .. "\xFF\xFF\xFF\xFF\0\0\0\0" }
    o.req.params_len = 12
    pattern_write(d, lba, 9, 0x13579BDF, 0x2468ACE0, "WRITE_TEST_PATTERN " .. what, o)
    pattern_verify(d, lba, 9, 0x13579BDF, 0x2468ACE0, {}, {},
                   "VERIFY_TEST_PATTERN " .. d.name .. " with reserved bytes set",
                   { req = { rsv18 = "\x03\x04" } })
    read_range(d, lba, lba + 9, "READ " .. what)

    -- RANDOM_SECTOR writes the same data to every sector, and so matches a
    -- verify that starts at any of them.  RANDOM matches it only in the first.
    what = d.name .. " with RANDOM_SECTOR"
    pattern_write(d, lba, 9, 0xFEEDFACE, 0x00FF00FF, "WRITE_TEST_PATTERN " .. what,
                  { gen = RANDOM_SECTOR })
    for k = 1, 8 do
      check(d.sect[lba + k] == d.sect[lba], "%s: the client's own pattern repeats", what)
    end
    read_range(d, lba, lba + 9, "READ " .. what)
    pattern_verify(d, lba, 9, 0xFEEDFACE, 0x00FF00FF, {}, {}, "VERIFY_TEST_PATTERN " .. what,
                   { gen = RANDOM_SECTOR })
    pattern_verify(d, lba + 3, 5, 0xFEEDFACE, 0x00FF00FF, {}, {},
                   "VERIFY_TEST_PATTERN " .. what .. " from its fourth sector", { gen = RANDOM_SECTOR })
    pattern_verify(d, lba, 9, 0xFEEDFACE, 0x00FF00FF, {}, { 1, 2, 3, 4, 5, 6, 7, 8 },
                   "VERIFY_TEST_PATTERN " .. what .. " written, as RANDOM")
    write_ok(d, lba + 4, rand_bytes(SECTOR), "WRITE a sector of the pattern, " .. what)
    pattern_verify(d, lba, 9, 0xFEEDFACE, 0x00FF00FF, {}, { 4 },
                   "VERIFY_TEST_PATTERN " .. what .. " with sector 4 changed", { gen = RANDOM_SECTOR })
  end

  -- The bit order of the bitmaps.  The sectors in `changed` are written after
  -- the pattern, so only their bits are set in DIFFERS.
  local function pattern_bits(d, lba, count, changed)
    local seed, mask = 0xC0FFEE11, 0
    local what = string.format("%s, %d at %d", d.name, count, lba)
    pattern_write(d, lba, count, seed, mask, "WRITE_TEST_PATTERN " .. what)
    for _, n in ipairs(changed) do
      write_ok(d, lba + n, rand_bytes(SECTOR), string.format("WRITE %s sector %d of the pattern", d.name, n))
    end
    pattern_verify(d, lba, count, seed, mask, {}, changed,
                   "VERIFY_TEST_PATTERN " .. what .. " with sectors " .. table.concat(changed, ", ") .. " changed")
    pattern_verify(d, lba, count, seed ~ 1, mask, {}, all_bits(count),
                   "VERIFY_TEST_PATTERN " .. what .. " with another SEED")
    pattern_verify(d, lba + 1, 10, seed, mask, {}, all_bits(10),
                   "VERIFY_TEST_PATTERN " .. d.name .. " from the second sector of the pattern")
  end

  -- A retransmitted WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN get the kept
  -- response.
  local function pattern_repeat(d, lba, count)
    local s = next_seq()
    local bytes = frame(WRITE_TEST_PATTERN, s, pat_req(d.h, RANDOM, count, at(d, lba), random_params(0xCAFEF00D, 0)))
    pattern_write(d, lba, count, 0xCAFEF00D, 0, "WRITE_TEST_PATTERN " .. d.name .. " sent once",
                  { seq = s, bytes = bytes })
    local w = ata.writes
    pattern_write(d, lba, count, 0xCAFEF00D, 0, "WRITE_TEST_PATTERN " .. d.name .. " sent again",
                  { seq = s, bytes = bytes, kept = true })
    if d.ata then
      check(ata.writes == w, "WRITE_TEST_PATTERN %s sent again: %d ATA writes", d.name, ata.writes - w)
    end
    s = next_seq()
    bytes = frame(VERIFY_TEST_PATTERN, s, pat_req(d.h, RANDOM, count, at(d, lba), random_params(0xCAFEF00D, 1)))
    local first
    for n = 1, 2 do
      local f = pattern_verify(d, lba, count, 0xCAFEF00D, 1, {}, all_bits(count),
                               "VERIFY_TEST_PATTERN " .. d.name .. " sent " .. n .. " times",
                               { seq = s, bytes = bytes, kept = n == 2 })
      if f then
        if n == 1 then first = f.payload
        else check(f.payload == first, "VERIFY_TEST_PATTERN sent twice: the responses differ") end
      end
    end
  end

  -- -------------------------------------------------------------------------
  -- Floppy drives
  -- -------------------------------------------------------------------------
  local motor_line, no_notes, identify_fl, floppies
  do
    local function image_of(d)
      return manager.machine.images[string.format(":fdc:%s:35dd", d.name:sub(3))]
    end

    -- Whether the motor of `d` is on.
    function motor_line(d)
      return motor[tonumber(d.name:sub(3))]
    end

    -- MEDIA_CHANGED for `d`, which must arrive within one poll and a half, and
    -- no more than `most` of them in the poll after it.
    local function media_changed(d, what, most)
      most = most or 1
      local n = 0
      local function take()
        local i = 1
        while i <= #notes do
          local p = notes[i].payload
          if p:byte(1) == MEDIA_CHANGED and p:byte(5) == d.h then
            table.remove(notes, i)
            n = n + 1
          else
            i = i + 1
          end
        end
      end
      local t0 = now()
      while n == 0 and now() - t0 < MEDIA_POLL * 2 do
        poll(0.05, what)
        take()
      end
      local took = now() - t0
      if n > 0 then
        poll(MEDIA_POLL + 0.5, what)
        take()
      end
      check(n >= 1 and n <= most, "%s: %d MEDIA_CHANGED for %s in %.1f s, wanted 1%s",
            what, n, d.name, took, most > 1 and (" to " .. most) or "")
    end

    -- No notification and no other frame for `secs`.
    function no_notes(secs, what)
      poll(secs, what)
      check(#notes == 0, "%s: %d notifications", what, #notes)
      notes = {}
    end

    function identify_fl(d, flags)
      local what = "IDENTIFY " .. d.name
      local f = transact(IDENTIFY, drive_req(d.h))
      if not status_is(f, ST.OK, what) or not len_is(f, 88, what) then return end
      local r = parse_identify(f.payload)
      check(r.type == TYPE_FLOPPY, "%s: TYPE $%02X, wanted floppy", what, r.type)
      check(r.flags == flags, "%s: FLAGS $%02X, wanted $%02X", what, r.flags, flags)
      check(r.sector == SECTOR, "%s: SECTOR_SIZE %d", what, r.sector)
      check(r.cap == 0 and r.cyl == 0 and r.heads == 0 and r.spt == 0,
            "%s: %d sectors, %d/%d/%d, wanted 0", what, r.cap, r.cyl, r.heads, r.spt)
      check(r.detects == 0x0E, "%s: DETECTS $%02X, wanted $0E", what, r.detects)
      check(r.density == (flags & 0x02) >> 1, "%s: DENSITY %d, wanted %d", what, r.density,
            (flags & 0x02) >> 1)
      check(r.rsv == "\0\0", "%s: reserved bytes 6-7 not 0", what)
      local model = d.name .. " 3.5in DD"
      check(r.model == model .. string.rep(" ", 40 - #model),
            "%s: MODEL '%s', wanted '%s'", what, r.model, model)
      check(r.serial .. r.fw == string.rep(" ", 28),
            "%s: SERIAL and FIRMWARE are not spaces", what)
    end

    -- A TRACK_ERROR response whose DONE and RETRIES are `done` and `retries`.
    -- `failed` is FAILED, for COPY_TRACK.
    local function track_error(f, done, what, retries, failed)
      failure_ok(f, ST.TRACK_ERROR, { head = string.char(0, 0, 0, failed or 0), done = done,
                                      retries = retries }, what)
    end

    -- The address of sector `n` of a DD disk, counted from the start of its
    -- image.
    local function fl(n) return at({}, n) end

    local function track_name(t) return string.format("track %d side %d", t // 2, t % 2) end

    -- Every sector of the disk, in WRITEs of whole tracks and of parts of a
    -- track.
    local FL_WSIZES = { 11, 11, 4, 7, 11, 3, 8, 11, 1, 10, 6, 5, 11, 2, 9 }

    local function write_all(d)
      local lba, i = 0, 1
      local before = failed
      local t0 = now()
      while lba < FL_CAP do
        local n = math.min(FL_WSIZES[i], most(d, lba))
        local what = string.format("WRITE %s, %d at %d", d.name, n, lba)
        if not write_ok(d, lba, rand_bytes(n * SECTOR), what) then break end
        lba = lba + n
        i = i % #FL_WSIZES + 1
      end
      check(lba == FL_CAP, "WRITE %s: stopped at sector %d of %d", d.name, lba,
            FL_CAP)
      if failed == before then
        say("%s: %d sectors written in %.1f emulated seconds", d.name, FL_CAP,
            now() - t0)
      end
    end

    -- Addresses that aren't on a DD disk, each with a COUNT.
    local OFF_TRACK = {
      { 1, chs(80, 0, 0), "track 80" }, { 1, chs(256, 0, 0), "track 256" },
      { 1, chs(0xFFFF, 0, 0), "track 65535" }, { 1, chs(0, 2, 0), "side 2" },
      { 1, chs(0, 255, 0), "side 255" }, { 1, chs(0, 0, 0, 1), "DRIVE_NUMBER 1" },
      { 1, chs(3, 1, 11), "sector 11" }, { 1, chs(3, 1, 256), "sector 256" },
      { 1, chs(3, 1, 0xFFFF), "sector 65535" }, { 2, chs(3, 1, 10), "2 from sector 10" },
      { 11, chs(3, 1, 1), "11 from sector 1" }, { 12, chs(3, 1, 0), "12 from sector 0" },
    }

    -- Whether the map displays `d`, with each { track, state } in `marks`.
    local function map_is(d, marks, what)
      local unit = mem:read_u8(MAP_UNIT)
      check(unit == tonumber(d.name:sub(3)), "%s: the track map is of DF%d, wanted %s", what, unit, d.name)
      for _, m in ipairs(marks) do
        local v = mem:read_u8(FL_MAP + m[1] // 2 + m[1] % 2 * 80)
        check(v == m[2], "%s: %s is %d in the map, wanted %d", what, track_name(m[1]), v, m[2])
      end
    end

    local function spoiled(n, what)
      local t = {}
      for i = 1, n do t[i] = what or true end
      return t
    end
    local function set_of(list)
      local t = {}
      for _, n in ipairs(list) do t[n] = true end
      return t
    end

    -- FORMAT_TRACK of a whole DD track, which must succeed.  The track is then
    -- zeros.
    local function format_ok(d, t, what, retries)
      local f = transact(FORMAT_TRACK, rw_req(d.h, FL_SPT, fl(t * FL_SPT)))
      if not status_is(f, ST.OK, what) or not len_is(f, 4, what) then return end
      check(f.payload == be32(retries or 0), "%s: payload %s, wanted RETRIES %d", what,
            hex(f.payload), retries or 0)
      progress_ok(f, FL_SPT, what)
      say("%s: %.0f ms from request to response", what, (f.at - f.sent) * 1000)
      expect.written = expect.written + FL_SPT
      for i = 0, FL_SPT - 1 do d.sect[t * FL_SPT + i] = string.rep("\0", SECTOR) end
    end

    -- COPY_TRACK of `count` sectors, which must succeed with `o.retries` and the
    -- bits in `o.unreadable` set and no others.  An unreadable sector is copied
    -- as zeros.
    local function copy_ok(from, lba, count, to, to_lba, what, o)
      o = o or {}
      watching, watched = {}, nil
      local f = transact(COPY_TRACK, copy_req(from.h, count, fl(lba), to.h, fl(to_lba)), o)
      local seen = watching
      watching = nil
      if not status_is(f, ST.OK, what) then return end
      local b = bmp_len(count)
      if not len_is(f, 4 + 2 * b, what) then return end
      check(f.payload:sub(1, 4) == be32(o.retries or 0), "%s: reserved and RETRIES %s, wanted RETRIES %d",
            what, hex(f.payload:sub(1, 4)), o.retries or 0)
      local unreadable = bitmap(count, o.unreadable or {})
      check(f.payload:sub(5, 4 + b) == unreadable, "%s: UNREADABLE %s, wanted %s", what,
            hex(f.payload:sub(5, 4 + b)), hex(unreadable))
      check(f.payload:sub(5 + b) == bitmap(count, {}), "%s: UNWRITTEN %s, wanted none", what,
            hex(f.payload:sub(5 + b)))
      progress_ok(f, count, what, o.progress)
      if o.kept then return f end
      say("%s: %.0f ms from request to response", what, (f.at - f.sent) * 1000)
      expect.written = expect.written + count
      local data = {}
      for i = 0, count - 1 do
        if bit(unreadable, i) then data[i] = string.rep("\0", SECTOR)
        else
          expect.read = expect.read + 1
          data[i] = from.sect[lba + i]
        end
      end
      for i = 0, count - 1 do to.sect[to_lba + i] = data[i] end
      -- The status line and the spinner follow the drive in use: a read of DRIVE,
      -- then a write to TO_DRIVE.  The first value is what the last command left.
      local function key(op, d) return op * 256 + IX_DF0 + tonumber(d.name:sub(3)) end
      local reads, wrote = key(OP_READ, from), key(OP_WRITE, to)
      if seen[1] ~= reads then table.remove(seen, 1) end
      check(#seen == 2 and seen[1] == reads and seen[2] == wrote,
            "%s: activity displayed %s, wanted %d %d", what, table.concat(seen, " "), reads, wrote)
      map_is(to, { { to_lba // FL_SPT, o.unreadable and MAP_ERR or MAP_DONE } }, what)
      return f
    end

    local function floppy_ranges()
      local df0, df1 = DRV.DF0, DRV.DF1
      local one = rand_bytes(SECTOR)
      section("floppy requests that don't fit the track")
      for _, r in ipairs(OFF_TRACK) do
        local n, a, name = r[1], r[2], r[3]
        local p = random_params(1, 0)
        fails(READ, rw_req(df0.h, n, a), ST.OUT_OF_RANGE, "READ DF0 " .. name)
        fails(WRITE, rw_req(df0.h, n, a) .. one:rep(n), ST.OUT_OF_RANGE, "WRITE DF0 " .. name)
        fails(WRITE, rw_req(df1.h, n, a) .. one:rep(n), ST.OUT_OF_RANGE,
              "WRITE DF1, write-protected, " .. name)
        fails(WRITE_TEST_PATTERN, pat_req(df0.h, RANDOM, n, a, p), ST.OUT_OF_RANGE,
              "WRITE_TEST_PATTERN DF0 " .. name)
        fails(VERIFY_TEST_PATTERN, pat_req(df0.h, RANDOM_SECTOR, n, a, p), ST.OUT_OF_RANGE,
              "VERIFY_TEST_PATTERN DF0 " .. name)
        copy_fails(copy_req(df0.h, n, a, df1.h, fl(0)), ST.OUT_OF_RANGE, 0,
                   "COPY_TRACK from DF0 " .. name)
        if n < 12 then
          copy_fails(copy_req(df1.h, n, fl(0), df0.h, a), ST.OUT_OF_RANGE, 1,
                     "COPY_TRACK to DF0 " .. name)
        end
      end
      for _, size in ipairs({ 0, 256, 508, 1024 }) do
        fails(READ, rw_req(df0.h, 1, chs(80, 0, 0), 0, size), ST.BAD_REQUEST,
              string.format("READ DF0 SECTOR_SIZE %d at track 80", size))
      end
      -- The reserved bytes of an address are ignored.
      local f = transact(READ, rw_req(df0.h, 2, chs(2, 1, 3, 0, "\xFF\xFF"), 0xFF))
      if status_is(f, ST.OK, "READ DF0 with reserved bytes set") then
        expect.read = expect.read + 2
        check(f.payload == df0.sect[5 * FL_SPT + 3] .. df0.sect[5 * FL_SPT + 4],
              "READ DF0 track 2 side 1 sector 3: not the disk")
      end
      read_range(df0, 0, 88, "nothing written, DF0 read back")
    end

    local function floppy_patterns()
      local df0, df1, df2 = DRV.DF0, DRV.DF1, DRV.DF2

      section("floppy WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN that fail")
      pattern_failures(df0, df2)
      local p = random_params(1, 0)
      fails(WRITE_TEST_PATTERN, pat_req(df1.h, RANDOM, 11, fl(22), p), ST.WRITE_PROTECTED,
            "WRITE_TEST_PATTERN DF1, write-protected")
      fails(WRITE_TEST_PATTERN, pat_req(df1.h, RANDOM, 1, fl(FL_CAP), p), ST.OUT_OF_RANGE,
            "WRITE_TEST_PATTERN DF1 at CAPACITY, write-protected")
      fails(WRITE_TEST_PATTERN, pat_req(df1.h, RANDOM, 1, fl(0), random_params(0, 0)),
            ST.BAD_REQUEST, "WRITE_TEST_PATTERN DF1 SEED 0, write-protected")
      pattern_verify(df1, 22, 11, 1, 0, {}, all_bits(11),
                     "VERIFY_TEST_PATTERN DF1, a write-protected disk without the pattern")
      read_range(df0, 0, 22, "failed, DF0 read back")

      section("floppy test patterns by address")
      pattern_ranges(df0, { { 22, 11 }, { 27, 6 }, { 46, 9 }, { 100, 10 }, { 150, 1 }, { 60, 5 } })

      section("floppy VERIFY_TEST_PATTERN bitmaps")
      pattern_bits(df0, 198, 11, { 0, 7, 8, 10 })

      section("floppy VERIFY_TEST_PATTERN reads the disk")
      -- READ leaves track 30 in the Disk Manager ROM's one-track cache, so the
      -- READ after WRITE_TEST_PATTERN matches only if WRITE_TEST_PATTERN
      -- dropped it.  A READ of DF1 replaces what the Amiga holds before
      -- VERIFY_TEST_PATTERN of track 31, so that matches only if it reads the
      -- disk.
      read_ok(df0, 30 * FL_SPT, FL_SPT, "READ DF0 track 30")
      pattern_write(df0, 30 * FL_SPT, FL_SPT, 0x12345678, 0, "WRITE_TEST_PATTERN DF0 track 30")
      read_ok(df0, 30 * FL_SPT, FL_SPT, "READ DF0 track 30 after WRITE_TEST_PATTERN")
      pattern_write(df0, 31 * FL_SPT, FL_SPT, 0x87654321, 0x0F0F0F0F,
                    "WRITE_TEST_PATTERN DF0 track 31")
      read_ok(df1, 3 * FL_SPT, FL_SPT, "READ DF1 track 3")
      pattern_verify(df0, 31 * FL_SPT, FL_SPT, 0x87654321, 0x0F0F0F0F, {}, {},
                     "VERIFY_TEST_PATTERN DF0 track 31 after a READ of DF1")
      pattern_verify(df0, 30 * FL_SPT, FL_SPT, 0x12345678, 0, {}, {},
                     "VERIFY_TEST_PATTERN DF0 track 30")

      section("floppy WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN retransmitted")
      pattern_repeat(df0, 32 * FL_SPT, FL_SPT)
      pattern_repeat(df0, 33 * FL_SPT + 4, 6)
      read_range(df0, 30 * FL_SPT, 34 * FL_SPT, "tracks 30 to 33, read back")

      section("floppy WRITE_TEST_PATTERN of the whole disk")
      local mask = 0x80808080
      local t0 = now()
      for t = 0, 159 do
        pattern_write(df0, t * FL_SPT, FL_SPT, seed_of(t), mask, "WRITE_TEST_PATTERN DF0 " .. track_name(t),
                      { gen = t % 2 == 0 and RANDOM or RANDOM_SECTOR })
      end
      local tw = now() - t0
      t0 = now()
      for t = 0, 159 do
        pattern_verify(df0, t * FL_SPT, FL_SPT, seed_of(t), mask, {}, {},
                       "VERIFY_TEST_PATTERN DF0 " .. track_name(t),
                       { gen = t % 2 == 0 and RANDOM or RANDOM_SECTOR })
      end
      say("WRITE_TEST_PATTERN %.0f ms a track, VERIFY_TEST_PATTERN %.0f ms a track, " ..
          "request to response", tw * 1000 / 160, (now() - t0) * 1000 / 160)
      read_all(df0)
      pattern_verify(df0, 0, FL_SPT, seed_of(0), ~mask & 0xFFFFFFFF, {}, all_bits(FL_SPT),
                     "VERIFY_TEST_PATTERN DF0 with the inverse MASK")
    end

    local function floppy_retries()
      local df0 = DRV.DF0
      local seed, mask = 0x5EED5EED, 0
      local lba = 20 * FL_SPT
      local function verify(unreadable, retries, what)
        pattern_verify(df0, lba, 11, seed, mask, unreadable, {},
                       "VERIFY_TEST_PATTERN " .. what, { retries = retries })
      end

      section("floppy retries")
      pattern_write(df0, lba, 11, seed, mask, "WRITE_TEST_PATTERN DF0 track 20")
      faults.read = spoiled(2)
      verify({}, 2, "a track read at the third try")
      faults.read = spoiled(4)
      verify({}, 4, "a track read at the fifth try")
      faults.read = spoiled(5)
      verify(all_bits(11), 4, "a track never read")
      map_is(df0, { { 20, MAP_ERR } }, "a track never read")
      verify({}, 0, "after the retries")
      map_is(df0, { { 20, MAP_DONE } }, "a track read")
      faults.read = spoiled(5, set_of({ 0, 7, 8 }))
      verify({ 0, 7, 8 }, 4, "a track with sectors 0, 7 and 8 never read")
      faults.read = { set_of({ 3 }), set_of({ 4 }) }
      verify({}, 1, "a track whose sectors are read in two tries")
      faults.read = spoiled(5, set_of({ 7 }))
      pattern_verify(df0, lba + 6, 4, seed, mask, { 1 }, { 0, 2, 3 },
                     "VERIFY_TEST_PATTERN of sectors 6 to 9 with 7 never read", { retries = 4 })

      -- DONE is the sectors before the first that couldn't be read.
      faults.read = spoiled(5, set_of({ 6, 9 }))
      track_error(transact(READ, rw_req(df0.h, 11, fl(lba))), 6, "READ with sectors 6 and 9 never read", 4)
      faults.read = spoiled(5, set_of({ 6, 9 }))
      track_error(transact(READ, rw_req(df0.h, 3, fl(lba + 7))), 2, "READ from sector 7 with 9 never read", 4)
      faults.read = spoiled(5, set_of({ 6, 9 }))
      read_ok(df0, lba, 6, "READ of the sectors before 6")
      no_faults()

      -- The same pattern at the same address, so a track written by a command
      -- that fails holds what it held.
      faults.write = spoiled(1)
      pattern_write(df0, lba, 11, seed, mask, "WRITE_TEST_PATTERN a track written twice", { retries = 1 })
      faults.write = spoiled(2)
      track_error(transact(WRITE_TEST_PATTERN,
                           pat_req(df0.h, RANDOM, 11, fl(lba), random_params(seed, mask))),
                  0, "WRITE_TEST_PATTERN of a track never written", 1)
      map_is(df0, { { 20, MAP_ERR } }, "a track never written")
      faults.read = spoiled(1)
      faults.write = spoiled(1)
      pattern_write(df0, 21 * FL_SPT + 2, 5, seed, mask,
                    "WRITE_TEST_PATTERN part of a track read twice and written twice", { retries = 2 })

      local data = {}
      for n = 0, 10 do data[#data + 1] = df0.sect[22 * FL_SPT + n] end
      faults.read = spoiled(10)
      track_error(transact(WRITE, rw_req(df0.h, 11, fl(22 * FL_SPT)) .. table.concat(data)),
                  0, "WRITE of a track that never verifies", 9)
      no_faults()
      read_range(df0, lba, lba + 4 * FL_SPT, "the retried tracks, read back")
    end

    local function floppy_format()
      local df0, df1, df2 = DRV.DF0, DRV.DF1, DRV.DF2
      local hd0 = DRV.HD0
      local whole = rw_req(df0.h, FL_SPT, fl(0))

      section("FORMAT_TRACK that fails")
      fails(FORMAT_TRACK, "", ST.BAD_REQUEST, "FORMAT_TRACK with LEN 0")
      fails(FORMAT_TRACK, whole:sub(1, 12), ST.BAD_REQUEST, "FORMAT_TRACK with LEN 12")
      fails(FORMAT_TRACK, rw_req(ABSENT[1], 0, fl(0)):sub(1, 12), ST.BAD_REQUEST,
            "FORMAT_TRACK to no drive with LEN 12")
      fails(FORMAT_TRACK, rw_req(ABSENT[1], 0, fl(FL_CAP)), ST.NO_DRIVE, "FORMAT_TRACK to no drive, COUNT 0")
      fails(FORMAT_TRACK, rw_req(hd0.h, 0, -1), ST.UNSUPPORTED, "FORMAT_TRACK HD0, COUNT 0 at 2^64 - 1")
      fails(FORMAT_TRACK, rw_req(df2.h, 0, fl(FL_CAP)), ST.NO_MEDIA,
            "FORMAT_TRACK DF2, with no disk, COUNT 0 at track 80")
      for _, n in ipairs({ 0, 1, 10, 12, 22, 267, 0x1000B }) do
        fails(FORMAT_TRACK, rw_req(df0.h, n, chs(80, 0, 0)), ST.BAD_REQUEST,
              string.format("FORMAT_TRACK DF0 COUNT %d at track 80", n))
      end
      for _, n in ipairs({ 1, 256 }) do
        fails(FORMAT_TRACK, rw_req(df0.h, FL_SPT, chs(80, 0, n)), ST.BAD_REQUEST,
              string.format("FORMAT_TRACK DF0 from sector %d of track 80", n))
      end
      for _, size in ipairs({ 0, 256, 1024 }) do
        fails(FORMAT_TRACK, rw_req(df0.h, FL_SPT, chs(80, 0, 0), 0, size), ST.BAD_REQUEST,
              string.format("FORMAT_TRACK DF0 SECTOR_SIZE %d at track 80", size))
      end
      for _, a in ipairs({ { chs(80, 0, 0), "track 80" }, { chs(65535, 0, 0), "track 65535" },
                           { chs(0, 2, 0), "side 2" }, { chs(0, 0, 0, 1), "DRIVE_NUMBER 1" } }) do
        fails(FORMAT_TRACK, rw_req(df0.h, FL_SPT, a[1]), ST.OUT_OF_RANGE, "FORMAT_TRACK DF0 " .. a[2])
        fails(FORMAT_TRACK, rw_req(df1.h, FL_SPT, a[1]), ST.OUT_OF_RANGE,
              "FORMAT_TRACK DF1, write-protected, " .. a[2])
      end
      fails(FORMAT_TRACK, rw_req(df1.h, 10, fl(0)), ST.BAD_REQUEST,
            "FORMAT_TRACK DF1, write-protected, COUNT 10")
      fails(FORMAT_TRACK, rw_req(df1.h, FL_SPT, fl(0)), ST.WRITE_PROTECTED, "FORMAT_TRACK DF1, write-protected")
      read_range(df0, 0, 22, "FORMAT_TRACK failed, DF0 read back")
      read_range(df1, 0, 22, "FORMAT_TRACK failed, DF1 read back")

      section("FORMAT_TRACK")
      -- READ leaves track 45 in the Disk Manager ROM's one-track cache.
      read_ok(df0, 45 * FL_SPT, FL_SPT, "READ DF0 track 45")
      for _, t in ipairs({ 45, 0, 159, 46 }) do
        format_ok(df0, t, "FORMAT_TRACK DF0 " .. track_name(t))
        map_is(df0, { { t, MAP_DONE } }, "FORMAT_TRACK DF0 " .. track_name(t))
      end
      status_line_is("Writing DF0 track 23 side 0", nil, "FORMAT_TRACK DF0 track 23 side 0")
      read_ok(df0, 46 * FL_SPT, FL_SPT, "READ DF0 the track formatted last")
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF0")
      for _, t in ipairs({ 0, 45, 159 }) do
        read_range(df0, math.max(t - 1, 0) * FL_SPT, math.min(t + 2, 160) * FL_SPT,
                   "FORMAT_TRACK DF0 " .. track_name(t) .. ", read back")
      end
      local s = next_seq()
      local bytes = frame(FORMAT_TRACK, s, rw_req(df0.h, FL_SPT, fl(47 * FL_SPT), 0xFF) .. "\xEE\xEE\xEE\xEE")
      status_is(transact(FORMAT_TRACK, nil, { seq = s, bytes = bytes }), ST.OK,
                "FORMAT_TRACK with offset 1 set and LEN 20")
      expect.written = expect.written + FL_SPT
      for i = 0, 10 do df0.sect[47 * FL_SPT + i] = string.rep("\0", SECTOR) end
      local dma = disk_dma
      local k = transact(FORMAT_TRACK, nil, { seq = s, bytes = bytes, kept = true })
      check(status_is(k, ST.OK, "FORMAT_TRACK sent again") and disk_dma == dma,
            "FORMAT_TRACK sent again: floppy DMA started %d times", disk_dma - dma)
      write_ok(df0, 47 * FL_SPT + 3, rand_bytes(4 * SECTOR), "WRITE to the track formatted")
      read_ok(df0, 47 * FL_SPT, FL_SPT, "READ the track formatted then written")

      section("FORMAT_TRACK that is retried")
      faults.write = spoiled(1)
      faults.read = spoiled(2)
      format_ok(df0, 48, "FORMAT_TRACK written twice and read back at the third try", 3)
      faults.read = spoiled(10, set_of({ 10 }))
      track_error(transact(FORMAT_TRACK, rw_req(df0.h, FL_SPT, fl(48 * FL_SPT))), 0,
                  "FORMAT_TRACK whose sector 10 never verifies", 9)
      map_is(df0, { { 48, MAP_ERR } }, "FORMAT_TRACK that fails")
      no_faults()
      read_range(df0, 47 * FL_SPT, 50 * FL_SPT, "the tracks formatted, read back")
    end

    local function floppy_copy()
      local df0, df1, df2 = DRV.DF0, DRV.DF1, DRV.DF2
      local hd0, none = DRV.HD0, ABSENT[1]

      section("COPY_TRACK that fails")
      fails(COPY_TRACK, "", ST.BAD_REQUEST, "COPY_TRACK with LEN 0")
      fails(COPY_TRACK, copy_req(none, 1, fl(0), none, fl(0)):sub(1, 20), ST.BAD_REQUEST,
            "COPY_TRACK with no drives and LEN 20")
      copy_fails(copy_req(none, 0, fl(0), none, fl(0)), ST.NO_DRIVE, 0, "COPY_TRACK with no drives")
      copy_fails(copy_req(none, 1, fl(0), df1.h, fl(0)), ST.NO_DRIVE, 0, "COPY_TRACK from no drive")
      copy_fails(copy_req(hd0.h, 0, 0, none, fl(0)), ST.NO_DRIVE, 1, "COPY_TRACK from HD0 to no drive")
      fails(COPY_TRACK, copy_req(hd0.h, 1, 0, df2.h, fl(0)), ST.UNSUPPORTED, "COPY_TRACK from HD0 to DF2")
      fails(COPY_TRACK, copy_req(df2.h, 1, fl(0), hd0.h, be64(0)), ST.UNSUPPORTED, "COPY_TRACK from DF2 to HD0")
      copy_fails(copy_req(df2.h, 0, fl(FL_CAP), df1.h, fl(0)), ST.NO_MEDIA, 0,
                 "COPY_TRACK from DF2, with no disk, COUNT 0 at track 80")
      copy_fails(copy_req(df0.h, 0, fl(FL_CAP), df2.h, fl(FL_CAP)), ST.NO_MEDIA, 1,
                 "COPY_TRACK to DF2, with no disk, COUNT 0 at track 80")
      fails(COPY_TRACK, copy_req(df0.h, 0, fl(FL_CAP), df1.h, fl(0)), ST.BAD_REQUEST, "COPY_TRACK COUNT 0")
      fails(COPY_TRACK, copy_req(df0.h, MAX_COUNT + 1, fl(FL_CAP), df1.h, fl(0)), ST.BAD_REQUEST,
            "COPY_TRACK COUNT MAX_COUNT + 1")
      fails(COPY_TRACK, rw_req(df0.h, 1, fl(FL_CAP), df1.h, 256) .. fl(0), ST.BAD_REQUEST,
            "COPY_TRACK SECTOR_SIZE 256")
      copy_fails(copy_req(df0.h, 1, fl(FL_CAP), df1.h, fl(FL_CAP)), ST.OUT_OF_RANGE, 0,
                 "COPY_TRACK from track 80 to track 80")
      copy_fails(copy_req(df0.h, 1, fl(0), df1.h, fl(FL_CAP)), ST.OUT_OF_RANGE, 1,
                 "COPY_TRACK to track 80 of DF1, write-protected")
      copy_fails(copy_req(df0.h, FL_SPT, fl(0), df1.h, fl(0)), ST.WRITE_PROTECTED, 1,
                 "COPY_TRACK to DF1, write-protected")
      read_range(df1, 0, 22, "COPY_TRACK failed, DF1 read back")

      section("COPY_TRACK")
      copy_ok(df1, 6 * FL_SPT, FL_SPT, df0, 6 * FL_SPT, "COPY_TRACK DF1 track 3 side 0 to DF0")
      check(motor[0] and motor[1], "both motors are on after a COPY_TRACK: %s", motors_on())
      local starts = motor_starts
      copy_ok(df1, 7 * FL_SPT, FL_SPT, df0, 7 * FL_SPT, "COPY_TRACK DF1 track 3 side 1 to DF0")
      check(motor_starts == starts, "a second COPY_TRACK started a motor %d times", motor_starts - starts)
      map_is(df0, { { 6, MAP_DONE }, { 7, MAP_DONE }, { 8, MAP_NONE } }, "after two COPY_TRACKs")
      status_line_is("Writing DF0 track 3 side 1", nil, "COPY_TRACK to DF0 track 3 side 1")
      copy_ok(df1, 0, FL_SPT, df0, 159 * FL_SPT, "COPY_TRACK DF1 track 0 side 0 to DF0 track 79 side 1")
      copy_ok(df1, 9 * FL_SPT + 2, 5, df0, 12 * FL_SPT + 6, "COPY_TRACK of 5 sectors to others")
      copy_ok(df1, 10 * FL_SPT + 10, 1, df0, 13 * FL_SPT, "COPY_TRACK of 1 sector")
      copy_ok(df0, 14 * FL_SPT, FL_SPT, df0, 15 * FL_SPT, "COPY_TRACK from DF0 to another track of DF0")
      copy_ok(df0, 14 * FL_SPT + 1, 4, df0, 14 * FL_SPT + 6, "COPY_TRACK to other sectors of the same track")
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF0")
      check(motor[1] and not motor[0], "only DF1's motor is on after a READ of it: %s", motors_on())
      read_range(df0, 5 * FL_SPT, 17 * FL_SPT, "COPY_TRACK, DF0 read back")
      read_range(df0, 158 * FL_SPT, FL_CAP, "COPY_TRACK, DF0 read back")

      local s = next_seq()
      local o = { seq = s, bytes = frame(COPY_TRACK, s, copy_req(df1.h, 11, fl(110), df0.h, fl(165))) }
      local a = copy_ok(df1, 110, 11, df0, 165, "COPY_TRACK sent once", o)
      local dma = disk_dma
      o.kept = true
      local b = copy_ok(df1, 110, 11, df0, 165, "COPY_TRACK sent again", o)
      check(a and b and a.payload == b.payload and disk_dma == dma,
            "COPY_TRACK sent again: floppy DMA started %d times", disk_dma - dma)
      read_ok(df0, 165, 11, "READ the track copied")

      section("COPY_TRACK that is retried")
      faults.read = spoiled(2)
      faults.write = spoiled(1)
      copy_ok(df1, 22, 11, df0, 33, "COPY_TRACK read at the third try and written twice", { retries = 3 })
      faults.read = spoiled(5)
      copy_ok(df1, 22, 11, df0, 44, "COPY_TRACK of a track never read",
              { retries = 4, unreadable = all_bits(11) })
      faults.read = spoiled(5, set_of({ 0, 7, 8 }))
      copy_ok(df1, 33, 11, df0, 55, "COPY_TRACK with sectors 0, 7 and 8 never read",
              { retries = 4, unreadable = { 0, 7, 8 } })
      faults.read = spoiled(5, set_of({ 4 }))
      copy_ok(df1, 55 + 3, 5, df0, 66 + 5, "COPY_TRACK of sectors 3 to 7 with 4 never read",
              { retries = 4, unreadable = { 1 } })
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF0")
      read_range(df0, 22, 88, "COPY_TRACK with sectors never read, DF0 read back")

      copy_ok(df1, 77, 11, df0, 77, "COPY_TRACK")
      faults.write = spoiled(2)
      track_error(transact(COPY_TRACK, copy_req(df1.h, 11, fl(77), df0.h, fl(77))), 0,
                  "COPY_TRACK to a track never written", 1, 1)
      expect.read = expect.read + 11
      map_is(df0, { { 7, MAP_ERR } }, "COPY_TRACK to a track never written")
      -- The track's other sectors are read before part of it is written.
      faults.read = { false, true, true, true, true, true }
      track_error(transact(COPY_TRACK, copy_req(df1.h, 3, fl(88), df0.h, fl(88))), 0,
                  "COPY_TRACK to part of a track never read", 4, 1)
      expect.read = expect.read + 3
      no_faults()
      read_range(df0, 77, 99, "COPY_TRACK that failed, DF0 read back")
    end

    local function floppy_change(one)
      local df0 = DRV.DF0
      local img = image_of(df0)

      section("floppy disk change")
      -- FL_TRACK now holds track 5, so a READ of it after the change must come
      -- from the new disk.
      read_ok(df0, 55, 11, "READ DF0 track 5")
      img:unload()
      media_changed(df0, "DF0 taken out")

      -- MAME's ADF writer decodes each track into one buffer and writes the
      -- buffer out.  It loses a sector whose header checksum starts past the
      -- index, so that sector keeps the previous track's copy, or on track 0
      -- whatever the buffer held, since MAME doesn't clear it.  A track written by
      -- the Amiga starts wherever the disk happens to be, so most have one such
      -- sector.  Any other difference is a fault.
      local back = sectors_of(read_file(ADF.ADF0), ADF.ADF0)
      local wrong, lost, twice = 0, 0, 0
      for t = 0, FL_CAP // 11 - 1 do
        local n = 0
        for i = t * 11, t * 11 + 10 do
          if back[i] ~= df0.sect[i] then
            if t == 0 or back[i] == back[i - 11] then n = n + 1
            else wrong = wrong + 1 end
          end
        end
        lost = lost + n
        if n > 1 then twice = twice + 1 end
      end
      say("the ADF MAME wrote back: %d sectors lost by its ADF writer", lost)
      check(wrong == 0, "the ADF MAME wrote back: %d sectors differ from what " ..
            "the WRITEs sent and are not the previous track's", wrong)
      check(twice == 0, "the ADF MAME wrote back: %d tracks lost more than one " ..
            "sector", twice)

      fails(READ, rw_req(df0.h, 1, fl(0)), ST.NO_MEDIA, "READ DF0 with no disk")
      fails(READ, rw_req(df0.h, 0, fl(FL_CAP)), ST.NO_MEDIA,
            "READ DF0 with no disk, COUNT 0 at CAPACITY")
      fails(WRITE, rw_req(df0.h, 1, fl(0)) .. one, ST.NO_MEDIA, "WRITE DF0 with no disk")
      fails(FLUSH, drive_req(df0.h), ST.NO_MEDIA, "FLUSH DF0 with no disk")
      local df1, df2 = DRV.DF1, DRV.DF2
      fails(FORMAT_TRACK, rw_req(df0.h, FL_SPT, fl(0)), ST.NO_MEDIA, "FORMAT_TRACK DF0 with no disk")
      copy_fails(copy_req(df0.h, 11, fl(0), df1.h, fl(0)), ST.NO_MEDIA, 0, "COPY_TRACK from DF0 with no disk")
      copy_fails(copy_req(df1.h, 11, fl(0), df0.h, fl(0)), ST.NO_MEDIA, 1, "COPY_TRACK to DF0 with no disk")
      copy_fails(copy_req(df2.h, 11, fl(0), df0.h, fl(0)), ST.NO_MEDIA, 0, "COPY_TRACK with no disk in either")
      fails(IDENTIFY, drive_req(df0.h), ST.MEDIA_CHANGED,
            "IDENTIFY DF0 once the disk is out")
      identify_fl(df0, 0x01)

      img:load(ADF.ADF_ALT)
      df0.sect = sectors_of(read_file(ADF.ADF_ALT), ADF.ADF_ALT)
      media_changed(df0, "another disk put in DF0")
      -- NO_MEDIA for TO_DRIVE comes before MEDIA_CHANGED for DRIVE, which leaves
      -- DF0's media changed flag set.
      copy_fails(copy_req(df0.h, 11, fl(0), df2.h, fl(0)), ST.NO_MEDIA, 1,
                 "COPY_TRACK from another disk in DF0 to DF2 with no disk")
      fails(READ, rw_req(df0.h, 0, fl(FL_CAP)), ST.MEDIA_CHANGED,
            "READ DF0 with COUNT 0 at CAPACITY once another disk is in")
      read_ok(df0, 55, 11, "READ DF0 track 5 of the other disk")
      read_range(df0, 0, 22, "READ DF0 tracks 0 and 1 of the other disk")
      identify_fl(df0, 0x03)

      section("floppy disk swapped between two requests")
      img:unload()
      img:load(ADF.ADF0)
      df0.sect = back
      media_changed(df0, "DF0 swapped", 2)
      local s = next_seq()
      local bytes = frame(READ, s, rw_req(df0.h, 11, fl(55)))
      fails(READ, nil, ST.MEDIA_CHANGED, "READ DF0 once the first disk is back",
            { seq = s, bytes = bytes })
      -- The response is lost.  The retransmission gets the kept response, not
      -- the sectors the READ would now return.
      fails(READ, nil, ST.MEDIA_CHANGED, "READ DF0 retransmitted after MEDIA_CHANGED",
            { seq = s, bytes = bytes, kept = true })
      read_ok(df0, 55, 11, "READ DF0 track 5 of the first disk")

      section("floppy WRITE retransmitted after a disk change")
      local data = rand_bytes(SECTOR)
      s = next_seq()
      bytes = frame(WRITE, s, rw_req(df0.h, 1, fl(60)) .. data)
      write_ok(df0, 60, data, "WRITE DF0 sector 60", { seq = s, bytes = bytes })
      img:unload()
      -- MAME writes track 5 back, and its ADF writer may lose one sector of it
      -- as above.  From here the first disk is the file as MAME wrote it.
      back = sectors_of(read_file(ADF.ADF0), ADF.ADF0)
      local diff = 0
      for i = 55, 65 do
        if back[i] ~= df0.sect[i] and back[i] ~= back[i - 11] then diff = diff + 1 end
      end
      check(diff == 0, "the ADF MAME wrote back after a WRITE to sector 60: %d sectors " ..
            "of track 5 differ and are not the previous track's", diff)
      img:load(ADF.ADF_ALT)
      local alt = sectors_of(read_file(ADF.ADF_ALT), ADF.ADF_ALT)
      media_changed(df0, "DF0 swapped after a WRITE", 2)
      local f = transact(WRITE, nil, { seq = s, bytes = bytes, kept = true })
      if status_is(f, ST.OK, "WRITE DF0 retransmitted after the disk changed") then
        len_is(f, 0, "WRITE DF0 retransmitted after the disk changed")
      end
      fails(IDENTIFY, drive_req(df0.h), ST.MEDIA_CHANGED,
            "IDENTIFY DF0, the WRITE not executed again")
      df0.sect = alt
      read_ok(df0, 55, 11, "READ DF0 tracks 5, the retransmitted WRITE not executed")

      section("floppy disk change and HELLO")
      -- A HELLO clears the media changed flag of every drive.
      img:unload()
      img:load(ADF.ADF0)
      df0.sect = back
      media_changed(df0, "DF0 swapped before a HELLO", 2)
      f = transact(HELLO, hello(1, 0))
      status_is(f, ST.OK, "HELLO once another disk is in DF0")
      identify_fl(df0, 0x03)
      read_ok(df0, 55, 11, "READ DF0 track 5 of the disk put in before the HELLO")

      -- Nothing is sent outside a session, and a change then is cleared by the
      -- HELLO that opens the next.
      status_is(transact(BYE, bye_req(0x01, "")), ST.OK, "BYE")

      -- The Drives screen draws a drive's state from this flag, so it follows
      -- a disk taken out or put in with no session open.
      section("floppy disk change with no session open")
      img:unload()
      poll(MEDIA_POLL + 0.5, "DF0 taken out with no session open")
      check(mem:read_u8(FL_DISK_DF0) == 0, "DF0 taken out with no session open: disk flag $%02X, wanted 0",
            mem:read_u8(FL_DISK_DF0))
      img:load(ADF.ADF_ALT)
      df0.sect = alt
      poll(MEDIA_POLL + 0.5, "DF0 put in with no session open")
      check(mem:read_u8(FL_DISK_DF0) == 0xFF, "DF0 put in with no session open: disk flag $%02X, wanted $FF",
            mem:read_u8(FL_DISK_DF0))
      notes = {}

      img:unload()
      img:load(ADF.ADF_ALT)
      df0.sect = alt
      no_notes(MEDIA_POLL * 2, "DF0 swapped with no session open")
      status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO after a disk change with no session")
      no_notes(MEDIA_POLL * 2, "after the HELLO")
      identify_fl(df0, 0x03)
      read_ok(df0, 55, 11, "READ DF0 track 5 of the disk put in with no session open")

      img:unload()
      img:load(ADF.ADF0)
      df0.sect = back
      media_changed(df0, "DF0 swapped after the HELLO", 2)
      fails(IDENTIFY, drive_req(df0.h), ST.MEDIA_CHANGED,
            "IDENTIFY DF0 once the disk is changed after the HELLO")
      read_ok(df0, 55, 11, "READ DF0 track 5 of the first disk, again")
      no_notes(MEDIA_POLL + 0.5, "DF0 idle")

      section("a disk put in DF2")
      local img2 = image_of(df2)
      img2:load(ADF.ADF2)
      load_disk(df2)
      media_changed(df2, "a disk put in DF2, which had none")
      copy_fails(copy_req(df0.h, 0, fl(FL_CAP), df2.h, fl(0)), ST.MEDIA_CHANGED, 1,
                 "COPY_TRACK to DF2 once a disk is in, COUNT 0 at track 80")
      identify_fl(df2, 0x03)
      read_range(df2, 0, 22, "READ DF2")
      copy_ok(df0, 5 * FL_SPT, FL_SPT, df2, 9 * FL_SPT, "COPY_TRACK DF0 to DF2")
      check(motor[0] and motor[2], "DF0's and DF2's motors are on after a COPY_TRACK: %s", motors_on())
      copy_ok(df2, 1 * FL_SPT, FL_SPT, df0, 20 * FL_SPT, "COPY_TRACK DF2 to DF0")
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF2")
      check(motors_on() == "DF1", "only DF1's motor is on after a READ of it: %s", motors_on())
      read_range(df2, 8 * FL_SPT, 11 * FL_SPT, "COPY_TRACK, DF2 read back")
      read_range(df0, 19 * FL_SPT, 22 * FL_SPT, "COPY_TRACK, DF0 read back")
      img2:unload()
      img2:load(ADF.ADF2)
      load_disk(df2)
      media_changed(df2, "DF2 swapped", 2)
      fails(FORMAT_TRACK, rw_req(df2.h, 0, fl(FL_CAP)), ST.MEDIA_CHANGED,
            "FORMAT_TRACK DF2 once it is swapped, COUNT 0 at track 80")
      img2:unload()
      img2:load(ADF.ADF2)
      media_changed(df2, "DF2 swapped again", 2)
      copy_fails(copy_req(df2.h, 0, fl(FL_CAP), df1.h, fl(0)), ST.MEDIA_CHANGED, 0,
                 "COPY_TRACK from DF2 once it is swapped, COUNT 0 at track 80")
      identify_fl(df2, 0x03)
      img2:unload()
      media_changed(df2, "DF2 taken out")
      fails(READ, rw_req(df2.h, 1, fl(0)), ST.NO_MEDIA, "READ DF2 once the disk is out")
      fails(IDENTIFY, drive_req(df2.h), ST.MEDIA_CHANGED, "IDENTIFY DF2 once the disk is out")
      identify_fl(df2, 0x01)
    end

    local function floppy_blank(one)
      local df0 = DRV.DF0
      section("an unformatted disk")
      local img = image_of(df0)
      img:unload()
      img:create(ADF.ADF_BLANK)
      if not check(img.exists, "MAME created an unformatted disk in DF0") then
        say("so the unformatted disk checks did not run")
        return
      end
      media_changed(df0, "an unformatted disk put in DF0", 2)
      local back = df0.sect
      df0.sect = {}
      fails(READ, rw_req(df0.h, 11, fl(33)), ST.MEDIA_CHANGED,
            "READ DF0 once the unformatted disk is in")
      track_error(transact(READ, rw_req(df0.h, 11, fl(33))), 0,
                  "READ a track of an unformatted disk", 4)
      track_error(transact(WRITE, rw_req(df0.h, 1, fl(34)) .. one), 0,
                  "WRITE part of a track of an unformatted disk", 4)
      write_ok(df0, 33, rand_bytes(11 * SECTOR),
               "WRITE a whole track of an unformatted disk")
      read_ok(df0, 33, 11, "READ the track written")
      track_error(transact(READ, rw_req(df0.h, 3, fl(30))), 0,
                  "READ the end of the track before it", 4)
      write_ok(df0, 34, one, "WRITE part of the track written")
      read_ok(df0, 33, 11, "READ the track written, again")
      pattern_verify(df0, 40 * 11 + 3, 8, 1, 0, all_bits(8), {},
                     "VERIFY_TEST_PATTERN 8 sectors of an unformatted track", { retries = 4 })
      pattern_write(df0, 40 * 11, 11, 0xA5A5A5A5, 0, "WRITE_TEST_PATTERN an unformatted track")
      pattern_verify(df0, 40 * 11, 11, 0xA5A5A5A5, 0, {}, {}, "VERIFY_TEST_PATTERN the track written")
      -- The unformatted tracks each side of it are as they were.
      for _, t in ipairs({ 39, 41 }) do
        pattern_verify(df0, t * 11, 11, 0xA5A5A5A5, 0, all_bits(11), {},
                       "VERIFY_TEST_PATTERN an unformatted track beside it", { retries = 4 })
      end
      track_error(transact(WRITE_TEST_PATTERN, pat_req(df0.h, RANDOM, 3, fl(50 * 11 + 6),
                                                       random_params(1, 0))), 0,
                  "WRITE_TEST_PATTERN part of an unformatted track", 4)

      section("FORMAT_TRACK and COPY_TRACK on an unformatted disk")
      local df1, df2 = DRV.DF1, DRV.DF2
      for _, t in ipairs({ 0, 1, 60, 159 }) do
        format_ok(df0, t, "FORMAT_TRACK an unformatted track, " .. track_name(t))
      end
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF0")
      read_range(df0, 0, 22, "the tracks formatted, read back")
      read_ok(df0, 60 * 11, 11, "the track formatted, read back")
      read_ok(df0, 159 * 11, 11, "the last track formatted, read back")
      track_error(transact(READ, rw_req(df0.h, 11, fl(61 * 11))), 0, "READ the track after one formatted", 4)
      copy_ok(df1, 70 * 11, 11, df0, 70 * 11, "COPY_TRACK to an unformatted track")
      track_error(transact(COPY_TRACK, copy_req(df1.h, 10, fl(71 * 11), df0.h, fl(71 * 11))), 0,
                  "COPY_TRACK to part of an unformatted track", 4, 1)
      expect.read = expect.read + 10
      local img2 = image_of(df2)
      img2:load(ADF.ADF2)
      load_disk(df2)
      media_changed(df2, "a disk put in DF2 for COPY_TRACK")
      fails(IDENTIFY, drive_req(df2.h), ST.MEDIA_CHANGED, "IDENTIFY DF2 before COPY_TRACK")
      -- Five reads of an unformatted track take longer than the Disk Manager
      -- ROM's PROGRESS interval, so PROGRESS comes between the read and the
      -- write.
      copy_ok(df0, 72 * 11, 11, df2, 72 * 11, "COPY_TRACK from an unformatted track",
              { retries = 4, unreadable = all_bits(11), progress = true })
      copy_ok(df0, 70 * 11, 11, df2, 73 * 11, "COPY_TRACK from the track copied")
      read_ok(df1, 0, 1, "READ DF1, so the Amiga holds none of DF2")
      read_range(df2, 71 * 11, 75 * 11, "COPY_TRACK, DF2 read back")
      img2:unload()
      media_changed(df2, "DF2 taken out after COPY_TRACK")
      img:unload()
      media_changed(df0, "the unformatted disk taken out")

      -- DF0 holds the first disk again for what follows.
      img:load(ADF.ADF0)
      df0.sect = back
      media_changed(df0, "the first disk put back in DF0")
      fails(IDENTIFY, drive_req(df0.h), ST.MEDIA_CHANGED, "IDENTIFY DF0 with the first disk back")
      identify_fl(df0, 0x03)
    end

    function floppies()
      local one = rand_bytes(SECTOR)
      local df0, df1, df2 = DRV.DF0, DRV.DF1, DRV.DF2

      section("floppy IDENTIFY")
      identify_fl(df0, 0x03)
      identify_fl(df1, 0x07)
      identify_fl(df2, 0x01)
      df0.max, df1.max, df2.max = FL_SPT, FL_SPT, FL_SPT

      section("floppy READ every sector of DF0")
      read_all(df0)

      section("floppy READ that fails")
      fails(READ, rw_req(df0.h, 0, fl(0)), ST.BAD_REQUEST, "READ DF0 COUNT 0")
      fails(READ, rw_req(df0.h, 12, fl(0)), ST.OUT_OF_RANGE, "READ DF0 COUNT 12")
      fails(READ, rw_req(df0.h, 127, fl(0)), ST.OUT_OF_RANGE, "READ DF0 COUNT 127")
      fails(READ, rw_req(df0.h, 128, fl(FL_CAP)), ST.BAD_REQUEST, "READ DF0 COUNT 128 at CAPACITY")
      fails(READ, rw_req(df0.h, 0x10001, fl(FL_CAP)), ST.BAD_REQUEST, "READ DF0 COUNT 65537 at CAPACITY")
      fails(READ, rw_req(df0.h, 1, fl(FL_CAP)), ST.OUT_OF_RANGE, "READ DF0 at CAPACITY")
      fails(READ, rw_req(df0.h, 2, fl(FL_CAP - 1)), ST.OUT_OF_RANGE,
            "READ DF0 past the end")
      fails(READ, rw_req(df0.h, 12, fl(FL_CAP)), ST.OUT_OF_RANGE,
            "READ DF0 COUNT 12 at CAPACITY")
      fails(READ, rw_req(df0.h, 1, 1 << 32), ST.OUT_OF_RANGE, "READ DF0 at 2^32")
      fails(READ, rw_req(df2.h, 1, fl(0)), ST.NO_MEDIA, "READ DF2, with no disk")
      fails(READ, rw_req(df2.h, 0, fl(FL_CAP)), ST.NO_MEDIA,
            "READ DF2 with COUNT 0 at CAPACITY")
      fails(READ, rw_req(df2.h, 1, fl(0)):sub(1, 12), ST.BAD_REQUEST,
            "READ DF2 with LEN 12")
      fails(FLUSH, drive_req(df2.h), ST.NO_MEDIA, "FLUSH DF2")

      section("floppy READ a write-protected disk")
      read_range(df1, 0, 33, "READ DF1")
      read_range(df1, FL_CAP - 22, FL_CAP, "READ DF1")

      section("floppy WRITE that fails")
      fails(WRITE, rw_req(df1.h, 1, fl(0)) .. one, ST.WRITE_PROTECTED,
            "WRITE DF1, write-protected")
      fails(WRITE, rw_req(df1.h, 11, fl(11)) .. one:rep(11), ST.WRITE_PROTECTED,
            "WRITE DF1 a whole track")
      fails(WRITE, rw_req(df1.h, 1, fl(FL_CAP)) .. one, ST.OUT_OF_RANGE,
            "WRITE DF1 at CAPACITY")
      fails(WRITE, rw_req(df1.h, 12, fl(0)) .. one:rep(12), ST.OUT_OF_RANGE,
            "WRITE DF1 COUNT 12")
      fails(WRITE, rw_req(df2.h, 1, fl(0)) .. one, ST.NO_MEDIA, "WRITE DF2, with no disk")
      fails(WRITE, rw_req(df2.h, 2, fl(0)) .. one, ST.BAD_REQUEST,
            "WRITE DF2, with no disk and LEN short for COUNT")
      fails(WRITE, rw_req(df1.h, 2, fl(0)) .. one, ST.BAD_REQUEST,
            "WRITE DF1, write-protected, with LEN short for COUNT")
      fails(WRITE, rw_req(df0.h, 12, fl(0)) .. one:rep(12), ST.OUT_OF_RANGE,
            "WRITE DF0 COUNT 12")
      fails(WRITE, rw_req(df0.h, 2, fl(FL_CAP - 1)) .. one:rep(2), ST.OUT_OF_RANGE,
            "WRITE DF0 past the end")
      read_range(df1, 0, 22, "WRITE failed, DF1 read back")
      read_range(df0, 0, 11, "WRITE failed, DF0 read back")

      section("floppy WRITE every sector of DF0")
      write_all(df0)
      section("floppy READ every sector of DF0 back")
      read_all(df0)

      section("floppy WRITE part of a track")
      write_ok(df0, 5 * 11 + 4, rand_bytes(SECTOR), "WRITE DF0 one sector of track 5")
      read_range(df0, 4 * 11, 7 * 11, "WRITE DF0 one sector, read back")
      write_ok(df0, 7 * 11 + 9, rand_bytes(2 * SECTOR), "WRITE DF0 the end of track 7")
      write_ok(df0, 8 * 11, rand_bytes(SECTOR), "WRITE DF0 the start of track 8")
      read_range(df0, 6 * 11, 10 * 11, "WRITE DF0 the end of one track and the start of the next, read back")
      write_ok(df0, FL_CAP - 1, one, "WRITE DF0 the last sector")
      read_range(df0, FL_CAP - 22, FL_CAP, "WRITE DF0 the last sector, read back")

      section("floppy FLUSH")
      local f = transact(FLUSH, drive_req(df0.h))
      if status_is(f, ST.OK, "FLUSH DF0") then len_is(f, 0, "FLUSH DF0") end
      status_is(transact(FLUSH, drive_req(df1.h)), ST.OK, "FLUSH DF1")

      floppy_ranges()
      floppy_patterns()
      floppy_retries()
      floppy_format()
      floppy_copy()

      section("the floppy motor")
      read_ok(df0, 0, 1, "READ DF0")
      check(motor_line(df0), "the motor is on after a READ")
      wait(1)
      check(motor_line(df0), "the motor is still on 1 s after the last request")
      wait(2)
      check(not motor_line(df0), "the motor is off 3 s after the last request")
      copy_ok(df1, 99, 11, df0, 99, "COPY_TRACK DF1 to DF0")
      wait(3)
      check(motors_on() == "", "motors on 3 s after a COPY_TRACK: %s", motors_on())

      floppy_change(one)
      floppy_blank(one)
    end
  end

  -- -------------------------------------------------------------------------
  -- Suspend mode
  -- -------------------------------------------------------------------------
  local events_of, new_values, suspend_mode, self_test
  do
    -- The instruction location is in the image's zero padding below the
    -- back-channel region, at an odd offset so a word holds part of it.
    local LOC = nil
    do
      local run = 0
      for o = I_BCH - 1, I_BCH - 0x1000, -1 do
        if image[o] == 0 then run = run + 1 else run = 0 end
        if run == 64 then LOC = o + 7 break end
      end
    end

    local function loc_bytes(o, len) return slot_bytes(SERVED, o, len) end

    -- Watches the ROM reads from the end of the next response of `len` bytes.
    local function watch_arm(off, len, resp)
      watch = { pending = resp, loc = {}, bad = 0, loc_reads = 0, first = nil,
                ata = ata.commands, dma = disk_dma }
      for o = off, off + len - 1 do watch.loc[(o ~ 1) & ~1] = true end
    end

    local function watch_end(what)
      local w = watch
      watch = nil
      if w == nil or w.from == nil then
        check(false, "%s: the response that starts suspend mode was not seen", what)
        return
      end
      check(w.bad == 0, "%s: %d ROM reads outside the instruction location and the " ..
            "command sequences, the first %s", what, w.bad, tostring(w.first))
      check(ata.commands == w.ata, "%s: %d ATA commands", what, ata.commands - w.ata)
      check(disk_dma == w.dma, "%s: floppy DMA started %d times", what, disk_dma - w.dma)
      return w
    end

    -- Events of `kind` from index `from` on.
    function events_of(kind, from)
      local t = {}
      for i = from + 1, #events do
        if events[i].kind == kind then t[#t + 1] = events[i] end
      end
      return t
    end

    -- The first ENTER_CMD_RESP after event `from`, made while progress holds
    -- the complete value of the ENTER_CMD_RESP before it.
    function new_values(from, what)
      local e = events_of("enter", from)[1]
      if not check(e ~= nil, "%s: an ENTER_CMD_RESP", what) then return end
      check(e.held_p == e.prev_complete, "%s: progress holds $%02X at ENTER_CMD_RESP, " ..
            "not the last complete value $%02X", what, e.held_p, e.prev_complete or 0)
      check(e.complete ~= e.held_p and e.ok ~= e.held_r, "%s: complete $%02X and " ..
            "status-OK $%02X with the region holding $%02X $%02X", what, e.complete, e.ok,
            e.held_p, e.held_r)
      say("%s: complete $%02X and status-OK $%02X, the region held $%02X $%02X", what,
          e.complete, e.ok, e.held_p, e.held_r)
    end

    local function wait_event(kind, from, secs)
      local t0 = now()
      while now() - t0 < secs do
        local t = events_of(kind, from)
        if #t > 0 then return t[1] end
        coroutine.yield()
      end
      return nil
    end

    local function str_of(t)
      local parts = {}
      for i = 1, #t, 4096 do
        parts[#parts + 1] = string.char(table.unpack(t, i, math.min(i + 4095, #t)))
      end
      return table.concat(parts)
    end

    -- The RBCP reset sequence in the command bytes before the first knock that
    -- opens something other than a reset.
    local function reset_first(bytes, what)
      local s = str_of(bytes)
      local at = s:find(string.char(table.unpack(KNOCK)) .. "[^\xAA]")
      local before = at and s:sub(1, at - 1) or s
      local seq_s = string.char(table.unpack(RESET_SEQ))
      check(before:find(seq_s, 1, true) ~= nil,
            "%s: the RBCP reset sequence before anything else is opened", what)
    end

    -- RESTORE in RAM_SLOT at OFFSET, written with SLOT_POKE after `after`.
    local function restore_ok(c, from, after, what)
      if #c.restore == 0 then
        local n = 0
        for _, e in ipairs(events_of("poke", from)) do
          if e.addr >= c.off and e.addr < c.off + #c.resume then n = n + 1 end
        end
        check(n == 0, "%s: %d SLOT_POKEs to the instruction location with RESTORE of length 0",
              what, n)
        return
      end
      local pokes = 0
      local early = 0
      for _, e in ipairs(events_of("poke", from)) do
        if e.slot == c.slot and e.addr >= c.off and e.addr < c.off + #c.restore then
          pokes = pokes + 1
          if e.at < after then early = early + 1 end
        end
      end
      check(pokes >= #c.restore and early == 0,
            "%s: %d SLOT_POKEs of RESTORE to RAM slot %d, %d before the instruction's response",
            what, pokes, c.slot, early)
      local got = slot_bytes(c.slot, c.off, #c.restore)
      check(got == c.restore, "%s: RAM slot %d holds %s at the instruction location, wanted %s",
            what, c.slot, hex(got), hex(c.restore))
    end

    local function back_channel_restored(what)
      local before = dev.before
      local wrong, nonzero = 0, 0
      for i = 0, dev.size - 1 do
        if slot_byte(SERVED, dev.bch + i) ~= before[i] then wrong = wrong + 1 end
        if before[i] ~= 0 then nonzero = nonzero + 1 end
      end
      check(wrong == 0, "%s: %d bytes of the back-channel region differ from those " ..
            "before command-response mode, %d of which were not 0", what, wrong, nonzero)
      say("%s: the back-channel region restored, %d of its bytes not 0", what, nonzero)
    end

    -- The Amiga starts again: the fetch of the first instruction from the
    -- image's initial PC with SSP from its longword 0, then the first PIPE_READ.
    local function restarted(what, from)
      local t0 = now()
      while boot.at == nil and now() - t0 < 5 do coroutine.yield() end
      if not check(boot.at ~= nil, "%s: the Amiga fetched from the initial PC $%06X", what, ENTRY) then
        return false
      end
      check(boot.sp == SSP0, "%s: SSP $%08X at the first instruction, longword 0 is $%08X",
            what, boot.sp, SSP0)
      say("%s: the image started from $%06X %.3f s after the instruction", what, ENTRY,
          boot.at - from)
      pipe.reads = 0
      while pipe.reads == 0 and now() - t0 < 60 do coroutine.yield() end
      if not check(pipe.reads > 0, "%s: a PIPE_READ in 60 emulated seconds", what) then
        return false
      end
      zero_counts()
      rxbuf, rx_hdr_at, notes = "", nil, {}
      return true
    end

    local function after_restart(reboot_seq, what)
      -- The kept SEQ is cleared at start, so a request with the SEQ of the last
      -- one before the reboot is executed.
      local f = transact(NOP, "", { seq = reboot_seq })
      if status_is(f, ST.NO_SESSION, what .. ": NOP with the SEQ of the instruction") then
        len_is(f, 0, what)
      end
      status_is(transact(HELLO, hello(1, 0)), ST.OK, what .. ": HELLO")
      local r = transact(LIST_DRIVES, "\0\0\0\0")
      if status_is(r, ST.OK, what .. ": LIST_DRIVES") then
        local t = parse_drives(r.payload) or {}
        local same = #t == #wanted_names()
        for _, e in ipairs(t) do
          local name = e.name:gsub(" +$", "")
          if DRV[name] == nil or DRV[name].h ~= e.h then same = false end
        end
        check(same, "%s: LIST_DRIVES lists the drives with the handles it did before", what)
      end
      fails(NOP, "", ST.OK, what .. ": NOP")
    end

    -- One suspend and its instruction.  `c` holds:
    --   name      what the case is
    --   cr        CMD_RESP
    --   slot      RAM_SLOT
    --   off       OFFSET
    --   resume, reboot, restore  the byte fields' BYTES
    --   how       "pipe" or "location"
    --   action    "resume" or "reboot"
    --   onerom    One ROM reboots in suspend mode
    --   motor     a floppy READ first, so the motor is on
    local function suspend_case(c)
      section("suspend: " .. c.name)
      local what = c.name
      if c.motor and FLOPPY then
        read_ok(DRV.DF0, 0, 1, "READ DF0 before SUSPEND")
        check(motor_line(DRV.DF0), "%s: the DF0 motor is on before SUSPEND", what)
      end
      local ev0 = #events
      local s = next_seq()
      local bytes = frame(SUSPEND, s, suspend_req(c.cr, c.slot, c.off, c.resume, c.reboot,
                                                   c.restore, c.o))
      watch_arm(c.off, #c.resume, 16)
      local reads0 = pipe.reads
      local f = transact(SUSPEND, nil, { seq = s, bytes = bytes })
      if not (status_is(f, ST.OK, "SUSPEND " .. what) and len_is(f, 0, "SUSPEND " .. what)) then
        watch = nil
        return false
      end

      if c.cr == 0x00 then
        -- The kept SEQ survives the SUSPEND that closes the session.
        local k = transact(SUSPEND, nil, { seq = s, bytes = bytes, kept = true })
        if status_is(k, ST.OK, "SUSPEND retransmitted") then len_is(k, 0, "SUSPEND retransmitted") end
        wait(0.3)
        check(dev.cmd_resp, "%s: the device is still in command-response mode", what)
      else
        local e = wait_event("exit", ev0, 2)
        check(e ~= nil and not dev.cmd_resp, "%s: the Disk Manager ROM left command-response mode",
              what)
        if c.cr == 0x02 then
          local r = events_of("restore", ev0)[1]
          check(r ~= nil and r.count == 8, "%s: EXIT_CMD_RESP_RESTORE with 8 bytes", what)
          back_channel_restored(what)
        else
          check(#events_of("restore", ev0) == 0, "%s: no EXIT_CMD_RESP_RESTORE", what)
        end
      end
      if c.motor and FLOPPY then
        local t = f.at + 0.5 - now()
        if t > 0 then wait(t) end
        check(motors_on() == "", "%s: floppy motors on 0.5 s after the SUSPEND response: %s", what, motors_on())
      end
      status_line_is("Suspended", "", what .. ", in suspend mode")

      if c.cr == 0x00 and not c.onerom then
        local h = transact(HELLO, hello(1, 0))
        if status_is(h, ST.SUSPENDED, "HELLO in suspend mode") and len_is(h, 20, "HELLO in suspend mode") then
          local r = parse_hello(h.payload)
          check(r.major == 1 and r.minor == 0 and r.rsv == "\0\0" and h.payload == HELLO_RSP,
                "HELLO in suspend mode: payload %s, wanted %s", hex(h.payload), hex(HELLO_RSP))
        end
        fails(HELLO, hello(2, 0), ST.SUSPENDED, "HELLO 2.0 in suspend mode")
        fails(HELLO, "", ST.SUSPENDED, "HELLO with LEN 0 in suspend mode")
        fails(NOP, "", ST.NO_SESSION, "NOP in suspend mode")
        fails(GET_CAPABILITIES, "", ST.NO_SESSION, "GET_CAPABILITIES in suspend mode")
        fails(LIST_DRIVES, "", ST.NO_SESSION, "LIST_DRIVES in suspend mode")
        fails(FORMAT_TRACK, "", ST.NO_SESSION, "FORMAT_TRACK in suspend mode")
        fails(COPY_TRACK, "", ST.NO_SESSION, "COPY_TRACK in suspend mode")
        fails(IDENTIFY, drive_req(DRV.HD0.h), ST.NO_SESSION, "IDENTIFY in suspend mode")
        fails(READ, rw_req(DRV.HD0.h, 1, 0), ST.NO_SESSION, "READ in suspend mode")
        fails(READ, "", ST.NO_SESSION, "READ with LEN 0 in suspend mode")
        fails(SUSPEND, bytes:sub(17, -5), ST.NO_SESSION, "SUSPEND in suspend mode")
        fails(0x0F, "", ST.UNKNOWN_COMMAND, "MESSAGE_TYPE $0F in suspend mode")
        fails(BYE, bye_req(0x01, ""), ST.OK, "BYE in suspend mode")
        fails(NOP, "", ST.NO_SESSION, "NOP after BYE in suspend mode")
        no_notes(MEDIA_POLL + 0.5, what .. ", idle in suspend mode")
      elseif c.cr ~= 0x00 then
        local reads = pipe.reads
        local hs = next_seq()
        send(frame(HELLO, hs, hello(1, 0)))
        sent_request(hs)
        c.stale = hs
        silent(T_RESP_SHORT * 3, "HELLO in suspend mode outside command-response mode")
        check(pipe.reads == reads, "%s: %d PIPE_READs outside command-response mode", what,
              pipe.reads - reads)
      end
      check(c.cr ~= 0x00 or pipe.reads > reads0, "%s: PIPE_READs in suspend mode", what)

      local ev1 = #events
      if c.onerom then
        onerom_reboot(0.5)
        ev1 = #events
        wait(2.5)
        check(#events_of("enter", ev1) == 0,
              "%s: no ENTER_CMD_RESP after One ROM reboots", what)
        local polled = watch.loc_reads
        wait(1)
        check(watch.loc_reads > polled, "%s: the instruction location polled after One ROM reboots",
              what)
      end
      if c.dead then
        dev.dead = true
        ev1 = #events
      end
      if c.no_pipes then dev.no_pipes = true end

      -- The instruction.
      local value = c.action == "resume" and c.resume or c.reboot
      raw = {}
      boot = c.action == "reboot" and {} or nil
      local w = watch
      local polled = w.loc_reads
      local done_at
      local instr_seq
      if c.how == "pipe" then
        watch_end(what .. ", in suspend mode")
        local mt = c.action == "resume" and RESUME or REBOOT
        local r = transact(mt, c.extra or "")
        instr_seq = last_seq
        if not (status_is(r, ST.OK, tname(mt) .. " in suspend mode")
                and len_is(r, 0, tname(mt) .. " in suspend mode")) then
          raw, boot = nil, nil
          return false
        end
        -- The last PIPE_WRITE of the response, not when the client parsed it.
        done_at = r.last_write
      else
        check(polled > 0, "%s: the instruction location polled in suspend mode", what)
        watch_end(what .. ", in suspend mode")
        poke_live(c.off, value)
        done_at = now()
        instr_seq = last_seq
      end

      if c.dead or c.no_pipes then
        wait(3)
        if c.dead then
          local t = str_of(raw)
          check(t:find(string.char(table.unpack(KNOCK)) .. "\x00\x01", 1, true) ~= nil,
                "%s: the Disk Manager ROM sent ENTER_CMD_RESP to resume", what)
          check(not dev.cmd_resp and #events_of("enter", ev1) == 0,
                "%s: command-response mode not entered with the device silent", what)
          status_line_is("Resume failed", "One ROM not found", what .. ", the resume failed")
        else
          check(#events_of("enter", ev1) > 0, "%s: ENTER_CMD_RESP to resume", what)
          status_line_is("Resume failed", "Incompatible One ROM firmware",
                         what .. ", the resume failed")
        end
        poke_live(c.off, string.rep("\0", #value))
        wait(0.5)
        dev.dead, dev.no_pipes = false, false
        raw = {}
        ev1 = #events
        wait(1)
        check(#events_of("enter", ev1) == 0,
              "%s: no ENTER_CMD_RESP before the instruction is written again", what)
        poke_live(c.off, value)
        done_at = now()
      end

      if c.action == "reboot" then
        if restarted(what, done_at) then
          reset_first(raw, what)
          restore_ok(c, ev1, done_at, what)
          check(#events_of("enter", ev1) >= 1, "%s: ENTER_CMD_RESP once the image starts", what)
          if c.new_values then new_values(ev1, what .. ", ENTER_CMD_RESP at start-up") end
          raw, boot = nil, nil
          section("suspend: " .. c.name .. ", after the reboot")
          after_restart(instr_seq, what)
        end
        raw, boot = nil, nil
        return true
      end

      if c.how == "pipe" then
        wait(0.5)
        check(#events_of("reset", ev1) == 0 and #events_of("enter", ev1) == 0,
              "%s: no RBCP reset and no ENTER_CMD_RESP on RESUME", what)
      else
        local e = wait_event("enter", ev1, 5)
        if not check(e ~= nil, "%s: ENTER_CMD_RESP within 5 s of the instruction", what) then
          raw = nil
          return false
        end
        reset_first(raw, what)
        if c.new_values then new_values(ev1, what .. ", ENTER_CMD_RESP to resume") end
      end
      restore_ok(c, ev1, done_at, what)
      raw = nil

      if c.stale then
        -- The HELLO sent in suspend mode is still in the pipe.  It may be
        -- executed once the Disk Manager ROM reads the pipes again.
        outstanding = c.stale
        local h = await(2)
        outstanding = nil
        if h then
          check(h.mtype == 0x81 and h.seq == c.stale and h.status == ST.OK,
                "%s: the response to the HELLO sent in suspend mode", what)
          expect.requests = expect.requests + 1
        end
      end
      status_is(transact(HELLO, hello(1, 0)), ST.OK, what .. ": HELLO after the resume")
      fails(NOP, "", ST.OK, what .. ": NOP after the resume")
      if c.dead or c.no_pipes then
        status_line_is("Connected", nil, what .. ", after the resume")
      end
      if c.cleanup then poke_live(c.off, c.cleanup) end
      return true
    end

    local function suspend_failures()
      section("suspend: SUSPEND that fails")
      local off = LOC
      local z4 = loc_bytes(off, 4)
      fails(RESUME, "", ST.NOT_SUSPENDED, "RESUME outside suspend mode")
      fails(REBOOT, "", ST.NOT_SUSPENDED, "REBOOT outside suspend mode")
      fails(RESUME, "\0\0\0\0", ST.NOT_SUSPENDED, "RESUME with LEN 4 outside suspend mode")
      local good = suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "")
      local bad = {
        { "", "LEN 0" },
        { good:sub(1, 8), "LEN 8" },
        { good:sub(1, 16), "LEN 16" },
        { good:sub(1, #good - 4), "LEN 4 short of RESTORE" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "\9\9\9\9"):sub(1, 28),
          "LEN short of RESTORE's BYTES" },
        -- Each byte field starts where the one before ends, by its own LENGTH.
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "", { resume_len = 0x100 }),
          "RESUME_VALUE's LENGTH past LEN" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "", { resume_len = 0xFFFF }),
          "RESUME_VALUE's LENGTH $FFFF" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "", { resume_len = 12 }),
          "RESUME_VALUE's LENGTH 12, so RESTORE runs past LEN" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "", { restore_len = 4 }),
          "RESTORE's LENGTH 4 with no BYTES" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4\5", "\5\6\7\8\9", ""):sub(1, 28),
          "LEN ending in REBOOT_VALUE's BYTES" },
        { suspend_req(0x03, SERVED, off, "\1\2\3\4", "\5\6\7\8", ""), "CMD_RESP 3" },
        { suspend_req(0xFF, SERVED, off, "\1\2\3\4", "\5\6\7\8", ""), "CMD_RESP $FF" },
        { suspend_req(0x00, SERVED, off, "", "", ""), "RESUME_VALUE of length 0" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\0", "", { reboot_len = 3 }),
          "REBOOT_VALUE shorter than RESUME_VALUE" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\5\6\7\8", "\9\9\0\0", { restore_len = 2 }),
          "RESTORE of length 2" },
        { suspend_req(0x00, SERVED, IMG - 3, "\1\2\3\4", "\5\6\7\8", ""), "OFFSET 3 bytes from the end" },
        { suspend_req(0x00, SERVED, IMG, "\1\2\3\4", "\5\6\7\8", ""), "OFFSET at the end" },
        { suspend_req(0x00, SERVED, 0xFFFFFFFE, "\1\2\3\4", "\5\6\7\8", ""), "OFFSET $FFFFFFFE" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", "\1\2\3\4", ""), "RESUME_VALUE equal to REBOOT_VALUE" },
        { suspend_req(0x00, SERVED, off, z4, "\5\6\7\8", ""), "RESUME_VALUE equal to the location" },
        { suspend_req(0x00, SERVED, off, "\1\2\3\4", z4, ""), "REBOOT_VALUE equal to the location" },
        { suspend_req(0x00, 0xAA, off, "\1\2\3\4", "\5\6\7\8", ""), "RAM_SLOT $AA" },
        { suspend_req(0x00, SERVED, I_BCH - 3, "\1\2\3\4", "\5\6\7\8", ""),
          "its last byte in the back-channel region" },
        { suspend_req(0x00, SERVED, I_BCH, "\1\2\3\4", "\5\6\7\8", ""),
          "OFFSET at the back-channel region" },
        { suspend_req(0x00, SERVED, I_BCH + 0x101, "\1", "\5", ""),
          "one byte inside the back-channel region" },
        { suspend_req(0x00, SERVED, I_CMD - 2, "\1\2\3\4", "\5\6\7\8", ""),
          "across the back-channel region and the command page" },
        { suspend_req(0x00, SERVED, I_CMD, "\1\2\3\4", "\5\6\7\8", ""),
          "OFFSET at the command page" },
        { suspend_req(0x00, SERVED, IMG - 4, "\1\2\3\4", "\5\6\7\8", ""),
          "the last 4 bytes of the ROM" },
      }
      for _, b in ipairs(bad) do
        local f = fails(SUSPEND, b[1], ST.BAD_REQUEST, "SUSPEND with " .. b[2])
        if f and f.status == ST.OK then
          -- Suspend mode started.  RESUME ends it, so the checks after
          -- this one run as they would have.
          fails(RESUME, "", ST.OK, "RESUME after a SUSPEND that succeeded")
          status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO after the RESUME")
        end
      end
      fails(NOP, "", ST.OK, "NOP after the SUSPENDs that failed, the session still open")
      fails(RESUME, "", ST.NOT_SUSPENDED, "RESUME after the SUSPENDs that failed")

      -- The 4 bytes just below the back-channel region, with values that
      -- differ from every byte there.
      local below = I_BCH - 4
      local here = loc_bytes(below, 4)
      local function xor(b, k)
        return (b:gsub(".", function(ch) return string.char(ch:byte() ~ k) end))
      end
      local what = "SUSPEND with its last byte just below the back-channel region"
      local f = fails(SUSPEND, suspend_req(0x00, SERVED, below, xor(here, 0x55), xor(here, 0xAA),
                                           ""), ST.OK, what)
      if f and f.status == ST.OK then
        fails(RESUME, "", ST.OK, "RESUME after the " .. what)
        status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO after the RESUME")
      end
    end

    function suspend_mode()
      if not check(LOC ~= nil, "the image has 64 bytes of padding for an instruction location") then
        return
      end
      say("the instruction location is at $%06X", LOC)
      suspend_failures()
      local o = { rsv = "\xFF\xFF", field_rsv = "\xFF\xFF", extra = "\xEE\xEE\xEE\xEE" }
      local cases = {
        { name = "CMD_RESP 0, RESUME", cr = 0x00, slot = SERVED, off = LOC,
          resume = "\x11\x22\x33\x44\x55", reboot = "\x66\x77\x88\x99\xAA",
          restore = "\x12\x34\x56\x78\x9A", how = "pipe", action = "resume",
          motor = true, o = o, extra = "\0\0\0\0", cleanup = "\0\0\0\0\0" },
        -- The instructions over the pipes come first, so a fault in reading
        -- the instruction location stops none of them.
        { name = "CMD_RESP 0, REBOOT", cr = 0x00, slot = SERVED, off = LOC + 32,
          resume = "\x0A\x0B\x0C\x0D", reboot = "\x1A\x1B\x1C\x1D",
          restore = "\x2A\x2B\x2C\x2D", how = "pipe", action = "reboot", new_values = true },
        { name = "CMD_RESP 1, RESTORE to another RAM slot", cr = 0x01, slot = 2,
          off = LOC + 8, resume = "\xDE\xAD\xBE\xEF", reboot = "\xFE\xED\xFA\xCE",
          restore = "\x01\x02\x03\x04", how = "location", action = "resume",
          cleanup = "\0\0\0\0", new_values = true },
        { name = "CMD_RESP 2, one byte, RESTORE of length 0", cr = 0x02, slot = SERVED,
          off = LOC + 15, resume = "\x5A", reboot = "\xC3", restore = "",
          how = "location", action = "resume", cleanup = "\0" },
        { name = "CMD_RESP 0, One ROM reboots", cr = 0x00, slot = SERVED, off = LOC + 20,
          resume = "\x52\x45\x53\x55", reboot = "\x42\x4F\x4F\x54",
          restore = "\0\0\0\0", how = "location", action = "resume", onerom = true },
        -- PROTOCOL.md's least length for the fields.  The two values differ only in
        -- their last byte.
        { name = "CMD_RESP 0, 32-byte fields", cr = 0x00, slot = SERVED, off = LOC + 2,
          resume = string.rep("\x77", 31) .. "\x01", reboot = string.rep("\x77", 31) .. "\x02",
          restore = string.rep("\x35\xCA", 16), how = "location", action = "resume",
          cleanup = string.rep("\0", 32) },
        { name = "CMD_RESP 1, the device silent", cr = 0x01, slot = SERVED, off = LOC + 24,
          resume = "\x71\x72\x73\x74", reboot = "\x81\x82\x83\x84", restore = "\0\0\0\0",
          how = "location", action = "resume", dead = true, new_values = true },
        { name = "CMD_RESP 1, firmware without pipes", cr = 0x01, slot = SERVED, off = LOC + 28,
          resume = "\x91\x92\x93\x94", reboot = "\xA1\xA2\xA3\xA4", restore = "\0\0\0\0",
          how = "location", action = "resume", no_pipes = true },
        -- What the client's reboot command does.  RESTORE is the new image's own
        -- bytes, so the image starts as it was built.
        { name = "CMD_RESP 1, One ROM reboots, reboot instruction in the image's code",
          cr = 0x01, slot = SERVED, off = 0x100, resume = "\x9D\x21\x6E\xB3\x48\xF5\x0C\x87",
          reboot = "\x36\xCA\x7F\x12\xE9\x54\xAB\x60", restore = loc_bytes(0x100, 8),
          how = "location", action = "reboot", onerom = true },
        { name = "CMD_RESP 2, One ROM reboots, reboot instruction", cr = 0x02, slot = SERVED,
          off = LOC + 41, resume = "\x3A\x3B\x3C\x3D\x3E\x3F", reboot = "\x4A\x4B\x4C\x4D\x4E\x4F",
          restore = "\x5A\x5B\x5C\x5D\x5E\x5F", how = "location", action = "reboot",
          onerom = true },
      }
      for _, c in ipairs(cases) do
        if not suspend_case(c) then
          say("so the suspend checks stopped")
          return
        end
      end
    end

    -- -------------------------------------------------------------------------
    -- PROTOCOL.md's example and the parsers
    -- -------------------------------------------------------------------------
    function self_test()
      section("PROTOCOL.md's example")
      local function bytes(h) return (h:gsub("%s", ""):gsub("..", function(x)
        return string.char(tonumber(x, 16)) end)) end
      local ex = {
        { frame(HELLO, 0x3C3C, hello(1, 0)),
          "A5 01 3C 3C 00 00 00 04 00 00 00 00 00 00 22 B8 01 00 00 00 99 F8 B8 79" },
        { frame(0x81, 0x3C3C, HELLO_RSP),
          "A5 81 3C 3C 00 00 00 14 00 00 00 00 00 00 A0 63 01 00 00 00 " ..
          "41 6D 69 67 61 20 20 20 20 20 20 20 20 20 20 20 3B 6B EE AF" },
        { frame(NOP, 0x3C3D, ""), "A5 02 3C 3D 00 00 00 00 00 00 00 00 00 00 F4 92" },
        { frame(0x82, 0x3C3D, ""), "A5 82 3C 3D 00 00 00 00 00 00 00 00 00 00 41 32" },
        { frame(0x82, 0x3C3D, "", { status = ST.NO_SESSION }),
          "A5 82 3C 3D 04 00 00 00 00 00 00 00 00 00 EC 07" },
      }
      for _, e in ipairs(ex) do
        check(e[1] == bytes(e[2]), "the example frame %s", e[2])
      end

      -- Responses longer than the fields this client implements.
      local id = string.char(TYPE_ATA, 0x02) .. be16(512) .. "\x02\x01\0\0"
                 .. be64(4096) .. be16(8) .. string.char(16, 32)
                 .. string.rep("M", 40) .. string.rep("S", 20) .. string.rep("F", 8)
                 .. "\xEE\xEE\xEE\xEE\xEE\xEE\xEE\xEE"
      local r = parse_identify(id)
      check(r.cap == 4096 and r.detects == 2 and r.density == 1 and r.fw == "FFFFFFFF",
            "parse_identify reads a 96-byte IDENTIFY response")
      local function entry(h, name, extra)
        local e = string.char(h, TYPE_FLOPPY, ADDR_TRACK) .. "\0\0\0" .. name
                  .. string.rep(" ", 16 - #name) .. string.rep("\0", 16)
                  .. "\x06" .. string.rep("\0", 31) .. extra
        return be16(2 + #e) .. e
      end
      local t = parse_drives(entry(3, "DF0", "\xEE\xEE\xEE\xEE\xEE\xEE\xEE\xEE")
                             .. entry(7, "DF1", ""))
      check(t and #t == 2 and t[1].len == 80 and t[2].h == 7 and t[2].name:sub(1, 3) == "DF1",
            "parse_drives reads an entry of LENGTH 80 and the entry after it")
      local v = parse_verify(be16(4) .. be16(9) .. bitmap(40, { 1 }) .. bitmap(40, { 39 })
                             .. "\1\2\3\4" .. "\xEE\xEE\xEE\xEE", 40)
      check(v.result == "\1\2\3\4" and v.retries == 9 and bit(v.unreadable, 1) and bit(v.differs, 39),
            "parse_verify reads RESULT after bitmaps of 8 bytes")
    end
  end

  -- -------------------------------------------------------------------------
  -- The script
  -- -------------------------------------------------------------------------
  local function script()
    self_test()

    section("the Amiga starts")
    local t0 = now()
    while pipe.reads == 0 and now() - t0 < 60 do coroutine.yield() end
    if not check(pipe.reads > 0, "no PIPE_READ in 60 emulated seconds") then
      return
    end
    say("first PIPE_READ at %.1f emulated seconds", now())
    local e = events_of("enter", 0)[1]
    check(e and e.page == CMD_PAGE and e.bch == I_BCH and e.size == BCH_SIZE,
          "ENTER_CMD_RESP with the command page and back-channel region of rbcp_config.s")

    section("no session")
    send(string.char(0x00, 0xA5, 0x01, 0x02) .. rand_bytes(60, true) ..
         string.char(0xA5) .. rand_bytes(11, true) .. string.char(0xA5, 0xA5))
    expect.bad_frames = expect.bad_frames + 4
    fails(NOP, "", ST.NO_SESSION, "NOP after junk")
    fails(NOP, "\0\0\0\0", ST.NO_SESSION, "NOP with LEN 4")
    fails(IDENTIFY, drive_req(0), ST.NO_SESSION, "IDENTIFY")
    fails(READ, rw_req(0, 1, 0), ST.NO_SESSION, "READ")
    fails(READ, drive_req(0), ST.NO_SESSION, "READ with LEN 4")
    fails(GET_CAPABILITIES, "", ST.NO_SESSION, "GET_CAPABILITIES")
    fails(LIST_DRIVES, "", ST.NO_SESSION, "LIST_DRIVES")
    fails(FORMAT_TRACK, "", ST.NO_SESSION, "FORMAT_TRACK")
    fails(COPY_TRACK, "", ST.NO_SESSION, "COPY_TRACK")
    fails(WRITE_TEST_PATTERN, pat_req(0, RANDOM, 1, 0, random_params(1, 0)), ST.NO_SESSION,
          "WRITE_TEST_PATTERN")
    fails(SUSPEND, suspend_req(0x00, SERVED, 0, "\1", "\2", ""), ST.NO_SESSION, "SUSPEND")
    fails(RESUME, "", ST.NO_SESSION, "RESUME")
    fails(REBOOT, "", ST.NO_SESSION, "REBOOT")
    for _, c in ipairs({ 0x0F, 0x12, 0x7E }) do
      fails(c, "", ST.UNKNOWN_COMMAND, string.format("MESSAGE_TYPE $%02X", c))
    end
    local f = transact(HELLO, hello(2, 0))
    if status_is(f, ST.BAD_VERSION, "HELLO 2.0") and len_is(f, 20, "HELLO 2.0") then
      check(f.payload == HELLO_RSP, "HELLO 2.0: payload %s, wanted %s", hex(f.payload), hex(HELLO_RSP))
    end
    fails(NOP, "", ST.NO_SESSION, "NOP after BAD_VERSION")
    fails(BYE, bye_req(0x01, "finished"), ST.OK, "BYE with no session")
    fails(BYE, bye_req(0x01, "finished"):sub(1, 40), ST.BAD_REQUEST,
          "BYE with LEN 40 and no session")

    section("HELLO")
    local hs = next_seq()
    f = transact(HELLO, hello(1, 0), { seq = hs })
    if status_is(f, ST.OK, "HELLO 1.0") and len_is(f, 20, "HELLO 1.0") then
      check(f.payload == HELLO_RSP, "HELLO 1.0: payload %s, wanted %s", hex(f.payload), hex(HELLO_RSP))
    end
    -- The kept SEQ is cleared when a session opens.
    fails(NOP, "", ST.OK, "NOP with the SEQ of the HELLO that opened the session",
          { seq = hs })
    status_is(transact(HELLO, hello(1, 0) .. "\0\0\0\0"), ST.OK, "HELLO with LEN 8")
    status_is(transact(HELLO, hello(1, 9)), ST.OK, "HELLO 1.9")
    status_is(transact(HELLO, hello(1, 0, "\xFF\xFF")), ST.OK, "HELLO with its reserved bytes set")
    f = transact(NOP, "")
    if status_is(f, ST.OK, "NOP") then len_is(f, 0, "NOP") end
    fails(NOP, "\0\0\0\0", ST.OK, "NOP with LEN 4")
    fails(NOP, "", ST.OK, "NOP with FLAGS and the reserved header bytes set",
          { hdr = { flags = 0xFF, rsv = "\xFF\xFF\xFF\xFF\xFF\xFF" } })
    for _, c in ipairs({ 0x0F, 0x12, 0x7E }) do
      fails(c, "", ST.UNKNOWN_COMMAND, string.format("MESSAGE_TYPE $%02X", c))
    end
    -- A frame whose MESSAGE_TYPE is not a request has no response.  A
    -- response to $81 or $FF would read as a response or a notification.
    for _, c in ipairs({ 0x00, 0x7F, 0x80, 0x81, 0xFF }) do
      for _, p in ipairs({ "", "\0\0\0\0" }) do
        send(frame(c, next_seq(), p))
        expect.bad_frames = expect.bad_frames + 1
        silent(T_RESP_SHORT + 0.5, string.format("MESSAGE_TYPE $%02X with LEN %d", c, #p))
      end
    end
    fails(NOP, "", ST.OK, "NOP after frames that are not requests")

    section("GET_CAPABILITIES")
    f = transact(GET_CAPABILITIES, "")
    if status_is(f, ST.OK, "GET_CAPABILITIES") and len_is(f, 56, "GET_CAPABILITIES") then
      local r = parse_capabilities(f.payload)
      local ok = true
      for n = 0, 127 do
        local want = n >= 1 and n <= 0x0E or n == FORMAT_TRACK or n == COPY_TRACK
        if SUSPEND_CHECKS or n < SUSPEND or n > REBOOT then
          ok = ok and bit(r.commands, n) == want
        end
      end
      check(ok, "GET_CAPABILITIES: COMMANDS %s, wanted MESSAGE_TYPEs 1 to 14, 16 and 17", hex(r.commands))
      check(r.notifications == bitmap(256, { MEDIA_CHANGED, PROGRESS }),
            "GET_CAPABILITIES: NOTIFICATIONS %s, wanted MEDIA_CHANGED and PROGRESS",
            hex(r.notifications))
      check(r.max_count == MAX_COUNT and r.max_data == MAX_DATA,
            "GET_CAPABILITIES: MAX_COUNT %d, MAX_DATA %d", r.max_count, r.max_data)
    end
    f = transact(GET_CAPABILITIES, "\0\0\0\0")
    status_is(f, ST.OK, "GET_CAPABILITIES with LEN 4")

    section("LIST_DRIVES")
    fails(LIST_DRIVES, "", ST.BAD_REQUEST, "LIST_DRIVES with LEN 0")
    f = transact(LIST_DRIVES, "\0\0\0\0")
    if not status_is(f, ST.OK, "LIST_DRIVES") then return end
    local list, err = parse_drives(f.payload)
    if not check(list ~= nil, "LIST_DRIVES: %s", tostring(err)) then return end
    local names = wanted_names()
    check(#f.payload == #names * ENTRY_LEN, "LIST_DRIVES: %d bytes for %d drives",
          #f.payload, #names)
    local used = {}
    for _, r in ipairs(list) do
      local name = r.name:gsub(" +$", "")
      local is_ata = name:sub(1, 2) == "HD"
      check(r.len == ENTRY_LEN, "LIST_DRIVES %s: LENGTH %d", name, r.len)
      check(not used[r.h], "LIST_DRIVES %s: handle %d is another drive's", name, r.h)
      used[r.h] = true
      check(r.name == name .. string.rep(" ", 16 - #name),
            "LIST_DRIVES: NAME '%s' padded with spaces", r.name)
      check(r.type == (is_ata and TYPE_ATA or TYPE_FLOPPY), "LIST_DRIVES %s: TYPE %d", name, r.type)
      check(r.addressing == (is_ata and ADDR_LBA or ADDR_TRACK) and r.rsv == "\0\0\0",
            "LIST_DRIVES %s: ADDRESSING %d, reserved %s", name, r.addressing, hex(r.rsv))
      local commands = { IDENTIFY, READ, WRITE, FLUSH, WRITE_TEST_PATTERN, VERIFY_TEST_PATTERN }
      if not is_ata then
        commands[#commands + 1] = FORMAT_TRACK
        commands[#commands + 1] = COPY_TRACK
      end
      check(r.commands == bitmap(128, commands), "LIST_DRIVES %s: COMMANDS %s, wanted %s", name,
            hex(r.commands), hex(bitmap(128, commands)))
      check(r.generators == bitmap(256, { RANDOM, RANDOM_SECTOR }),
            "LIST_DRIVES %s: GENERATORS %s, wanted RANDOM and RANDOM_SECTOR", name, hex(r.generators))
      local d = DISK[name] or {}
      d.name, d.h, d.ata = name, r.h, is_ata
      DRV[name] = d
    end
    for _, n in ipairs(names) do
      check(DRV[n] ~= nil, "LIST_DRIVES lists %s", n)
    end
    for _, n in ipairs({ "HD0", "HD1", "DF0", "DF1", "DF2", "DF3" }) do
      local wanted = false
      for _, m in ipairs(names) do wanted = wanted or m == n end
      if not wanted then check(DRV[n] == nil, "LIST_DRIVES doesn't list %s", n) end
    end
    if not (DRV.HD0 and DRV.DF0) then return end
    for h = 0, 255 do if not used[h] then ABSENT[#ABSENT + 1] = h end end
    say("LIST_DRIVES: %s", (function()
      local t = {}
      for _, r in ipairs(list) do t[#t + 1] = string.format("%s %d", r.name:gsub(" +$", ""), r.h) end
      return table.concat(t, ", ")
    end)())
    -- The handles are 0 up, so the entries from FIRST are the rest of the list.
    local all = f.payload
    for _, first in ipairs({ 1, #names - 1, #names, 255 }) do
      f = transact(LIST_DRIVES, string.char(first, 0xFF, 0xFF, 0xFF) .. "\0\0\0\0")
      if status_is(f, ST.OK, "LIST_DRIVES from " .. first) then
        check(f.payload == all:sub(first * ENTRY_LEN + 1), "LIST_DRIVES from %d: %d bytes, wanted %d",
              first, #f.payload, #all:sub(first * ENTRY_LEN + 1))
      end
    end

    for _, n in ipairs({ "HD0", "HD1" }) do if DRV[n] then load_disk(DRV[n]) end end
    if FLOPPY then
      DRV.DF0.path, DRV.DF1.path, DRV.DF2.path = ADF.ADF0, ADF.ADF1, ADF.ADF2
      load_disk(DRV.DF0)
      load_disk(DRV.DF1)
    end
    local hd0 = DRV.HD0

    section("SEQ")
    seq = 0xFFFD
    fails(NOP, "", ST.OK, "NOP SEQ $FFFE")
    fails(NOP, "", ST.OK, "NOP SEQ $FFFF")
    fails(NOP, "", ST.OK, "NOP SEQ $0000")
    seq = 0x12FE
    fails(NOP, "", ST.OK, "NOP SEQ $12FF")
    fails(NOP, "", ST.OK, "NOP SEQ $1300")
    seq = (rand_byte() << 8) | rand_byte()

    section("IDENTIFY")
    for _, n in ipairs({ "HD0", "HD1" }) do if DRV[n] then identify_ok(DRV[n]) end end
    for i = 1, math.min(8, #ABSENT) do
      fails(IDENTIFY, drive_req(ABSENT[i]), ST.NO_DRIVE, "IDENTIFY handle " .. ABSENT[i])
    end
    if not used[255] then
      fails(IDENTIFY, drive_req(255), ST.NO_DRIVE, "IDENTIFY handle 255")
    end
    fails(IDENTIFY, "", ST.BAD_REQUEST, "IDENTIFY with LEN 0")
    local r = transact(IDENTIFY, drive_req(hd0.h) .. "\0\0\0\0")
    if status_is(r, ST.OK, "IDENTIFY with LEN 8") then len_is(r, 88, "IDENTIFY with LEN 8") end
    r = transact(IDENTIFY, drive_req(hd0.h, "\xFF\xFF\xFF"))
    status_is(r, ST.OK, "IDENTIFY with its reserved bytes set")

    for _, n in ipairs({ "HD0", "HD1" }) do
      if DRV[n] then
        section("READ every sector of " .. n)
        read_all(DRV[n])
      end
    end

    section("READ out of range")
    local cap, m = hd0.cap, hd0.max
    local absent = ABSENT[1]
    read_ok(hd0, cap - 1, 1, "READ the last sector")
    read_ok(hd0, cap - m, m, "READ the last MAX_DATA")
    read_ok(hd0, 5, 3, "READ with its reserved bytes set", { rsv1 = 0xFF })
    read_ok(hd0, 6, 2, "READ with FLAGS and the reserved header bytes set",
            { hdr = { flags = 0x80, rsv = "\x01\x02\x03\x04\x05\x06" } })
    f = transact(READ, rw_req(hd0.h, 1, 7) .. "\0\0\0\0")
    if status_is(f, ST.OK, "READ with LEN 20") and len_is(f, SECTOR, "READ with LEN 20") then
      expect.read = expect.read + 1
      check(f.payload == hd0.sect[7], "READ with LEN 20: not the disk")
    end
    fails(READ, rw_req(hd0.h, 0, 0), ST.BAD_REQUEST, "READ COUNT 0")
    fails(READ, rw_req(hd0.h, m + 1, 0), ST.BAD_REQUEST, "READ one sector over MAX_DATA")
    fails(READ, rw_req(hd0.h, 0xFFFF, 0), ST.BAD_REQUEST, "READ COUNT $FFFF")
    fails(READ, rw_req(hd0.h, 0x10001, 0), ST.BAD_REQUEST, "READ COUNT $10001")
    for _, size in ipairs({ 0, 256, 1024, 0x8200 }) do
      fails(READ, rw_req(hd0.h, 1, cap, 0, size), ST.BAD_REQUEST,
            string.format("READ SECTOR_SIZE %d at CAPACITY", size))
    end
    fails(READ, rw_req(hd0.h, 1, cap), ST.OUT_OF_RANGE, "READ at CAPACITY")
    fails(READ, rw_req(hd0.h, 2, cap - 1), ST.OUT_OF_RANGE, "READ past the end")
    fails(READ, rw_req(hd0.h, m, cap - m + 1), ST.OUT_OF_RANGE,
          "READ MAX_DATA past the end")
    fails(READ, rw_req(hd0.h, 1, 0xFFFFFFFF), ST.OUT_OF_RANGE, "READ at $FFFFFFFF")
    fails(READ, rw_req(hd0.h, 1, 1 << 32), ST.OUT_OF_RANGE, "READ at 2^32")
    fails(READ, rw_req(hd0.h, 1, (1 << 32) + 5), ST.OUT_OF_RANGE, "READ at 2^32 + 5")
    fails(READ, rw_req(hd0.h, m, 0xFFFFFFF0), ST.OUT_OF_RANGE,
          "READ that crosses $FFFFFFFF")
    fails(READ, rw_req(hd0.h, 1, -1), ST.OUT_OF_RANGE, "READ at 2^64 - 1")
    fails(READ, rw_req(hd0.h, m, -16), ST.OUT_OF_RANGE, "READ that wraps past 2^64")
    fails(READ, rw_req(hd0.h, 1, 0):sub(1, 12), ST.BAD_REQUEST, "READ with LEN 12")
    fails(READ, drive_req(hd0.h), ST.BAD_REQUEST, "READ with LEN 4")
    if not DRV.HD1 then
      fails(READ, rw_req(absent, 1, 0), ST.NO_DRIVE, "READ with no drive")
    end
    fails(READ, rw_req(ABSENT[#ABSENT], 1, 0), ST.NO_DRIVE, "READ handle " .. ABSENT[#ABSENT])

    for _, n in ipairs({ "HD0", "HD1" }) do
      if DRV[n] then
        section("WRITE and read back, " .. n)
        writes(DRV[n])
      end
    end

    section("WRITE that fails")
    local one = rand_bytes(SECTOR)
    fails(WRITE, rw_req(hd0.h, 2, 10) .. one, ST.BAD_REQUEST,
          "WRITE COUNT 2 with one sector")
    fails(WRITE, rw_req(hd0.h, 0, 10), ST.BAD_REQUEST, "WRITE COUNT 0")
    fails(WRITE, drive_req(hd0.h), ST.BAD_REQUEST, "WRITE with LEN 4")
    fails(WRITE, rw_req(hd0.h, 1, cap) .. one, ST.OUT_OF_RANGE, "WRITE at CAPACITY")
    fails(WRITE, rw_req(hd0.h, 2, cap - 1) .. one .. one, ST.OUT_OF_RANGE,
          "WRITE past the end")
    fails(WRITE, rw_req(hd0.h, 1, 1 << 32) .. one, ST.OUT_OF_RANGE, "WRITE at 2^32")
    fails(WRITE, rw_req(absent, 1, 10) .. one, ST.NO_DRIVE, "WRITE with no drive")
    read_ok(hd0, 9, 3, "WRITE failed, read back")
    read_ok(hd0, 0, 1, "WRITE failed at 2^32, read back")
    read_ok(hd0, cap - 2, 2, "WRITE failed at the end, read back")
    write_ok(hd0, 11, rand_bytes(SECTOR), "WRITE COUNT 1 with two sectors",
             { extra = rand_bytes(SECTOR) })
    read_ok(hd0, 10, 3, "WRITE COUNT 1 with two sectors, read back")

    section("the order of the checks")
    -- Where more than one status applies, PROTOCOL.md sets which is sent.
    -- A WRITE's LEN is checked against 16 + COUNT x SECTOR_SIZE before the drive.
    fails(WRITE, drive_req(absent), ST.BAD_REQUEST, "WRITE with no drive and LEN 4")
    fails(WRITE, rw_req(absent, 1, 10):sub(1, 12), ST.BAD_REQUEST,
          "WRITE with no drive and LEN 12")
    fails(WRITE, rw_req(absent, 2, 10) .. one, ST.BAD_REQUEST,
          "WRITE with no drive and LEN short for COUNT")
    for _, n in ipairs({ 0xFFFF, 0x10000, 0x800000, 0xFFFFFFFF }) do
      fails(WRITE, rw_req(absent, n, 10), ST.BAD_REQUEST,
            string.format("WRITE with no drive, COUNT $%X and no DATA", n))
    end
    fails(WRITE, rw_req(absent, 1, 10, 0, 1024) .. one, ST.BAD_REQUEST,
          "WRITE with no drive and LEN short for SECTOR_SIZE 1024")
    fails(WRITE, rw_req(absent, 1, 10, 0, 1024) .. one .. one, ST.NO_DRIVE,
          "WRITE with no drive and SECTOR_SIZE 1024")
    fails(WRITE, rw_req(absent, 0, 10), ST.NO_DRIVE, "WRITE with no drive, COUNT 0 and no DATA")
    fails(WRITE, rw_req(absent, 0x10000, 10, 0, 0), ST.NO_DRIVE,
          "WRITE with no drive, COUNT $10000, SECTOR_SIZE 0 and no DATA")
    fails(WRITE, rw_req(hd0.h, 2, cap, 0, 256) .. one, ST.BAD_REQUEST, "WRITE SECTOR_SIZE 256 at CAPACITY")
    fails(WRITE, rw_req(hd0.h, 2, cap) .. one, ST.BAD_REQUEST,
          "WRITE at CAPACITY with LEN short for COUNT")
    fails(READ, rw_req(absent, 1, 0):sub(1, 12), ST.BAD_REQUEST, "READ with no drive and LEN 12")
    fails(IDENTIFY, drive_req(absent) .. "\0\0\0\0", ST.NO_DRIVE,
          "IDENTIFY with no drive and LEN 8")
    fails(FLUSH, drive_req(absent) .. "\0\0\0\0", ST.NO_DRIVE, "FLUSH with no drive and LEN 8")
    fails(READ, rw_req(absent, 0, 0), ST.NO_DRIVE, "READ with no drive and COUNT 0")
    fails(READ, rw_req(absent, 1, cap), ST.NO_DRIVE, "READ with no drive at CAPACITY")
    fails(READ, rw_req(hd0.h, 0, cap), ST.BAD_REQUEST, "READ COUNT 0 at CAPACITY")
    fails(READ, rw_req(hd0.h, m + 1, -1), ST.BAD_REQUEST,
          "READ one sector over MAX_DATA at 2^64 - 1")
    fails(WRITE, rw_req(hd0.h, 0, cap), ST.BAD_REQUEST, "WRITE COUNT 0 at CAPACITY")
    fails(RESUME, "", ST.NOT_SUSPENDED, "RESUME in a session")

    section("FLUSH")
    f = transact(FLUSH, drive_req(hd0.h))
    if status_is(f, ST.OK, "FLUSH HD0") then len_is(f, 0, "FLUSH HD0") end
    if DRV.HD1 then
      status_is(transact(FLUSH, drive_req(DRV.HD1.h)), ST.OK, "FLUSH HD1")
    end
    fails(FLUSH, drive_req(absent), ST.NO_DRIVE, "FLUSH with no drive")
    fails(FLUSH, "", ST.BAD_REQUEST, "FLUSH with LEN 0")

    -- Where the tests below write, 20 sectors apart.
    local P = cap // 8

    section("a retransmitted request")
    -- The kept response answers a retransmission, so the WRITE reaches the
    -- disk once.
    local data = rand_bytes(4 * SECTOR)
    local s = next_seq()
    local bytes = frame(WRITE, s, rw_req(hd0.h, 4, P) .. data)
    local w0 = ata.writes
    write_ok(hd0, P, data, "WRITE sent once", { seq = s, bytes = bytes })
    local w1 = ata.writes
    check(w1 > w0, "WRITE sent once: %d ATA writes", w1 - w0)
    write_ok(hd0, P, data, "WRITE retransmitted", { seq = s, bytes = bytes, kept = true })
    check(ata.writes == w1, "WRITE retransmitted: %d ATA writes", ata.writes - w1)
    s = next_seq()
    bytes = frame(READ, s, rw_req(hd0.h, 4, P))
    local first
    for n = 1, 2 do
      local ok
      ok, f = read_ok(hd0, P, 4, "READ sent " .. n .. " times", { seq = s, bytes = bytes, kept = n == 2 })
      if f then
        if n == 1 then first = f.payload
        else check(f.payload == first, "READ sent twice: the responses differ") end
      end
    end
    -- BAD_FRAME isn't kept, so the retransmission after it is executed.
    local ns
    fails(NOP, "", ST.OK, "NOP before a WRITE with a bad PCRC")
    s = next_seq()
    repeat
      data = rand_bytes(SECTOR, true)
      bytes = frame(WRITE, s, rw_req(hd0.h, 1, P + 5) .. data)
    until sofs(bytes) == 1
    local bad = bytes:sub(1, -2) .. string.char(bytes:byte(-1) ~ 0x40)
    f = transact(WRITE, nil, { seq = s, bytes = bad, reject = true })
    status_is(f, ST.BAD_FRAME, "WRITE with a bad PCRC")
    w0 = ata.writes
    write_ok(hd0, P + 5, data, "WRITE retransmitted after BAD_FRAME", { seq = s, bytes = bytes })
    check(ata.writes > w0, "WRITE retransmitted after BAD_FRAME: %d ATA writes", ata.writes - w0)
    read_ok(hd0, P + 4, 3, "WRITE after BAD_FRAME, read back")
    -- HELLO is always executed, even with the kept SEQ.
    s = next_seq()
    fails(NOP, "", ST.OK, "NOP", { seq = s })
    f = transact(HELLO, hello(1, 0), { seq = s })
    if status_is(f, ST.OK, "HELLO with the kept SEQ") then len_is(f, 20, "HELLO with the kept SEQ") end

    section("test patterns on HD0 that fail")
    pattern_failures(hd0, nil)
    section("test patterns on HD0 by LBA")
    pattern_ranges(hd0, { { 40, 1 }, { 41, 7 }, { 60, 33 }, { 100, 127 }, { 300, 200 },
                          { cap - 33, 33 } })
    section("test patterns on HD0, the bitmaps")
    pattern_bits(hd0, 600, 40, { 0, 9, 33, 39 })
    section("test patterns on HD0, retransmitted")
    pattern_repeat(hd0, 700, 11)
    section("WRITE_TEST_PATTERN of the whole of HD0")
    pattern_write(hd0, 0, cap, 0x600DF00D, 0x01020304, "WRITE_TEST_PATTERN HD0, the whole disk")
    pattern_verify(hd0, 0, cap, 0x600DF00D, 0x01020304, {}, {},
                   "VERIFY_TEST_PATTERN HD0, the whole disk")
    read_range(hd0, 0, 130, "READ HD0, the start of the pattern")
    read_range(hd0, cap - 130, cap, "READ HD0, the end of the pattern")
    if DRV.HD1 then
      section("WRITE_TEST_PATTERN of the whole of HD1")
      local hd1 = DRV.HD1
      pattern_write(hd1, 0, hd1.cap, 0x51A7E000, 0, "WRITE_TEST_PATTERN HD1, the whole disk")
      pattern_verify(hd1, 0, hd1.cap, 0x51A7E000, 0, {}, {},
                     "VERIFY_TEST_PATTERN HD1, the whole disk")
      pattern_bits(hd1, 30, 40, { 0, 9, 33, 39 })
    end

    section("an ATA sector that can't be read")
    -- The device's taps make sectors of HD0 fail.  Each takes ATA_BAD_SECS
    -- to fail, so 9 of them in one VERIFY_TEST_PATTERN take longer than
    -- T_RESP, and only PROGRESS keeps the request alive.
    local B = cap // 2 + 100
    ata_bad[B] = ATA_UNC
    f = transact(READ, rw_req(hd0.h, 4, B - 2))
    local what = "READ of a sector that can't be read"
    failure_ok(f, ST.DRIVE_ERROR, { head = string.char(0x20, ATA_DRDY | ATA_ERR, ATA_UNC, 0), done = 2,
                                    ms = ATA_BAD_SECS * 1000 }, what)
    read_ok(hd0, B - 2, 2, "READ the sectors before it")
    local bad = { 10, 11, 12, 13, 14, 15, 16, 17, 30 }
    for _, k in ipairs(bad) do ata_bad[B - 10 + k] = ATA_UNC end
    -- ABRT with another bit is an error for the sector.
    ata_bad[B - 10 + 13] = ATA_UNC | ATA_ABRT
    pattern_write(hd0, B - 10, 40, 0x0DDBA11, 0, "WRITE_TEST_PATTERN over sectors that can't be read")
    pattern_verify(hd0, B - 10, 40, 0x0DDBA11, 0, bad, {},
                   "VERIFY_TEST_PATTERN of 9 sectors that can't be read and 31 that can",
                   { progress = true })
    ata_bad = {}
    local H = B + 50
    ata_hang[H] = true
    f = transact(READ, rw_req(hd0.h, 3, H - 1))
    what = "READ of a sector the drive stays busy on"
    local p = failure_ok(f, ST.DRIVE_TIMEOUT, { done = 1 }, what)
    if p then
      check(p:byte(1) == 0x20 and p:byte(2) & ATA_BSY ~= 0 and p:byte(3) == 0 and p:byte(4) == 0,
            "%s: ATA_COMMAND, ATA_STATUS, ATA_ERROR and FAILED %s, wanted 20, BSY set, 00 and 00",
            what, hex(p:sub(1, 4)))
    end
    ata_hang = {}
    read_range(hd0, B - 12, H + 3, "READ once every sector can be read")

    section("an ATA sector that can't be written")
    -- The sectors on each side of the end of a command, and the first and last
    -- of the request.
    local W, unwritten = cap // 4, { 0, 5, 6, 126, 127, 128, 199 }
    for _, k in ipairs(unwritten) do ata_wbad[W + k] = ATA_IDNF end
    -- ABRT with another bit is an error for the sector.
    ata_wbad[W + 6] = ATA_IDNF | ATA_ABRT
    pattern_write(hd0, W, 200, 0x0DDBA11, 7, "WRITE_TEST_PATTERN of 7 sectors that can't be written",
                  { unwritten = unwritten, progress = true })
    f = transact(WRITE, rw_req(hd0.h, 4, W + 4) .. one:rep(4))
    failure_ok(f, ST.DRIVE_ERROR, { head = string.char(0x30, ATA_DRDY | ATA_ERR, ATA_IDNF, 0),
                                    ms = ATA_BAD_SECS * 1000 }, "WRITE of a sector that can't be written")
    ata_wbad = {}
    for _, k in ipairs(unwritten) do hd0.sect[W + k] = one end
    pattern_verify(hd0, W + 8, 118, 0x0DDBA11, 7, {}, all_bits(118),
                   "VERIFY_TEST_PATTERN of the sectors between them, from another start")
    read_range(hd0, W + 8, W + 126, "READ the sectors between them")
    read_range(hd0, W + 129, W + 199, "READ the sectors after them")
    write_ok(hd0, W, rand_bytes(127 * SECTOR), "WRITE every sector of them")
    write_ok(hd0, W + 127, rand_bytes(73 * SECTOR), "WRITE every sector of them")
    read_range(hd0, W - 1, W + 201, "READ once every sector can be written")

    section("an ATA error that isn't for a sector")
    for _, e in ipairs({ { ATA_DRDY | ATA_ERR, ATA_ABRT, "ABRT" }, { ATA_DRDY | ATA_DF, 0, "DF" },
                         { ATA_DRDY | ATA_DF | ATA_ERR, ATA_IDNF, "DF and IDNF" } }) do
      ata_refuse = { status = e[1], error = e[2] }
      local n = ata.faults
      for _, c in ipairs({ { WRITE_TEST_PATTERN, 0x30 }, { VERIFY_TEST_PATTERN, 0x20 } }) do
        what = tname(c[1]) .. " when the drive reports " .. e[3]
        f = transact(c[1], pat_req(hd0.h, RANDOM, 200, W, random_params(1, 0)))
        failure_ok(f, ST.DRIVE_ERROR, { head = string.char(c[2], e[1], e[2], 0),
                                        ms = ATA_BAD_SECS * 1000 }, what)
      end
      check(ata.faults == n + 2, "%s: %d ATA commands, wanted 2", e[3], ata.faults - n)
      ata_refuse = nil
    end
    write_ok(hd0, W, rand_bytes(127 * SECTOR), "WRITE once the drive reports no error")
    write_ok(hd0, W + 127, rand_bytes(73 * SECTOR), "WRITE once the drive reports no error")
    read_range(hd0, W - 1, W + 201, "READ once the drive reports no error")

    section("bad PCRC")
    -- `make` returns a payload, a new one each call, until the frame holds no
    -- $A5 but its SOF.
    local function bad_pcrc(mtype, make)
      local b
      repeat
        b = frame(mtype, next_seq(), make())
        b = b:sub(1, -2) .. string.char(b:byte(-1) ~ 0x40)
      until sofs(b) == 1
      return b
    end
    bytes = bad_pcrc(READ, function() return rw_req(hd0.h, 1, rand_byte()) end)
    f = transact(READ, nil, { seq = seq, bytes = bytes, reject = true })
    if status_is(f, ST.BAD_FRAME, "READ with a bad PCRC") then
      len_is(f, 0, "READ with a bad PCRC")
    end
    bytes = bad_pcrc(WRITE, function()
      return rw_req(hd0.h, 8, P + 20) .. rand_bytes(8 * SECTOR, true)
    end)
    f = transact(WRITE, nil, { seq = seq, bytes = bytes, reject = true })
    status_is(f, ST.BAD_FRAME, "WRITE with a bad PCRC")
    repeat
      bytes = frame(WRITE, next_seq(), rw_req(hd0.h, 1, P + 21) .. rand_bytes(SECTOR, true))
      bytes = bytes:sub(1, 16 + 16 + 100) .. string.char(bytes:byte(16 + 16 + 101) ~ 1)
              .. bytes:sub(16 + 16 + 102)
    until sofs(bytes) == 1
    f = transact(WRITE, nil, { seq = seq, bytes = bytes, reject = true })
    status_is(f, ST.BAD_FRAME, "WRITE with a data byte changed")

    -- A NOP inside the data of a WRITE that fails its PCRC.  The WRITE is
    -- discarded whole, so the NOP is never executed.
    local ws
    repeat
      ws, ns = next_seq(), next_seq()
      local d = rand_bytes(100, true) .. frame(NOP, ns, "")
                .. rand_bytes(SECTOR - 116, true)
      bytes = frame(WRITE, ws, rw_req(hd0.h, 1, P + 22) .. d)
      bytes = bytes:sub(1, -2) .. string.char(bytes:byte(-1) ~ 0x40)
    until sofs(bytes) == 2
    send(bytes)
    sent_request(ws)
    next_is(WRITE, ws, ST.BAD_FRAME, { reject = true }, "WRITE with a NOP inside and a bad PCRC")
    silent(T_IDLE + 0.5, "the NOP inside a WRITE with a bad PCRC")
    fails(NOP, "", ST.OK, "NOP after a WRITE with a NOP inside")
    read_ok(hd0, P + 19, 5, "bad PCRC, read back")

    section("bad HCRC")
    repeat
      bytes = frame(NOP, next_seq(), "")
      bytes = bytes:sub(1, 15) .. string.char(bytes:byte(16) ~ 0x01)
    until one_sof(bytes)
    send(bytes)
    expect.bad_frames = expect.bad_frames + 1
    silent(T_IDLE + 0.5, "NOP with a bad HCRC")
    fails(NOP, "", ST.OK, "NOP after a bad HCRC")
    repeat
      s = next_seq()
      data = rand_bytes(3 * SECTOR, true)
      bytes = frame(WRITE, s, rw_req(hd0.h, 3, P + 40) .. data)
      bytes = bytes:sub(1, 14) .. string.char(bytes:byte(15) ~ 0x80) .. bytes:sub(16)
    until one_sof(bytes)
    send(bytes)
    expect.bad_frames = expect.bad_frames + 1
    silent(T_IDLE + 0.5, "WRITE with a bad HCRC")
    read_ok(hd0, P + 40, 3, "WRITE with a bad HCRC, read back")

    -- A NOP inside the data of a WRITE whose header fails.  The search starts
    -- again after the SOF of the WRITE, so the NOP is found and executed.
    repeat
      ws, ns = next_seq(), next_seq()
      local d = rand_bytes(100, true) .. frame(NOP, ns, "")
                .. rand_bytes(SECTOR - 116, true)
      bytes = frame(WRITE, ws, rw_req(hd0.h, 1, P + 43) .. d)
      bytes = bytes:sub(1, 14) .. string.char(bytes:byte(15) ~ 0x80) .. bytes:sub(16)
    until sofs(bytes) == 2
    send(bytes)
    sent_request(ns)
    expect.bad_frames = expect.bad_frames + 1
    next_is(NOP, ns, ST.OK, nil, "NOP inside a WRITE with a bad HCRC")
    silent(T_IDLE + 0.5, "the rest of a WRITE with a bad HCRC")
    read_ok(hd0, P + 43, 1, "WRITE with a NOP inside and a bad HCRC, read back")
    repeat
      bytes = header(NOP, next_seq(), 6)
    until one_sof(bytes)
    send(bytes)
    expect.bad_frames = expect.bad_frames + 1
    silent(T_IDLE + 0.5, "NOP with LEN 6")
    fails(NOP, "", ST.OK, "NOP after LEN 6")

    section("dropped bytes")
    repeat
      bytes = frame(NOP, next_seq(), "")
    until one_sof(bytes)
    send(bytes:sub(1, 3) .. bytes:sub(5))
    expect.bad_frames = expect.bad_frames + 1
    silent(T_IDLE + 0.5, "NOP with a byte dropped")
    fails(NOP, "", ST.OK, "NOP after a NOP with a byte dropped")

    -- A READ one byte short, with a NOP straight after.  The SOF of the NOP
    -- becomes the READ's last byte, so the READ fails its PCRC and is
    -- discarded with that SOF, and the NOP is never executed.
    local rs, nop
    repeat
      rs, ns = next_seq(), next_seq()
      bytes = frame(READ, rs, rw_req(hd0.h, 1, 0))
      nop = frame(NOP, ns, "")
    until one_sof(bytes) and one_sof(nop)
    send(bytes:sub(1, 19) .. bytes:sub(21) .. nop)
    sent_request(rs)
    next_is(READ, rs, ST.BAD_FRAME, { reject = true }, "a short READ with a NOP after it")
    silent(T_IDLE + 0.5, "the NOP after a short READ")
    fails(NOP, "", ST.OK, "NOP after a short READ")

    -- A WRITE one byte short with a NOP in its data, and nothing after it.
    -- T_IDLE ends it, and the NOP is never executed.
    repeat
      data = rand_bytes(300, true) .. frame(NOP, next_seq(), "")
             .. rand_bytes(2 * SECTOR - 316, true)
      bytes = frame(WRITE, next_seq(), rw_req(hd0.h, 2, P + 60) .. data)
    until sofs(bytes) == 2
    send(bytes:sub(1, 600) .. bytes:sub(602))
    expect.bad_frames = expect.bad_frames + 1
    silent(T_IDLE + 0.5, "WRITE with a byte dropped and a NOP inside")
    read_ok(hd0, P + 60, 2, "WRITE with a byte dropped, read back")

    section("bytes discarded by the device")
    -- Part of a WRITE, then a PIPE_READ that reports discarded bytes and
    -- returns a NOP.  The NOP is answered at once and the WRITE never.
    repeat
      bytes = frame(WRITE, next_seq(), rw_req(hd0.h, 1, P + 80) .. rand_bytes(SECTOR, true))
    until one_sof(bytes)
    send(bytes:sub(1, 100))
    wait(0.2)
    check(in_waiting() == 0, "the part WRITE was not read")
    pipe.overrun = true
    local sent = now()
    f = transact(NOP, "")
    if status_is(f, ST.OK, "NOP after bytes discarded") then
      check(f.at - sent < T_IDLE * 0.8, "NOP after bytes discarded: %.2f s, not at once",
            f.at - sent)
    end
    silent(T_IDLE + 0.5, "after bytes discarded")
    read_ok(hd0, P + 80, 1, "WRITE cut short, read back")

    -- The same with the flag on a PIPE_READ that returns no bytes.  The NOP
    -- sent after it is answered at once, not read as more of the WRITE.
    repeat
      bytes = frame(WRITE, next_seq(), rw_req(hd0.h, 1, P + 81) .. rand_bytes(SECTOR, true))
    until one_sof(bytes)
    send(bytes:sub(1, 100))
    wait(0.2)
    check(in_waiting() == 0, "the part WRITE was not read")
    pipe.overrun, pipe.overrun_empty = true, true
    wait(0.2)
    check(not pipe.overrun, "a PIPE_READ with no bytes reported bytes discarded")
    sent = now()
    f = transact(NOP, "")
    if status_is(f, ST.OK, "NOP after bytes discarded and none returned") then
      check(f.at - sent < T_IDLE * 0.8,
            "NOP after bytes discarded and none returned: %.2f s, not at once", f.at - sent)
    end
    silent(T_IDLE + 0.5, "after bytes discarded and none returned")
    read_ok(hd0, P + 81, 1, "WRITE cut short with none returned, read back")

    section("LEN too large")
    -- The header, then LEN + 4 bytes with $A5 among them and a NOP inside, then
    -- a NOP.  The bytes are discarded unsearched, so only the second NOP is
    -- executed.
    local function big_header()
      local h
      repeat
        s = next_seq()
        h = header(WRITE, s, 65532)
      until one_sof(h)
      return h
    end
    bytes = big_header()
    ws = s
    local inside = next_seq()
    local after = next_seq()
    bytes = bytes .. rand_bytes(30000) .. frame(NOP, inside, "")
            .. rand_bytes(65532 + 4 - 30016) .. frame(NOP, after, "")
    check(sofs(bytes) > 100, "LEN too large: only %d $A5 in the payload", sofs(bytes))
    pipe.in_left = nil
    send(bytes)
    sent_request(ws)
    next_is(WRITE, ws, ST.BAD_REQUEST, { reject = true }, "WRITE with LEN 65532")
    check(pipe.in_left and pipe.in_left > 60000,
          "WRITE with LEN 65532: answered with %s bytes still to read",
          tostring(pipe.in_left))
    sent_request(after)
    next_is(NOP, after, ST.OK, nil, "NOP after LEN 65532")
    silent(T_IDLE + 0.5, "after LEN 65532")
    check(bad_rx == 0 and stray == 0, "LEN too large: the client got bytes outside a frame")

    -- Part of the payload LEN sets, then nothing for T_IDLE.  The skip ends there.
    bytes = big_header()
    ws = s
    send(bytes .. rand_bytes(1000, true))
    sent_request(ws)
    next_is(WRITE, ws, ST.BAD_REQUEST, { reject = true }, "WRITE with LEN 65532 cut short")
    silent(T_IDLE + 0.5, "WRITE with LEN 65532 cut short")
    fails(NOP, "", ST.OK, "NOP after LEN 65532 cut short")

    section("the client stops reading")
    pipe.fail_writes_until = now() + T_STALL + 1
    s = next_seq()
    send(frame(NOP, s, ""))
    sent_request(s)
    expect.requests = expect.requests + 1
    silent(T_STALL + 1.5, "NOP while every PIPE_WRITE fails")
    pipe.fail_writes_until = nil
    fails(NOP, "", ST.OK, "NOP once PIPE_WRITE works again")

    section("the device stops responding")
    local ev0 = #events
    pipe.fail_read = true
    f = transact(NOP, "", { timeout = 5 })
    status_is(f, ST.OK, "NOP after a failed PIPE_READ")
    new_values(ev0, "recovery after a failed PIPE_READ")
    ev0 = #events
    expect.resets = expect.resets + 1
    pipe.fail_write_after = 30
    s = next_seq()
    bytes = frame(READ, s, rw_req(hd0.h, 4, 0))
    send(bytes)
    sent_request(s)
    expect.requests = expect.requests + 1
    expect.read = expect.read + 4
    expect.resets = expect.resets + 1
    wait(2)
    pump()
    check(#rxbuf == 30 * 4, "READ cut off: %d bytes arrived, wanted 120", #rxbuf)
    rxbuf, rx_hdr_at = "", nil
    read_ok(hd0, 0, 4, "READ retransmitted", { seq = s, bytes = bytes, kept = true })
    new_values(ev0, "recovery after a failed PIPE_WRITE")

    section("a second HELLO")
    f = transact(HELLO, hello(2, 0))
    status_is(f, ST.BAD_VERSION, "HELLO 2.0 with a session open")
    fails(NOP, "", ST.OK, "NOP after BAD_VERSION, the session still open")
    status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO with a session open")
    fails(NOP, "", ST.OK, "NOP after the second HELLO")

    if FLOPPY then
      floppies()
    else
      section("DF0, with no disk")
      identify_fl(DRV.DF0, 0x01)
      fails(READ, rw_req(DRV.DF0.h, 1, 0), ST.NO_MEDIA, "READ DF0")
      fails(FORMAT_TRACK, rw_req(DRV.DF0.h, FL_SPT, 0), ST.NO_MEDIA, "FORMAT_TRACK DF0")
      copy_fails(copy_req(DRV.DF0.h, 1, 0, DRV.DF0.h, be64(0)), ST.NO_MEDIA, 0, "COPY_TRACK DF0")
    end

    section("the keyboard")
    local keys = {}
    for _, port in pairs(manager.machine.ioport.ports) do
      for name, field in pairs(port.fields) do keys[name] = field end
    end
    mem:write_u8(SCREEN, 0)
    for _, k in ipairs { { "Space", 1 }, { "Space", 2 }, { "Space", 0 }, { "Tab", 0 },
                         { "Cursor Right", 1 }, { "Cursor Left", 0 }, { "Cursor Left", 2 },
                         { "Space", 0 } } do
      local field = keys[k[1]]
      if check(field ~= nil, "MAME has the key " .. k[1]) then
        field:set_value(1)
        wait(0.2)
        field:clear_value()
        wait(1)
        local got = mem:read_u8(SCREEN)
        check(got == k[2], "%s: the screen is %d, wanted %d", k[1], got, k[2])
      end
    end

    section("BYE")
    local function screen(want, what)
      wait(0.5)
      local got = mem:read_u16(COP_BAR_STATE)
      check(got == want, "%s: the state's colour $%04X, wanted $%04X", what, got,
            want)
    end
    screen(RGB_CONNECTED, "the screen displays Connected")
    s = next_seq()
    f = transact(BYE, bye_req(0x01, "finished"), { seq = s })
    if status_is(f, ST.OK, "BYE") then len_is(f, 0, "BYE") end
    screen(RGB_NOT_CONNECTED, "the screen displays Not connected after BYE")
    -- The kept SEQ is cleared when a session closes.
    fails(NOP, "", ST.NO_SESSION, "NOP with the SEQ of the BYE that closed the session",
          { seq = s })
    fails(READ, rw_req(hd0.h, 1, 0), ST.NO_SESSION, "READ after BYE")
    fails(NOP, "", ST.NO_SESSION, "NOP after BYE")
    fails(BYE, bye_req(0x01, "finished"), ST.OK, "BYE with no session")
    fails(BYE, bye_req(0x01, "finished"):sub(1, 40), ST.BAD_REQUEST,
          "BYE with LEN 40 and no session")
    status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO after BYE")
    screen(RGB_CONNECTED, "the screen displays Connected after HELLO")
    fails(BYE, bye_req(0x02, "aborted") .. "\0\0\0\0", ST.OK, "BYE with LEN 48")
    fails(NOP, "", ST.NO_SESSION, "NOP after BYE with LEN 48")
    status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO")
    fails(BYE, bye_req(0x7F, "\x01\xFFnot ASCII"), ST.OK, "BYE with REASON $7F")
    fails(NOP, "", ST.NO_SESSION, "NOP after BYE with REASON $7F")

    section("T_SESSION")
    status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO")
    for n = 1, 7 do
      wait(1)
      fails(NOP, "", ST.OK, "NOP " .. n .. " s after the last")
    end
    -- T_SESSION counts from the end of a response, so the time a READ takes to
    -- send doesn't count.  A byte that is not part of a frame restarts it.
    wait(T_SESSION - 2)
    fails(NOP, "", ST.OK, "NOP T_SESSION - 2 s after the last response")
    read_ok(hd0, 0, m, "READ of MAX_DATA")
    wait(T_SESSION - 2)
    fails(NOP, "", ST.OK, "NOP T_SESSION - 2 s after the response to a long READ")
    wait(T_SESSION - 10)
    send("\0")
    silent(1, "a byte that is not part of a frame")
    wait(T_SESSION - 10)
    s = next_seq()
    fails(NOP, "", ST.OK, "NOP 2 x T_SESSION - 19 s after the last response, " ..
          "with a byte between", { seq = s })
    wait(T_SESSION + 0.5)
    screen(RGB_NOT_CONNECTED,
           "the screen displays Not connected once T_SESSION passes")
    -- The kept SEQ is cleared when T_SESSION closes the session, so the NOP is
    -- executed again.
    fails(NOP, "", ST.NO_SESSION, "NOP retransmitted T_SESSION + 1 s after its response",
          { seq = s })
    status_is(transact(HELLO, hello(1, 0)), ST.OK, "HELLO after T_SESSION")
    fails(NOP, "", ST.OK, "NOP after the HELLO")

    section("the counts")
    counts_are("the counts")

    if SUSPEND_CHECKS then
      suspend_mode()
      section("the counts since the last reboot")
      counts_are("the counts since the last reboot")
    end

    section("the end")
    check(stray == 0, "%d bytes from the Amiga outside a frame", stray)
    check(bad_rx == 0, "%d frames from the Amiga failed a check", bad_rx)
    check(bad_fields == 0, "%d frames from the Amiga with bit 7 clear or FLAGS or " ..
          "reserved bytes set, the first %s", bad_fields, tostring(bad_fields_first))
    check(#unknown == 0, "the device received commands it doesn't implement: %s",
          table.concat(unknown, " "))
    check(#bad_enter == 0, "%d ENTER_CMD_RESPs with complete or status-OK equal to " ..
          "the byte at progress or response, or $AA: %s", #bad_enter,
          table.concat(bad_enter, ", "))
    say("the device received %d RBCP resets", resets)
  end

  -- =========================================================================
  -- Running it
  -- =========================================================================
  local client = coroutine.create(script)
  local done = false

  local function finish()
    done = true
    if dirty_byte and not dirtied then
      say("FAIL chip RAM was never dirtied — rom_entry was not reached")
      failed = failed + 1
    end
    for _, n in ipairs({ "HD0", "HD1" }) do
      local d = DRV[n] or DISK[n]
      if d and d.sect then save_disk(d) end
    end
    say("%d checks passed, %d failed, %.1f emulated seconds", passed, failed, now())
    print(failed == 0 and "RESULT PASS" or "RESULT FAIL")
    if os.getenv("RBCP_SNAP") then manager.machine.video:snapshot() end
    manager.machine:exit()
  end

  emu.register_frame_done(function()
    if done then return end
    if coroutine.status(client) == "suspended" then
      local ok, err = coroutine.resume(client)
      if not ok then
        say("FAIL the script stopped: %s", tostring(err))
        failed = failed + 1
        finish()
        return
      end
    end
    if coroutine.status(client) == "dead" then
      finish()
    elseif now() > LIMIT then
      say("FAIL still running after %d emulated seconds", LIMIT)
      failed = failed + 1
      finish()
    end
  end)
end

adm_client()
