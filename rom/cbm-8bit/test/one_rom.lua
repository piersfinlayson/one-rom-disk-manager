-- one_rom.lua — a fake One ROM with the host-control plugin, for the MAME tests
-- of Commodore ROMs
--
-- Commands are decoded from the addresses of reads in the ROM's window.
-- Responses are written to the back channel.  Only the commands the disk manager
-- uses are implemented.
--
-- Called with the machine's address space and a table:
--
--   base, size     The ROM's window.
--   page           Which page of it is the command page, 0 by default.
--   unused         Where the part of the image that isn't read in a session starts, $0300 by default.
--   upper          Where the second half of a 16KB image is, if there is one.
--   sent(byte)     Called with each byte the ROM sends to the client.
--   flash          Files that are the images in its flash slots, in order.  The first is
--                  the one it serves.
--   basic          Where the BASIC ROM is, for dev.basic.
--   selected(at)   Whether the machine's reads of address at are of the ROM, and not of something else there.
--   whole          Set for a 16KB image that is in one piece at base.
--   first          The first byte of it that can be read, 0 by default.
--   half(at, v)    For a 32KB socket, whether A14 is 1 in a read of address at that returned v from MAME's own file.
--                  A 16KB image is the same in both halves.  A command has to be in the first.
--
-- Returns a table:
--
--   receive(s)     Bytes from the client.
--   waiting()      How many of them the ROM hasn't read.
--   stats          Counts of commands.
--   restart()      Leaves command-response mode and serves the image as it was
--                  before anything was written to it, as a restart does.
--   program(s, t)  Serves the image s, after t seconds without serving anything.
--   poke(at, s)    Writes bytes to the image it serves.
--   read(at, n)    Bytes of the image it serves, as the machine sees them.
--   in_session()   Whether it is in command-response mode.
--   strays(at, n)  Starts counting reads of the image after the back channel, other
--                  than of n bytes at at.  With no arguments, stops and returns the
--                  count.
--   full           Set to fail every PIPE_WRITE.
--   deaf           Set to ignore commands, as One ROM does without the plugin.
--   flash          The images in its flash slots, in order.  LOAD_SLOT fails for one that
--                  is false, as it does for an image for another kind of ROM.
--   served         The flash slot it serves, from 0.  GET_SERVED_SLOT_INFO reports
--                  0xFF once SLOT_POKE has written to it, as One ROM does.  It fails
--                  with a version before 0.1.5.
--   booted         The flash slot it booted from, or 0xFF.
--   poked()        Makes it as if SLOT_POKE had written to the image it serves.
--   ram_slots      How many RAM slots it has.  It serves slot 0 until SWITCH_SLOT.  One that was never
--                  loaded has other bytes, and can be written, read and served like any other.
--   active()       The RAM slot it serves.
--   image_size()   The size of the image it serves.
--   fault(g, c, a) Called before each command.  It returns "refuse" to make it fail, or
--                  "ignore" for a command that wasn't received.
--   basic          An image to serve in the BASIC ROM's place.
--   version        Its RBCP version, as three numbers.
--   firmware       Its own version, a string.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local mem, o = ...

local COMPLETE, STATUS_OK = 0xBB, 0xCC          -- CONFIG_RBCP_ in rbcp_config.s
local KNOCK = { 0x21, 0x52, 0x42, 0x43, 0x50, 0x21 }
local CHANNEL_IN = 512                          -- One ROM's log channel 1

local dev = { stats = { commands = 0, resets = 0, sessions = 0, writes = 0, loads = 0 },
              flash = {}, served = 0, booted = 0, ram_slots = 8, version = { 0, 1, 5 }, firmware = "0.8.2" }
for i, path in ipairs(o.flash) do
  local f = assert(io.open(path, "rb"))
  dev.flash[i] = f:read("a")
  f:close()
end

local cmd_resp, bch_base, bch_size = false, nil, 0
local token = 0
-- The RAM slots.  Each has its image, which is nil for the machine's own ROM file, and the
-- bytes written to it.  Slot 0 has the image it serves first.
local slots, active = { [0] = { written = {} } }, 0

-- A RAM slot, or nil if it doesn't have it.  RBCP doesn't say what is in one that was never loaded.
local function slot(n)
  if n >= dev.ram_slots then return nil end
  if not slots[n] then
    local t, v = {}, n * 37 + 11
    for i = 1, o.size do
      v = (v * 1103515245 + 12345) & 0x7FFFFFFF
      t[i] = string.char(v >> 16 & 0xFF)
    end
    slots[n] = { image = table.concat(t), written = {} }
  end
  return slots[n]
end

local recent = {}                               -- the last reads of the command page, for a failed SLOT_POKE
local gone_until = 0                            -- from program()
local unchanged = true                          -- no SLOT_POKE to it since it was loaded
local waiting, at = "", 1                       -- bytes from the client
local region                                    -- MAME's own copy of the ROM, while it serves the image
local serve, watch                              -- below

function dev.receive(s)
  waiting, at = waiting:sub(at) .. s, 1
end

function dev.waiting() return #waiting - at + 1 end

local function fatal(fmt, ...)
  print("FAIL " .. string.format(fmt, ...))
  manager.machine:exit()
end

-- The back channel is part of the image, which keeps what was written to it.
local function write(at, v)
  slots[active].written[at] = v
  if region then region:write_u8(at, v) end
end
local function put(i, v) write(bch_base - o.base + i, v & 0xFF) end

-- The disk manager's image is 0 in the back channel.
local function there(i)
  local at, s = bch_base - o.base + i, slots[active]
  return s.written[at] or s.image and s.image:byte(at + 1) or 0
end

local function data(i, v) put(8 + i, v) end

local function answer(ok)
  token = (token + 1) & 0xFFFF
  put(2, token)
  put(3, token >> 8)
  put(4, COMPLETE)
  put(5, ok and STATUS_OK or ~STATUS_OK)
end

local ARGS = {
  [0x00] = { [0x00] = 0, [0x01] = 9, [0x02] = 0, [0x04] = 1, [0x06] = 9 },
  [0x01] = { [0x00] = 0, [0x03] = 0, [0x05] = 0, [0x06] = 0, [0x07] = 5, [0x08] = 0, [0x09] = 0 },
  [0x02] = { [0x00] = 5, [0x01] = 1, [0x02] = 2 },
  [0x04] = { [0x00] = 0, [0x01] = 1, [0x02] = 6, [0x03] = 2 },
  [0xAA] = { [0xAA] = 0 },
}

local function execute(g, c, a)
  dev.stats.commands = dev.stats.commands + 1
  local fault = dev.fault and dev.fault(g, c, a)
  if fault == "ignore" then return end
  if fault == "refuse" then answer(false) return end
  if g == 0xAA then
    cmd_resp = false
    watch()
    dev.stats.resets = dev.stats.resets + 1
  elseif g == 0x02 and c == 0x02 then           -- LOAD_SLOT
    dev.stats.loads = dev.stats.loads + 1
    if a[1] == active then fatal("LOAD_SLOT to the slot it serves") end
    local s = a[1] < dev.ram_slots and dev.flash[a[2] + 1]
    if s then slots[a[1]] = { image = s, written = {} } end
    answer(s and true)
  elseif g == 0x02 and c == 0x01 then           -- SWITCH_SLOT
    -- The token goes up in the slot it served, and the result is in the new one.
    dev.stats.switches = (dev.stats.switches or 0) + 1
    token = (token + 1) & 0xFFFF
    put(2, token)
    put(3, token >> 8)
    put(4, ~COMPLETE)
    local ok = slot(a[1])
    if ok then active, unchanged = a[1], false serve() end      -- it doesn't know a slot it didn't load
    put(5, ok and STATUS_OK or ~STATUS_OK)
    put(4, COMPLETE)
  elseif g == 0x02 then                         -- SLOT_POKE
    local s, to = slot(a[5]), a[2] | a[3] << 8 | a[4] << 16
    local ok = s and to < (s.image and #s.image or o.size)
    dev.stats.pokes = (dev.stats.pokes or 0) + 1
    if ok then
      s.written[to] = a[1]
      if a[5] == active then unchanged = false write(to, a[1]) end
    else
      dev.stats.pokes_failed = (dev.stats.pokes_failed or 0) + 1
      if dev.stats.pokes_failed < 4 then
        print(string.format("        SLOT_POKE %d failed: slot %d, address $%06X.  PC and byte of the last reads:", dev.stats.pokes, a[5], to))
        print("        " .. table.concat(recent, " "))
      end
    end
    if cmd_resp then answer(ok and true) end
  elseif g == 0x00 and c == 0x00 then           -- NOP
    if cmd_resp then answer(true) end
  elseif g == 0x00 and c == 0x04 then           -- SWITCH_AND_EXIT
    if slot(a[1]) then active, unchanged = a[1], false end
    cmd_resp = false
    watch()
  elseif g == 0x00 and c ~= 0x01 then           -- EXIT_CMD_RESP_ACK and _RESTORE
    if not cmd_resp then return end
    if c == 0x02 then answer(true) end
    if c == 0x06 then for i = 1, a[9] do put(i - 1, a[i]) end end
    cmd_resp = false
    watch()
  elseif g == 0x00 then                         -- ENTER_CMD_RESP
    cmd_resp = true
    bch_base = o.base + (a[3] | a[4] << 8)
    bch_size = a[6] | a[7] << 8
    if a[8] ~= COMPLETE or a[9] ~= STATUS_OK then
      fatal("ENTER_CMD_RESP has other progress and response values")
    end
    token = there(2) | there(3) << 8            -- it continues from this
    dev.stats.sessions = dev.stats.sessions + 1
    answer(true)
  elseif g == 0x01 and c == 0x09 then           -- GET_SERVED_SLOT_INFO
    if dev.version[3] < 5 then answer(false) return end
    data(0, unchanged and dev.served or 0xFF) data(1, 0) data(2, 0) data(3, 0)
    answer(true)
  elseif g == 0x01 and c == 0x08 then           -- GET_BOOT_SLOT_INFO
    data(0, dev.booted) data(1, 0) data(2, 0) data(3, 0)
    answer(true)
  elseif g == 0x01 and c == 0x00 then           -- GET_FLASH_SLOT_COUNT
    data(0, #dev.flash)
    answer(true)
  elseif g == 0x01 and c == 0x03 then           -- GET_RAM_SLOT_INFO_ALL
    data(0, dev.ram_slots) data(1, active) data(2, 0) data(3, 0)
    answer(true)
  elseif g == 0x01 and c == 0x07 then           -- SLOT_PEEK
    local n, from, s = a[1] == 0 and 256 or a[1], a[2] | a[3] << 8 | a[4] << 16, slot(a[5])
    local image = s and (s.image or dev.flash[1])
    if not s or from + n > #image or n + 8 > bch_size then answer(false) return end
    for i = 0, n - 1 do data(i, s.written[from + i] or image:byte(from + i + 1)) end
    answer(true)
  elseif g == 0x01 and c == 0x05 then           -- GET_DEVICE_VERSION
    for i = 1, #dev.firmware do data(i - 1, dev.firmware:byte(i)) end
    data(#dev.firmware, 0)
    answer(true)
  elseif g == 0x01 then                         -- GET_PROTOCOL_VERSION
    data(0, dev.version[1]) data(1, dev.version[2]) data(2, dev.version[3]) data(3, 0)
    answer(true)
  elseif c == 0x00 then                         -- GET_PIPE_CAPABILITY
    data(0, 2)
    answer(true)
  elseif c == 0x01 then                         -- GET_PIPE_INFO
    if a[1] > 1 then answer(false) return end
    data(0, 0) data(1, a[1] == 0 and 0x01 or 0x02)
    data(2, 0xFF) data(3, 0) data(4, 1)
    answer(true)
  elseif c == 0x02 then                         -- PIPE_WRITE
    if a[5] ~= 0 or a[6] < 1 or a[6] > 4 or dev.full then
      answer(false)
      return
    end
    dev.stats.writes = dev.stats.writes + 1
    answer(true)
    for i = 1, a[6] do o.sent(a[i]) end
  elseif c == 0x03 then                         -- PIPE_READ
    local want = a[1] == 0 and 256 or a[1]
    if a[2] ~= 1 or want + 16 > bch_size then answer(false) return end
    local n = math.min(want, #waiting - at + 1, CHANNEL_IN)
    for i = 0, n - 1 do data(8 + i, waiting:byte(at + i)) end
    at = at + n
    data(0, n) data(1, n == want and 0x02 or 0)
    data(2, math.min(#waiting - at + 1, 0xFF))
    for i = 3, 7 do data(i, 0) end
    answer(true)
  end
end

local knocked, knock_at = false, 0
local group, command, args, want = nil, nil, {}, 0

function dev.restart()
  cmd_resp, group, command, want, unchanged = false, nil, nil, 0, true
  slots, active = { [0] = { image = slots[0].image, written = {} } }, 0
  watch()
end

local function run_command()
  local g, c = group, command
  group, command, knocked = nil, nil, false
  execute(g, c, args)
end

local function byte_in(b)
  if want > 0 then
    args[#args + 1] = b
    want = want - 1
    if want == 0 then run_command() end
    return
  end
  if group == nil then
    if not cmd_resp and not knocked then
      if b == KNOCK[knock_at + 1] then
        knock_at = knock_at + 1
        if knock_at == #KNOCK then knocked, knock_at = true, 0 end
        return
      end
      knock_at = b == KNOCK[1] and 1 or 0
      if b ~= 0xAA then return end
    end
    group = b
    return
  end
  command, args = b, {}
  local n = (ARGS[group] or {})[command]
  if n == nil then
    -- Before the session opens, the machine's own reads of the ROM can look
    -- like the start of a reset.
    if cmd_resp then
      if command == 0xAA then           -- a computer that was reset in the middle of a command sends RESET next
        group, command, knocked = nil, nil, false
        answer(false)
        return
      end
      print(table.concat(recent, ' ')) fatal("command %02X/%02X isn't one the disk manager uses", group, command)
    end
    group, command, knocked = nil, nil, false
    return
  end
  want = n
  if n == 0 then run_command() end
end

local function now() return manager.machine.time:as_double() end

function dev.program(s, seconds)
  dev.restart()
  slots[0].image, gone_until = s, now() + seconds
end

function dev.poke(at, s)
  for i = 1, #s do write(at + i - 1, s:byte(i)) end
end

function dev.poked() unchanged = false end

function dev.active() return active end

function dev.image_size() return slots[active].image and #slots[active].image or 0 end

function dev.in_session() return cmd_resp end

local function served(at, value)
  if now() < gone_until then return 0xFF end
  local s = slots[active]
  if s.image and at >= #s.image then at = at - #s.image end
  return s.written[at] or s.image and s.image:byte(at + 1) or value
end

local function address(at)
  return at < 0x2000 and o.base + at or o.upper + at - 0x2000
end

local cpu = o.cpu
local quiet = false                             -- while dev.read reads
local allowed, allowed_end, stray = nil, 0, 0   -- from dev.strays()

function dev.strays(at, n)
  allowed = at
  watch()
  if not at then return stray end
  allowed_end, stray = at + n, 0
end

local function look(at)
  if allowed and at >= (o.unused or 0x300) and at >> 8 ~= (o.page or 0) and (at < allowed or at >= allowed_end) then
    stray = stray + 1
  end
end

function dev.read(at, n)
  local t = {}
  quiet = true
  for i = 0, n - 1 do t[i + 1] = string.char(mem:read_u8(address(at + i))) end
  quiet = false
  return table.concat(t)
end

-- A C64's processor port switches its ROMs out, and One ROM isn't read then.
-- MAME 0.285 has another name for it than 0.289.
local port = o.port and emu.item((assert(o.port.items["0/m_port"] or o.port.items["0/port"], "MAME has no item for the processor port")))
local function selected(offset)
  if o.selected then return o.selected(offset) end
  return not port or port:read(0) & 0x02 ~= 0
end

-- Globals, because a tap is removed when Lua collects the object.  The script runs again
-- when the machine is reset.
for _, name in ipairs { "one_rom_tap", "one_rom_upper_tap", "one_rom_basic_tap" } do
  if _G[name] then _G[name]:remove() _G[name] = nil end
end
if o.basic then
  one_rom_basic_tap = mem:install_read_tap(o.basic, o.basic + 0x1FFF, "one_rom_basic",
    function (offset, value) return dev.basic and dev.basic:byte(offset - o.basic + 1) end)
end
-- With CBM_SELECT=1 the chip select stays active from one read of the ROM to the next, as on a VIC-20 whose decoder doesn't use the clock.  An
-- address is captured only on the first read after an access of something else.
local selects, elsewhere = os.getenv("CBM_SELECT") == "1", true
dev.missed = 0
if selects then
  one_rom_else_read = mem:install_read_tap(0x0000, o.base - 1, "else_read", function () elsewhere = true end)
  one_rom_else_write = mem:install_write_tap(0x0000, o.base - 1, "else_write", function () elsewhere = true end)
end
local function read(offset, value)
  if quiet then return served(offset - o.base, value) end
  if not selected(offset) then return end
  if o.half and o.half(offset, value) then return served(offset - o.base + 0x4000, value) end
  look(offset - o.base)
  if selects then
    local captured = elsewhere
    elsewhere = false
    if not captured then
      if cmd_resp and (offset - o.base) >> 8 == (o.page or 0) then dev.missed = dev.missed + 1 end
      return served(offset - o.base, value)
    end
  end
  if now() >= gone_until and not dev.deaf and not (cmd_resp and (offset - o.base) >> 8 ~= (o.page or 0)) then
    if cmd_resp then
      recent[#recent + 1] = string.format("%04X:%02X", cpu and cpu.state["CURPC"].value or 0, offset & 0xFF)
      if #recent > 40 then table.remove(recent, 1) end
    end
    byte_in(offset & 0xFF)
  end
  return served(offset - o.base, value)
end
local function read_upper(offset, value)
  if not quiet and not selected(offset) then return end
  if not quiet then look(offset - o.upper + 0x2000) end
  return served(offset - o.upper + 0x2000, value)
end

-- Lua is slow, and a VIC-20 runs its program from this ROM.  So in command-response mode, where One ROM
-- only looks at the command page, MAME reads its own copy of the ROM, and that has the image.
local own, original = nil, dev.flash[1]         -- that copy, and what MAME loaded into it

local function fill(image, written)
  for i = 0, o.size - 8, 8 do own:write_u64(i, (string.unpack("<I8", image, i % #image + 1))) end
  for i, v in pairs(written) do if i < o.size then own:write_u8(i, v) end end
end

if not selects and not o.half and not o.selected and not o.first and not o.whole then
  own = one_rom_own                             -- from before the machine was reset
  if own then fill(original, {}) end
  for _, r in pairs(own and {} or manager.machine.memory.regions) do
    local same = r.size == o.size
    for i = 0, o.size - 1 do same = same and r:read_u8(i) == original:byte(i + 1) end
    if same then own = r end
  end
  one_rom_own = own
end

-- Writes the image it serves to MAME's copy.
function serve()
  if region then fill(slots[active].image or original, slots[active].written) end
end

local function taps()
  for _, name in ipairs { "one_rom_tap", "one_rom_upper_tap" } do
    if _G[name] then _G[name]:remove() _G[name] = nil end
  end
  if region then
    local page = o.base + (o.page or 0) * 256
    one_rom_tap = mem:install_read_tap(page, page + 255, "one_rom", read)
    return
  end
  one_rom_tap = mem:install_read_tap(o.base + (o.first or 0), o.base + (o.whole and o.size or math.min(o.size, 0x2000)) - 1, "one_rom", read)
  if o.size > 0x2000 and not o.whole then
    one_rom_upper_tap = mem:install_read_tap(o.upper, o.upper + 0x1FFF, "one_rom_upper", read_upper)
  end
end
taps()

-- Has Lua read everything again.  A tap can't be changed while it is called, so that is done after the
-- instruction, and MAME's copy has the image that is served until then.
function watch()
  if not region then return end
  serve()
  region = nil
  coroutine.wrap(function ()
    emu.wait(0)
    if region then return end
    taps()
    fill(original, {})
  end)()
end

one_rom_frame = own and emu.add_machine_frame_notifier(function ()
  if region or not cmd_resp or allowed or now() < gone_until then return end
  region = own
  serve()
  taps()
end)

return dev
