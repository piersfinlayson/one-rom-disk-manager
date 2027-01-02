-- cbm.lua — disk images and drives for the MAME tests of Commodore machines
--
-- Called with the directory for disk images, whether the machine is a C64, and
-- its address space.  Returns a table of functions.
--
-- What MAME does differently from a real machine:
--
--   - It doesn't emulate the cycles a C64 loses to the VIC-II with its screen on.
--   - Its VIC-20's timers take a cycle longer for each period, so times are 3% long.
--   - With two D64s loaded, both disks have the first one's ID.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local DISKS, IS_C64, mem = ...

-- ---------------------------------------------------------------------------
-- The drive.  CBM_DRIVE is one of these, and its DOS is what it identifies itself
-- as.
-- ---------------------------------------------------------------------------

local MODELS = {
  ["1540"]   = { dos = "CBM DOS V2.6 V170", layout = "d64" },
  ["1541"]   = { dos = "CBM DOS V2.6 1541", layout = "d64" },
  ["1541ii"] = { dos = "CBM DOS V2.6 1541", layout = "d64" },
  ["1570"]   = { dos = "CBM DOS V3.0 1570", layout = "d64" },
  ["1571"]   = { dos = "CBM DOS V3.0 1571", layout = "d64", two_sided = true },
  ["1581"]   = { dos = "COPYRIGHT CBM DOS V10 1581", layout = "d81" },
}
local model = MODELS[os.getenv("CBM_DRIVE") or "1541"]

-- ---------------------------------------------------------------------------
-- Disk images.  A disk is a table of 256 byte strings, one for each sector in
-- the order of a D64, D71 or D81 file.
-- ---------------------------------------------------------------------------

local TRACKS, layout
local index, all = {}, {}               -- index[track][sector], from 1

local function sectors_in(track)
  if layout == "d81" then return 40 end
  if track > 35 then track = track - 35 end
  if track < 18 then return 21 end
  if track < 25 then return 19 end
  if track < 31 then return 18 end
  return 17
end

-- Sets the kind of disk everything here is for: "d64", "d71" or "d81".
local function set_layout(name)
  layout = name
  TRACKS = ({ d64 = 35, d71 = 70, d81 = 80 })[name]
  for t in pairs(index) do index[t] = nil end
  for i in pairs(all) do all[i] = nil end
  for t = 1, TRACKS do
    index[t] = {}
    for s = 0, sectors_in(t) - 1 do
      all[#all + 1] = { t, s }
      index[t][s] = #all
    end
  end
end
set_layout(model.layout)

local function random_sector()
  local b = {}
  for i = 1, 256 do b[i] = string.char(math.random(0, 255)) end
  return table.concat(b)
end

-- The bytes padded with 0 to a sector.
local function sector(...)
  local s = table.concat { ... }
  return s .. ("\0"):rep(256 - #s)
end

-- Every sector of a track as free: a bit each, low byte first.
local function free_bits(t)
  return string.pack("<I" .. (sectors_in(t) + 7) // 8, (1 << sectors_in(t)) - 1)
end

-- Random sectors with a valid header and block availability map, which the drive
-- reads when a disk is inserted.
local function random_disk(id)
  local disk = {}
  for i = 1, #all do disk[i] = random_sector() end
  local name = "RANDOM" .. ("\xA0"):rep(12) .. id
  if layout == "d81" then
    disk[index[40][0]] = sector("\40\3D\0", name, "\xA03D\xA0\xA0")
    for half = 0, 1 do
      local map = {}
      for t = 1 + half * 40, 40 + half * 40 do map[#map + 1] = "\40" .. free_bits(t) end
      disk[index[40][1 + half]] = sector(half == 0 and "\40\2" or "\0\xFF", "D\xBB", id,
                                         "\xC0\0", ("\0"):rep(8), table.concat(map))
    end
    return disk
  end
  local map, counts, second = {}, {}, {}
  for t = 1, 35 do map[t] = string.char(sectors_in(t)) .. free_bits(t) end
  if layout == "d71" then
    for t = 36, 70 do
      counts[#counts + 1] = string.char(sectors_in(t))
      second[#second + 1] = free_bits(t)
    end
    disk[index[53][0]] = sector(table.concat(second))
  end
  local first = "\18\1A" .. (layout == "d71" and "\x80" or "\0") .. table.concat(map)
                .. name .. "\xA02A" .. ("\xA0"):rep(4)
  disk[index[18][0]] = sector(first, ("\0"):rep(0xDD - #first), table.concat(counts))
  return disk
end

local function save_disk(name, disk)
  local f = assert(io.open(DISKS .. "/" .. name, "wb"))
  f:write(table.concat(disk))
  f:close()
end

local function load_disk(name)
  local f = io.open(DISKS .. "/" .. name, "rb")
  if not f then return nil, 0 end
  local s = f:read("a")
  f:close()
  local disk = {}
  for i = 1, #all do disk[i] = s:sub(i * 256 - 255, i * 256) end
  return disk, #s
end

-- Writes a disk as a G64, which holds the bits on each track, so it can hold
-- bad sectors.  faults[track][sector] is the DOS error to cause, or "checksum"
-- or "ID" for a wrong one in the sector's header, or "filler" for a good sector whose
-- last two bytes aren't 0, because a 1541 stops writing in them.  faults[track][-1]
-- leaves the whole track without a sync mark.
local GCR = { [0] = 10, 11, 18, 19, 14, 15, 22, 23, 9, 25, 26, 27, 13, 29, 30, 21 }

local function gcr(bytes)
  local out = {}
  for i = 1, #bytes, 4 do
    local v = 0
    for j = i, i + 3 do
      local b = bytes:byte(j)
      v = v << 10 | GCR[b >> 4] << 5 | GCR[b & 15]
    end
    for shift = 32, 0, -8 do out[#out + 1] = string.char(v >> shift & 0xFF) end
  end
  return table.concat(out)
end

local function xor(s)
  local x = 0
  for i = 1, #s do x = x ~ s:byte(i) end
  return x
end

local TRACK_BYTES = { 7692, 7142, 6666, 6250 }  -- for 21, 19, 18 and 17 sectors
local G64_SLOT = 7928

local function g64_track(track, disk, id, faults)
  local size = TRACK_BYTES[({ [21] = 1, [19] = 2, [18] = 3, [17] = 4 })[sectors_in(track)]]
  local sync, out = ("\xFF"):rep(5), {}
  if faults[-1] then return ("\x55"):rep(size) end
  for s = 0, sectors_in(track) - 1 do
    local fault = faults[s]
    local id1, id2 = id:byte(1), id:byte(2)
    if fault == "ID" then id1 = id1 ~ 1 end
    local sum = s ~ track ~ id1 ~ id2
    if fault == "checksum" then sum = sum ~ 1 end
    local data = disk[index[track][s]]
    local data_sum = xor(data)
    if fault == 23 then data_sum = data_sum ~ 1 end
    out[#out + 1] = sync
      .. gcr(string.char(fault == 20 and 0 or 8, sum, s, track, id2, id1, 15, 15))
      .. ("\x55"):rep(9) .. sync
      .. gcr(string.char(fault == 22 and 0 or 7) .. data .. string.char(data_sum, 0, fault == "filler" and 0x0C or 0))
      .. ("\x55"):rep(8)
  end
  local t = table.concat(out)
  return t .. ("\x55"):rep(size - #t)
end

local function save_g64(name, disk, id, faults)
  local offsets, speeds, tracks = {}, {}, {}
  for half = 0, 83 do
    local t = half // 2 + 1
    if half % 2 == 0 and t <= TRACKS then
      offsets[#offsets + 1] = 12 + 84 * 8 + #tracks * (G64_SLOT + 2)
      speeds[#speeds + 1] = ({ [21] = 3, [19] = 2, [18] = 1, [17] = 0 })[sectors_in(t)]
      local data = g64_track(t, disk, id, faults[t] or {})
      tracks[#tracks + 1] = string.pack("<I2", #data) .. data
                            .. ("\0"):rep(G64_SLOT - #data)
    else
      offsets[#offsets + 1], speeds[#speeds + 1] = 0, 0
    end
  end
  local f = assert(io.open(DISKS .. "/" .. name, "wb"))
  f:write("GCR-1541\0", string.char(84), string.pack("<I2", G64_SLOT))
  for _, v in ipairs(offsets) do f:write(string.pack("<I4", v)) end
  for _, v in ipairs(speeds) do f:write(string.pack("<I4", v)) end
  f:write(table.concat(tracks))
  f:close()
end

-- The sectors of a set of tracks, each track in the given interleave.
local function in_order(tracks, interleave)
  local list = {}
  for _, t in ipairs(tracks) do
    local n, s, used = sectors_in(t), 0, {}
    local step = type(interleave) == "function" and interleave(t) or interleave
    for _ = 1, n do
      while used[s] do s = (s + 1) % n end
      used[s] = true
      list[#list + 1] = { t, s }
      s = (s + step) % n
    end
  end
  return list
end

local function every_track()
  local t = {}
  for i = 1, TRACKS do t[i] = i end
  return t
end

-- ---------------------------------------------------------------------------
-- Drives
-- ---------------------------------------------------------------------------

local images = {}
for tag, img in pairs(manager.machine.images) do
  local n = tag:match("^:iec(%d+):.*fdc") or tag:match("^:iec(%d+):.*c15")
  if n then images[tonumber(n)] = img end
end

local function drive_cpu(n)
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:iec" .. n .. ":") and d.spaces and d.spaces["program"]
       and d.state and d.state["PC"] then return d end
  end
end

-- Revision 2 of the 1581's DOS works out the CRC of each sector's header itself,
-- when bit 6 of $8D is set.  MAME's disk controller finishes before the drive has
-- read the last byte of the header, so the drive would find every header bad.
-- This clears the bit where the DOS checks it, which is as revision 1 does.
-- MAME crashes if Lua collects a tap while another at the same address is called.  So after a reset of
-- the machine, which runs the script again, the taps from before it are removed here.
for _, tap in pairs { dm_3k_write, dm_3k_read, dm_sector_tap } do tap:remove() end
for _, taps in ipairs { cbm_crc_taps or {}, cbm_tap_ports or {} } do
  for _, tap in ipairs(taps) do tap:remove() end
end
cbm_crc_taps = {}
-- CBM_DRIVE9 is drive 9, if it isn't CBM_DRIVE.
do
  for _, n in ipairs { 8, 9 } do
    local d = drive_cpu(n)
    local name = n == 9 and os.getenv("CBM_DRIVE9") or os.getenv("CBM_DRIVE") or "1541"
    if d and MODELS[name].layout == "d81" then
      local pc = d.state["PC"]
      cbm_crc_taps[#cbm_crc_taps + 1] =
        d.spaces["program"]:install_read_tap(0x8D, 0x8D, "crc", function (_, data)
          if pc.value >= 0xCD32 and pc.value <= 0xCD34 then return data & 0xBF end
        end)
    end
  end
end

-- In MAME a 1570 or 1571 finds no sync mark when it writes, until its head has been
-- to track 1.  In VICE it writes.  This has each drive's job queue move its head
-- there once the drive has started.
if model.dos:find("V3") then
  local moved
  cbm_head_frame = emu.add_machine_frame_notifier(function ()
    if moved or manager.machine.time:as_double() < 2.5 then return end
    moved = true
    for _, n in ipairs { 8, 9 } do
      local d = drive_cpu(n)
      if d then d.spaces["program"]:write_u8(0, 0xC0) end
    end
  end)
end

-- MAME runs the computer and the drive in turn, and one can be 20 us ahead of
-- the other.  A read then gets the lines as they were up to 20 us ago, and a
-- write reaches the drive late.  A 1540 or 1541 at the VIC-20's speed releases
-- CLK for only 34 us in each bit, so bits are missed that a real machine would
-- receive.  A timer makes the two catch up.  It is set as the last byte of an
-- instruction that uses a port is fetched, which is a cycle before it uses the port.
-- An instruction is found the first time it uses one.  While the program waits for a
-- busy drive the port doesn't change, and timers would only slow MAME down.
local STILL = 100                       -- reads
local last_read, still = nil, 0
local cpu_pc
for tag, d in pairs(manager.machine.devices) do
  if tag:match("^:[^:]*$") and d.spaces and d.spaces["program"] and d.state and d.state["PC"] then
    cpu_pc = d.state["PC"]
  end
end
local function catch_up() emu.wait(0) end
cbm_tap_ports = {}
local found = {}
local function find(writes)
  local pc = cpu_pc.value
  if found[pc] then return end
  found[pc] = true
  coroutine.wrap(function ()
    emu.wait(0)
    cbm_tap_ports[#cbm_tap_ports + 1] =
      mem:install_read_tap(pc + 2, pc + 2, "sync", function ()
        if writes or still < STILL then coroutine.wrap(catch_up)() end
      end)
  end)()
end
local function port_read(_, data)
  still = data == last_read and still + 1 or 0
  last_read = data
  find(false)
end
for _, port in ipairs(IS_C64 and { 0xDD00 } or { 0x911F, 0x912C }) do
  cbm_tap_ports[#cbm_tap_ports + 1] = mem:install_read_tap(port, port, "port", port_read)
  cbm_tap_ports[#cbm_tap_ports + 1] = mem:install_write_tap(port, port, "port", function () find(true) end)
end

-- Stops a drive's processor in a loop with interrupts masked.  A new program
-- counter takes effect in the middle of an instruction, so the loop comes after
-- a run of NOPs, and it is set again until the processor gets there.  Called
-- from a coroutine that is resumed each frame, unless pause is another way to wait.
local function halt_drive(n, pause)
  local d = drive_cpu(n)
  local space, pc = d.spaces["program"], d.state["PC"]
  for a = 0x0300, 0x03EF do space:write_u8(a, 0xEA) end
  space:write_u8(0x03F0, 0x78)                  -- sei
  space:write_u8(0x03F1, 0x4C)                  -- jmp $03F1
  space:write_u8(0x03F2, 0xF1)
  space:write_u8(0x03F3, 0x03)
  for _ = 1, 100 do
    pc.value = 0x0380;
    (pause or coroutine.yield)()
    if pc.value >= 0x03F0 and pc.value <= 0x03F4 then return end
  end
  error("the drive's processor didn't stop")
end

-- Starts a drive's ROM again, as switching it off and on does.  That ends a write, and the
-- drive's two VIAs lose what was in them.  Its ROM counts on that: it never sets the disk's
-- port to input.
local function reset_drive(n, pause)
  local space = drive_cpu(n).spaces["program"]
  local function no_power()
    if layout == "d81" then return end
    space:write_u8(0x1C0C, 0xEE)                -- read
    space:write_u8(0x1C03, 0)                   -- the disk's port is input
    space:write_u8(0x1800, 0)                   -- CLK and DATA released
  end
  no_power()
  halt_drive(n, pause)
  no_power()
  space:write_u8(0x03F4, 0x6C)                  -- jmp ($FFFC)
  space:write_u8(0x03F5, 0xFC)
  space:write_u8(0x03F6, 0xFF)
  space:write_u8(0x03F2, 0xF4)                  -- the loop's jmp
end

return {
  DOS = model.dos, two_sided = model.two_sided, set_layout = set_layout,
  tracks = function () return TRACKS end, layout = function () return layout end,
  sectors_in = sectors_in, index = index, all = all,
  random_sector = random_sector, random_disk = random_disk,
  save_disk = save_disk, load_disk = load_disk, save_g64 = save_g64,
  in_order = in_order, every_track = every_track,
  images = images, drive_cpu = drive_cpu, halt_drive = halt_drive,
  reset_drive = reset_drive,
}
