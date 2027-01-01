-- dm_link.lua — joins a disk manager ROM in MAME to files, for run_client.py to
-- relay to and from the client
--
-- The files are in CBM_LINK:
--
--   to_rom      Bytes from the client, appended by the relay.
--   to_rom.read How many of them the ROM has read, written here.
--   from_rom    Bytes from the ROM, appended here.
--   stop        Ends the run when it appears.
--   bad.d64     The disk for CBM_BAD, below.
--   blank.mfi   The disk for CBM_BLANK, below.
--   knocks      How often each drive's head has been driven against its stop.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

_G.CBM_GEN = (_G.CBM_GEN or 0) + 1
if _G.CBM_GEN > 1 then return end

local function env(name)
  local v = os.getenv(name)
  if v ~= "" then return v end
end

local LINK   = env("CBM_LINK")
local HERE   = env("CBM_TEST")
local BASE   = tonumber(env("CBM_ROM_BASE"))
local IS_C64 = env("CBM_TARGET"):sub(1, 3) == "c64"

local cpu = manager.machine.devices[IS_C64 and ":u7" or ":ue10"]
local mem = cpu.spaces["program"]

local cbm = assert(loadfile(HERE .. "/cbm.lua"))(LINK, IS_C64, mem)

-- CBM_BAD is a track and a sector.  Drive 8 then has bad.d64 as a G64, with a
-- wrong checksum in that sector.
local bad_track, bad_sector = (env("CBM_BAD") or ""):match("^(%d+) (%d+)$")
if bad_track then
  cbm.save_g64("bad.g64", cbm.load_disk("bad.d64"), "D8",
               { [tonumber(bad_track)] = { [tonumber(bad_sector)] = 23 } })
  cbm.images[8]:load(LINK .. "/bad.g64")
end

-- CBM_BLANK is a drive that has an unformatted disk.
local blank = tonumber(env("CBM_BLANK") or "")
if blank then cbm.images[blank]:create(LINK .. "/blank.mfi") end

-- As in dm_test.lua.
if env("CBM_EXP") == "3k" then
  local ram = {}
  dm_3k_write = mem:install_write_tap(0x0800, 0x0FFF, "3k",
    function (offset, data) ram[offset] = data & 0xFF end)
  dm_3k_read = mem:install_read_tap(0x0800, 0x0FFF, "3k",
    function (offset, data) return ram[offset] or data end)
end

local heads = {}
for n = 8, 9 do
  local drive = cbm.drive_cpu(n)
  if drive and cbm.DOS:find("1541$") then
    heads[#heads + 1] = assert(loadfile(HERE .. "/head.lua"))(drive)
  end
end
local knocks = 0

local out = assert(io.open(LINK .. "/from_rom", "ab"))
local pending = {}
local device = assert(loadfile(HERE .. "/one_rom.lua"))(mem, {
  port = env("CBM_TARGET"):sub(1, 3) == "c64" and cpu, base = BASE, size = env("CBM_TARGET") == "c64c" and 0x4000 or 0x2000, upper = 0xE000,
  flash = { env("CBM_IMAGE"), env("CBM_IMAGE2") },
  sent = function (b) pending[#pending + 1] = string.char(b) end,
})
local inp = assert(io.open(LINK .. "/to_rom", "rb"))
local taken, reported = 0, 0

local function poll()
  local n = 0
  for _, head in ipairs(heads) do n = n + head.knocks end
  if n > knocks then
    knocks = n
    local f = assert(io.open(LINK .. "/knocks", "w"))
    f:write(tostring(n))
    f:close()
  end
  if #pending > 0 then
    out:write(table.concat(pending))
    out:flush()
    pending = {}
  end
  -- cbm.lua moves the head of some drives once they have started.
  if manager.machine.time:as_double() < 4 then return end
  inp:seek("set", taken)
  local s = inp:read("a")
  if s and #s > 0 then
    device.receive(s)
    taken = taken + #s
  end
  local read = taken - device.waiting()
  if read ~= reported then
    reported = read
    local f = assert(io.open(LINK .. "/to_rom.read.tmp", "w"))
    f:write(tostring(read))
    f:close()
    os.rename(LINK .. "/to_rom.read.tmp", LINK .. "/to_rom.read")
  end
end

local polls, stop_at = 0, nil
dm_link = emu.register_periodic(poll)
dm_link_frame = emu.add_machine_frame_notifier(function ()
  poll()
  polls = polls + 1
  -- A 1581 writes the last sectors to the disk about half a second after the command
  -- that wrote them.
  if polls == stop_at then manager.machine:exit() end
  if polls % 50 == 0 then
    local f = io.open(LINK .. "/stop", "rb")
    if f then
      f:close()
      stop_at = stop_at or polls + 50
    end
  end
end)
print("LINKED")
io.stdout:flush()
