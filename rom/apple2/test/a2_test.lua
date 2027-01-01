-- a2_test.lua — runs a client against an Apple II disk manager ROM in MAME, through a
-- fake One ROM
--
-- run.sh sets the environment.  The fake One ROM and the client are ../../cbm-8bit/test's.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local function env(name)
  local v = os.getenv(name)
  if v ~= "" then return v end
end

if _G.A2_RAN then
  print("FAIL the machine was reset")
  manager.machine:exit()
  return
end
_G.A2_RAN = true

local RUN   = env("A2_RUN")             -- a function in runs
local DISKS = env("A2_DISKS")
local CBM   = env("A2_CBM_TEST")

math.randomseed(tonumber(env("A2_SEED") or "1"))

local mem = manager.machine.devices[":maincpu"].spaces["program"]
local function now() return manager.machine.time:as_double() end

local began = now()
local checks, failures = 0, 0
local function check(ok, fmt, ...)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print((ok and "  ok    " or "  FAIL  ") .. string.format(fmt, ...))
  io.stdout:flush()
  return ok
end
local function note(fmt, ...) print("        " .. string.format(fmt, ...)) end

local client
local device, machine = assert(loadfile(env("A2_TEST") .. "/a2_rom.lua"))(function (b) client.byte(b) end)
local II, WHOLE, AT, HEADER = machine.II, machine.WHOLE, machine.AT, machine.HEADER
client = assert(loadfile(CBM .. "/client.lua"))({ write = device.receive, now = now, check = check })
local TYPE, STATUS = client.TYPE, client.STATUS

-- ---------------------------------------------------------------------------
-- The screen, as text.  It is hi-res page 2 in the ROM's font, or the text page for Apple's
-- own ROM.
-- ---------------------------------------------------------------------------

local ROWS, COLS = 24, 40
local glyphs = {}
do
  local f = assert(io.open(env("A2_FONT"), "r"))
  local bytes = f:read("a"):match("font:\n(.-)\n\n")
  f:close()
  local g, code = {}, 32
  for b in bytes:gmatch("%$(%x%x)") do
    g[#g + 1] = tonumber(b, 16)
    if #g == 8 then
      glyphs[table.concat(g, " ")] = code < 127 and string.char(code) or "(c)"
      g, code = {}, code + 1
    end
  end
end

local function row_address(row) return row % 8 * 0x80 + row // 8 * 0x28 end

local function screen_row(row)
  local t = {}
  for c = 0, COLS - 1 do
    local g = {}
    for y = 0, 7 do g[y + 1] = mem:read_u8(0x4000 + y * 0x400 + row_address(row) + c) end
    t[c + 1] = glyphs[table.concat(g, " ")] or "?"
  end
  return (table.concat(t):gsub(" +$", ""))
end

local function apple_row(row)
  local t = {}
  for c = 0, COLS - 1 do
    local v = mem:read_u8(0x0400 + row_address(row) + c) & 0x7F
    t[c + 1] = string.char(v < 0x20 and v + 0x40 or v)
  end
  return (table.concat(t):gsub(" +$", ""))
end

-- A II has a text screen until the other images are loaded, and with less than 48 KB of RAM after it too.
-- With 16 KB a READ or a WRITE is one sector.
local EARLY = II and apple_row or screen_row
local RAM = II and env("A2_RAM") or "48K"
local SMALL, ONE = RAM ~= "48K", RAM == "16K"
if SMALL then screen_row = apple_row end

-- The first row has the tabs and the state.  In graphics neither is text, and on a text screen the state is
-- "Not connected" from the start.
local function on_screen(text, row_of)
  if (row_of or screen_row) == apple_row then text = text:upper() end
  for r = 1, ROWS - 1 do if (row_of or screen_row)(r):find(text, 1, true) then return true end end
  return false
end

local function wait_screen(text, seconds, row_of)
  local limit = now() + (seconds or 5)
  while not on_screen(text, row_of) and now() < limit do coroutine.yield() end
  if not check(on_screen(text, row_of), "the screen has \"%s\"", text) then
    for r = 0, ROWS - 1 do note("%2d %s", r, (row_of or screen_row)(r)) end
  end
end

-- MAME's own picture, if there is one.  See A2_VIDEO in run.sh.
local function snapshot(name)
  if env("A2_VIDEO") then manager.machine.screens:at(1):snapshot(name .. ".png") end
end

local function space() manager.machine.natkeyboard:post(" ") client.wait(1) end

-- ---------------------------------------------------------------------------
-- Disks.  A disk is a table of the 256 byte sectors on each track, by the number in the
-- sector's header.  A .dsk file has them in the order DOS 3.3 numbers them.
-- ---------------------------------------------------------------------------

local TRACKS, SECTORS = 35, 16
local DOS_ORDER = { [0] = 0, 7, 14, 6, 13, 5, 12, 4, 11, 3, 10, 2, 9, 1, 8, 15 }

local function random_sector()
  local b = {}
  for i = 1, 256 do b[i] = string.char(math.random(0, 255)) end
  return table.concat(b)
end

local function random_disk()
  local disk = {}
  for t = 0, TRACKS - 1 do
    disk[t] = {}
    for s = 0, SECTORS - 1 do disk[t][s] = random_sector() end
  end
  return disk
end

local function save_disk(name, disk)
  local all = {}
  for t = 0, TRACKS - 1 do
    for s = 0, SECTORS - 1 do all[t * SECTORS + DOS_ORDER[s] + 1] = disk[t][s] end
  end
  local f = assert(io.open(DISKS .. "/" .. name, "wb"))
  f:write(table.concat(all))
  f:close()
end

local function load_disk(name)
  local f = assert(io.open(DISKS .. "/" .. name, "rb"))
  local s = f:read("a")
  f:close()
  local disk = {}
  for t = 0, TRACKS - 1 do
    disk[t] = {}
    for n = 0, SECTORS - 1 do
      local at = (t * SECTORS + DOS_ORDER[n]) * 256
      disk[t][n] = s:sub(at + 1, at + 256)
    end
  end
  return disk
end

local function sectors(disk, track, sector, count)
  local out = {}
  for s = sector, sector + count - 1 do out[#out + 1] = disk[track][s] end
  return table.concat(out)
end

local images = machine.drives

-- ---------------------------------------------------------------------------
-- Checked requests
-- ---------------------------------------------------------------------------

local function expect(what, status, type, payload, opt)
  local f = client.request(type, payload, opt)
  local got = f.status == -1 and "no response" or client.status_name(f.status)
  check(f.status == STATUS[status], "%s: %s%s, %.2f s", what, got,
        f.status == STATUS[status] and "" or ", not " .. status, f.time)
  return f
end

-- Values that the ROM reports, for the client
local function hex(s) return (s:gsub(".", function (c) return string.format("%02X ", c:byte()) end)) end

local function read(drive, track, sector, count)
  if ONE and count > 1 then
    local all, time, f = {}, 0, nil
    for s = sector, sector + count - 1 do
      f = client.request(TYPE.READ, client.range(drive, { track = track, sector = s, count = 1 }))
      all[#all + 1], time = f.payload, time + f.time
      if f.status ~= 0 then break end
    end
    check(f.status == 0, "READ of track %d, %d from %d, one at a time: %.2f s", track, count, sector, time)
    f.payload = table.concat(all)
    return f
  end
  return expect(string.format("READ of track %d, %d from %d", track, count, sector), "OK", TYPE.READ,
                client.range(drive, { track = track, sector = sector, count = count }))
end

local function hello()
  local f = expect("HELLO", "OK", TYPE.HELLO, "\1\0\0\0", { timeout = 1 })
  local name = f.payload:sub(5, 20):gsub(" +$", "")
  check(name == env("A2_MACHINE_NAME"), "the machine is \"%s\"", name)
  return f
end

-- Waits for the ROM to start and opens a session.
local function connect()
  while device.stats.sessions == 0 and now() < began + 60 do coroutine.yield() end
  check(device.stats.sessions > 0, "an RBCP session is open after %.2f s", now() - began)
  local limit = now() + 30
  while not on_screen("Not connected") and now() < limit do coroutine.yield() end
  check(on_screen("Not connected"), "image 2 is loaded and the drives are found after %.2f s, %d slots loaded",
        now() - began, device.stats.loads)
  return hello()
end

local function entries(f)
  local t, next = {}, f.payload
  while #next > 0 do                    -- one drive in each response
    next = client.request(TYPE.LIST_DRIVES, string.char(next:byte(3) + 1, 0, 0, 0)).payload
    f.payload = f.payload .. next
  end
  for at = 1, #f.payload, 72 do
    local drive, type, addressing = f.payload:byte(at + 2, at + 4)
    t[#t + 1] = { drive = drive, type = type, addressing = addressing,
                  name = f.payload:sub(at + 8, at + 23):gsub(" +$", "") }
  end
  return t
end

-- ---------------------------------------------------------------------------
-- The runs
-- ---------------------------------------------------------------------------

local runs, PATTERNS = {}, false

local function insert(n, name, disk)
  save_disk(name, disk)
  check(not images[n]:load(DISKS .. "/" .. name), "S6D%d has a disk", n)
end

-- The first disk, D1, is random, and D2 is empty.
function runs.first()
  local disk = random_disk()
  insert(1, "one.dsk", disk)
  connect()
  expect("GET_CAPABILITIES", "OK", TYPE.GET_CAPS, "", { timeout = 1 })
  local f = expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  note("%s", hex(f.payload:sub(1, 72)))
  for _, e in ipairs(entries(f)) do
    note("drive %02X is %s, type %d, addressing %d", e.drive, e.name, e.type, e.addressing)
  end
  f = expect("IDENTIFY S6D1", "OK", TYPE.IDENTIFY, "\x60\0\0\0")
  note("%s", hex(f.payload))
  if #f.payload < 92 then return end
  note("model \"%s\", %d sectors, volume %d", f.payload:sub(21, 60):gsub(" +$", ""), f.payload:byte(20), f.payload:byte(89))
  f = read(0x60, 17, 0, 16)
  check(f.payload == sectors(disk, 17, 0, 16), "all 16 sectors of track 17 match the disk")
  f = read(0x60, 17, 5, 3)
  check(f.payload == sectors(disk, 17, 5, 3), "3 sectors from 5 match")
  local start, wrong = now(), 0
  if ONE then
    for t = 0, TRACKS - 1 do
      if read(0x60, t, 0, 16).payload ~= sectors(disk, t, 0, 16) then wrong = wrong + 1 end
    end
    check(wrong == 0, "a whole disk matches, %d tracks wrong, %.1f s", wrong, now() - start)
    return
  end
  for t = 0, TRACKS - 1 do
    f = client.request(TYPE.READ, client.range(0x60, { track = t, sector = 0, count = 16 }))
    if f.status ~= 0 or f.payload ~= sectors(disk, t, 0, 16) then wrong = wrong + 1 end
  end
  check(wrong == 0, "a whole disk matches, %d tracks wrong, %.1f s", wrong, now() - start)
end

-- Compares the file that MAME wrote for a disk with the data it has to have.
local function check_disk(n, name, disk)
  images[n]:unload()
  local got, wrong = load_disk(name), {}
  for t = 0, TRACKS - 1 do
    for s = 0, SECTORS - 1 do
      if got[t][s] ~= disk[t][s] then wrong[#wrong + 1] = t .. "/" .. s end
    end
  end
  check(#wrong == 0, "%s has the right data, %d sectors wrong %s", name, #wrong, table.concat(wrong, " ", 1, math.min(#wrong, 8)))
  for i = 1, math.min(#wrong, 6) do
    local t, s = wrong[i]:match("(%d+)/(%d+)")
    local a, b, n, first = got[tonumber(t)][tonumber(s)], disk[tonumber(t)][tonumber(s)], 0, nil
    for k = 1, 256 do if a:byte(k) ~= b:byte(k) then n = n + 1 first = first or k end end
    note("%s: %d bytes differ, from byte %d: %s and not %s", wrong[i], n, first - 1, hex(a:sub(first, first + 7)), hex(b:sub(first, first + 7)))
  end
end

local function set(disk, track, sector, count, data)
  for i = 0, count - 1 do disk[track][sector + i] = data:sub(i * 256 + 1, i * 256 + 256) end
end

-- The three screens, as they are and during a READ.
function runs.screens()
  local disk = random_disk()
  insert(1, "one.dsk", disk)
  local opening = II and "OPENING THE RBCP SESSION" or "Opening the RBCP session"
  while not on_screen(opening, EARLY) and now() < began + 5 do coroutine.yield() end
  check(on_screen(opening, EARLY), "\"%s\" is on the screen after %.2f s", opening, now() - began)
  snapshot("opening")
  while not on_screen("Not connected") and now() < began + 20 do coroutine.yield() end
  client.wait(0.2)
  snapshot("home-not-connected")
  connect()
  wait_screen("Idle")
  wait_screen(SMALL and "Space: Next screen  (c) 2026 piers.rocks" or "Space: Next screen    (c) 2026 piers.rocks")
  snapshot("home")
  space()
  wait_screen("S6D1  Disk II")
  wait_screen("S6D2  Not detected")
  for t = 0, 17 do read(0x60, t, 0, 16) client.wait(0.02) end
  snapshot("drives")
  wait_screen("Floppy disk map:")
  wait_screen("Read                0 KB")
  wait_screen("Reading S6D1 track 17")
  space()
  wait_screen(env("A2_MACHINE_NAME") .. ":")
  wait_screen("Processor           " .. ((WHOLE or env("A2_MACHINE") == "apple2ee") and "65C02" or "6502"))
  wait_screen("RAM                 " .. (not II and "128 KB" or SMALL and RAM:sub(1, 2) .. " KB" or env("A2_LANGUAGE_CARD") and "64 KB" or "48 KB"))
  wait_screen("One ROM firmware    0.8.2")
  snapshot("about")
  space()
  wait_screen("onerom.org/u/dm")
  wait_screen("Idle")
end

-- MAME's IWM, which its later IIcs have, puts one write on the disk in one piece, and takes its length modulo a turn.  A
-- format is longer than a turn, so most of the track would be what was there before.
local function tracks_to_format()
  local m = env("A2_MACHINE")
  if m ~= "apple2c0" and m ~= "apple2cp" then return { 0, 20, 34 } end
  note("FORMAT_TRACK isn't tested, because MAME's %s can't write for more than a turn", m)
  return {}
end

-- Writing to the files MAME has in both drives.
function runs.write()
  local one, two = random_disk(), random_disk()
  insert(1, "one.dsk", one)
  insert(2, "two.dsk", two)
  connect()
  local disks = { [0x60] = one, [0x61] = two }
  for i = 1, 16 do
    local drive, track = 0x60 + i % 2, math.random(0, TRACKS - 1)
    local sector = i < 9 and 0 or math.random(0, 15)
    local count = i < 9 and 16 or math.random(1, 16 - sector)
    local data = {}
    for n = 1, count do data[n] = random_sector() end
    data = table.concat(data)
    local each = ONE and 1 or count
    for n = 0, count - 1, each do
      expect(string.format("WRITE of S6D%d track %d, %d from %d", drive - 0x5F, track, each, sector + n), "OK", TYPE.WRITE,
             client.range(drive, { track = track, sector = sector + n, count = each }) .. data:sub(n * 256 + 1, (n + each) * 256))
    end
    set(disks[drive], track, sector, count, data)
    local f = read(drive, track, 0, 16)
    check(f.payload == sectors(disks[drive], track, 0, 16), "it is what was written, and the rest is the same")
  end
  for _, t in ipairs(tracks_to_format()) do
    expect("FORMAT_TRACK " .. t, "OK", TYPE.FORMAT_TRACK,
           client.range(0x61, { track = t, sector = 0, count = 16 }) .. "\0\xFE\0\0")
    local f = read(0x61, t, 0, 16)
    check(f.payload == ("\0"):rep(4096), "it is all 0")
    set(two, t, 0, 16, f.payload)
  end
if PATTERNS then
  for _, c in ipairs(ONE and {} or { { 0x60, 5, 0x61, 9 }, { 0x61, 11, 0x60, 30 }, { 0x60, 2, 0x60, 3 } }) do
    expect(string.format("COPY_TRACK %d to %d", c[2], c[4]), "OK", TYPE.COPY_TRACK,
           client.range(c[1], { option = c[3], track = c[2], sector = 0, count = 16 }) .. client.address(c[4], 0))
    set(disks[c[3]], c[4], 0, 16, sectors(disks[c[1]], c[2], 0, 16))
  end
  local r = { track = 7, sector = 0, count = 16 }
  expect("WRITE_TEST_PATTERN", "OK", TYPE.WRITE_TEST, client.test_request(0x60, r, 0x12345678, 0x55AA55AA))
  set(one, 7, 0, 16, client.pattern(0x12345678, 0x55AA55AA):rep(16))
  local f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, client.test_request(0x60, r, 0x12345678, 0x55AA55AA))
  check(f.payload == ("\0"):rep(12), "no sector is different")
end
  client.wait(4)
  check_disk(1, "one.dsk", one)
  check_disk(2, "two.dsk", two)
end

-- The requests for modules without a module, and WRITE_SET.
function runs.modules()
  local disk = random_disk()
  insert(1, "one.dsk", disk)
  connect()
  for _, e in ipairs(entries(expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0"))) do note("%s, type %d, addressing %d", e.name, e.type, e.addressing) end
  if ONE then
    expect("MODULE_WRITE, which a II with 16 KB doesn't have", "UNKNOWN_COMMAND", 0x12, ("\0"):rep(8))
  else
    local f = expect("MODULE_INFO", "OK", 0x15, "")
    local groups, glen, areas, alen = f.payload:byte(9, 12)
    check(#f.payload == (12 + groups * glen + areas * alen + 3) // 4 * 4, "%d bytes, %d groups, %d areas", #f.payload, groups, areas)
    local slot = f.payload:byte(5)
    check(slot >= 2 and f.payload:byte(8) == 8, "the first free slot is %d, and there are %d places", slot, f.payload:byte(8))
    for i = 0, areas - 1 do
      local kind, _, at, size = string.unpack(">BBI2I2", f.payload, 13 + groups * glen + i * alen)
      note("area %02X $%04X %d", kind, at, size)
    end
    f = expect("MODULE_LIST", "OK", 0x14, "\0\0\0\0")
    check(f.payload == ("\0"):rep(8) .. "\44\0\0\0", "no modules: %d bytes", #f.payload)
    for s = 0, slot - 1 do
      expect("MODULE_WRITE to slot " .. s .. ", which is the ROM's", "BAD_REQUEST", 0x12, string.char(s, 4, 255, 0, 0, 0, 0, 0) .. ("x"):rep(256))
    end
    expect("MODULE_START of another build", "UNSUPPORTED", 0x13, ("\0"):rep(56))
    local a, b = random_sector(), random_sector()
    expect("WRITE_SET of sectors 4 and 11", "OK", 0x16, client.range(0x60, { track = 9, sector = 3, count = 9 }) .. a .. b .. "\2\1\0\0")
    disk[9][4], disk[9][11] = a, b
  end
  local f = read(0x60, 9, 0, 16)
  check(f.payload == sectors(disk, 9, 0, 16), "the disk has what it has to")
  client.wait(4)
  check_disk(1, "one.dsk", disk)
end

-- Disks from before DOS 3.3, with 13 sectors on a track.  A .d13 file has them in the order of their numbers.
function runs.thirteen()
  SECTORS, DOS_ORDER = 13, {}
  for s = 0, 12 do DOS_ORDER[s] = s end
  local one, two = random_disk(), random_disk()
  insert(1, "one.d13", one)
  insert(2, "two.d13", two)
  connect()
  local disks = { [0x60] = one, [0x61] = two }
  for drive = 0x60, 0x61 do
    local f = expect(string.format("IDENTIFY S6D%d", drive - 0x5F), "OK", TYPE.IDENTIFY, string.char(drive) .. "\0\0\0")
    check(f.payload:byte(20) == 13, "it has %d sectors", f.payload:byte(20) or 0)
  end
  local wrong = 0
  for t = 0, TRACKS - 1 do
    if read(0x60, t, 0, 13).payload ~= sectors(one, t, 0, 13) then wrong = wrong + 1 end
  end
  check(wrong == 0, "a whole disk matches, %d tracks wrong", wrong)
  for i = 1, 10 do
    local drive, track = 0x60 + i % 2, math.random(0, TRACKS - 1)
    local sector = i < 6 and 0 or math.random(0, 12)
    local count = ONE and 1 or i < 6 and 13 or math.random(1, 13 - sector)
    local data = {}
    for n = 1, count do data[n] = random_sector() end
    data = table.concat(data)
    expect(string.format("WRITE of S6D%d track %d, %d from %d", drive - 0x5F, track, count, sector), "OK", TYPE.WRITE,
           client.range(drive, { track = track, sector = sector, count = count }) .. data)
    set(disks[drive], track, sector, count, data)
    check(read(drive, track, 0, 13).payload == sectors(disks[drive], track, 0, 13), "it is what was written, and the rest is the same")
  end
  for _, t in ipairs(tracks_to_format()) do
    expect("FORMAT_TRACK " .. t, "OK", TYPE.FORMAT_TRACK, client.range(0x61, { track = t, sector = 0, count = 13 }) .. "\0\xFE\0\0")
    local f = read(0x61, t, 0, 13)
    check(f.payload == ("\0"):rep(13 * 256), "it is all 0")
    set(two, t, 0, 13, f.payload)
  end
  if PATTERNS then
    expect("COPY_TRACK 5 to 9", "OK", TYPE.COPY_TRACK,
           client.range(0x60, { option = 0x61, track = 5, sector = 0, count = 13 }) .. client.address(9, 0))
    set(two, 9, 0, 13, sectors(one, 5, 0, 13))
  end
  client.wait(4)
  check_disk(1, "one.d13", one)
  check_disk(2, "two.d13", two)
end

-- A hard disk on a card, whose own code reads and writes it.  run.sh makes the disk.
function runs.hard()
  local f = assert(io.open(DISKS .. "/hard.hdv", "rb"))
  local disk = f:read("a")
  f:close()
  local size = #disk // 512
  local function blocks(at, count) return disk:sub(at * 512 + 1, (at + count) * 512) end
  local function range(at, count, option)
    return string.pack(">BBI2I4I8", 0x70, option or 0, 512, count, at)
  end
  local floppy = random_disk()
  insert(1, "one.dsk", floppy)
  connect()
  machine.apple_reads()
  device.strays(0, 0)
  local names = {}
  for _, e in ipairs(entries(expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0"))) do
    names[#names + 1] = string.format("%s=%d/%d", e.name, e.type, e.addressing)
  end
  check(table.concat(names, " "):find("S6D1=2/2 S7D1=4/1", 1, true), "the drives are %s", table.concat(names, " "))
  f = expect("IDENTIFY S7D1", "OK", TYPE.IDENTIFY, "\x70\0\0\0")
  local capacity = string.unpack(">I4", f.payload, 13)
  note("model \"%s\", %d blocks of the disk's %d", f.payload:sub(21, 60):gsub(" +$", ""), capacity, size)
  check(capacity > size * 0.9 and capacity <= size, "that is how big it is")
  for i = 1, 24 do
    local count = i < 13 and 8 or math.random(1, 8)
    local at = i == 1 and 0 or i == 2 and capacity - 8 or math.random(0, capacity - 8)
    if i % 2 == 0 and i > 2 then
      local data = {}
      for n = 1, count * 2 do data[n] = random_sector() end
      data = table.concat(data)
      expect(string.format("WRITE of %d blocks from %d", count, at), "OK", TYPE.WRITE, range(at, count) .. data)
      disk = disk:sub(1, at * 512) .. data .. disk:sub((at + count) * 512 + 1)
    end
    f = expect(string.format("READ of %d blocks from %d", count, at), "OK", TYPE.READ, range(at, count))
    check(f.payload == blocks(at, count), "it is what is there")
  end
  local params = string.pack(">I2I2I4I4", 8, 0, 0x01020304, 0)
  expect("WRITE_TEST_PATTERN", "OK", TYPE.WRITE_TEST, range(100, 64, 2) .. params)
  f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, range(100, 64, 2) .. params)
  check(f.payload == ("\0"):rep(#f.payload), "no block is different")
  check(not machine.ram_on(), "the ROM is back in place of the RAM")
  local n, apple_reads = device.strays(), machine.apple_reads()
  check(n == 0 and apple_reads == 0, "the card's code read One ROM's image %d times, and Apple's ROMs %d times", n, apple_reads)
  f = client.request(TYPE.READ, range(capacity + 1, 1))
  check(f.status ~= 0 and f.status ~= -1, "a block after the last is an error, 0x%02X", f.status)
  f = read(0x60, 12, 0, 16)
  check(f.payload == sectors(floppy, 12, 0, 16), "S6D1 still works")
  space()
  wait_screen("S7D1  Hard disk")
end

-- A 3.5 inch disk of 800 KB in S5D1.  S5D2 is empty until near the end.  A IIc Plus has one drive of its own.
function runs.disk35()
  local BLOCKS, disk = 1600, {}
  for b = 0, BLOCKS - 1 do disk[b] = random_sector() .. random_sector() end
  local function blocks(at, count) return table.concat(disk, "", at, at + count - 1) end
  local function range(at, count, option, drive) return string.pack(">BBI2I4I8", drive or 0x50, option or 0, 512, count, at) end
  local function load(n, name, data)
    local f = assert(io.open(DISKS .. "/" .. name, "wb"))
    f:write(data)
    f:close()
    check(not machine.sony[n]:load(DISKS .. "/" .. name), "S5D%d has a disk", n)
  end
  load(1, "one.po", blocks(0, BLOCKS))
  local floppy = random_disk()
  insert(1, "one.dsk", floppy)
  connect()
  local names = {}
  for _, e in ipairs(entries(expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0"))) do
    names[#names + 1] = string.format("%s=%d/%d", e.name, e.type, e.addressing)
  end
  local both = env("A2_MACHINE") ~= "apple2cp"
  check(table.concat(names, " "):find(both and "S5D1=4/1 S5D2=4/1 S6D1=2/2" or "S5D1=4/1 S6D1=2/2", 1, true), "the drives are %s", table.concat(names, " "))
  local f = expect("IDENTIFY S5D1", "OK", TYPE.IDENTIFY, "\x50\0\0\0", { timeout = 10 })
  local capacity = #f.payload > 16 and string.unpack(">I4", f.payload, 13) or 0
  check(capacity == BLOCKS, "\"%s\" has %d blocks", f.payload:sub(21, 60):gsub(" +$", ""), capacity)
  f = client.request(TYPE.READ, range(0, 1, 0, 0x51))
  check(f.status == (both and 0x12 or STATUS.NO_DRIVE), "READ of S5D2, which is empty, is 0x%02X, %.1f s", f.status, f.time)
  -- MAME is slow on a IIc Plus while One ROM serves Apple's ROM, so it reads an eighth of the disk.
  local wrong, start, step = 0, now(), env("A2_MACHINE") == "apple2cp" and 64 or 8
  for at = 0, BLOCKS - 1, step do
    f = client.request(TYPE.READ, range(at, 8))
    if f.status ~= 0 or f.payload ~= blocks(at, 8) then wrong = wrong + 1 end
  end
  check(wrong == 0, "%d blocks of %d match, %d READs wrong, %.1f s", BLOCKS * 8 // step, BLOCKS, wrong, now() - start)
  for i = 1, 16 do
    local count = i < 9 and 8 or math.random(1, 8)
    local at, data = i == 1 and 0 or i == 2 and BLOCKS - 8 or math.random(0, BLOCKS - 8), {}
    for n = 1, count do data[n] = random_sector() .. random_sector() end
    expect(string.format("WRITE of %d blocks from %d", count, at), "OK", TYPE.WRITE, range(at, count) .. table.concat(data))
    for n = 1, count do disk[at + n - 1] = data[n] end
    f = expect(string.format("READ of %d blocks from %d", count, at), "OK", TYPE.READ, range(at, count))
    check(f.payload == blocks(at, count), "it is what is there")
  end
  local params = string.pack(">I2I2I4I4", 8, 0, 0x01020304, 0)
  expect("WRITE_TEST_PATTERN", "OK", TYPE.WRITE_TEST, range(600, 64, 2) .. params)
  f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, range(600, 64, 2) .. params)
  check(f.payload == ("\0"):rep(#f.payload), "no block is different")
  for b = 600, 663 do disk[b] = client.pattern(0x01020304, 0):rep(2):sub(1, 512) end
  f = client.request(TYPE.READ, range(BLOCKS, 1))
  check(f.status ~= 0 and f.status ~= -1, "a block after the last is an error, 0x%02X", f.status)
  if both then
    load(2, "two.po", blocks(0, BLOCKS))
    f = expect("READ of S5D2, with a disk", "OK", TYPE.READ, range(40, 8, 0, 0x51))
    check(f.payload == blocks(40, 8), "it is what is there")
  end
  f = read(0x60, 12, 0, 16)
  check(f.payload == sectors(floppy, 12, 0, 16), "S6D1 still works")
  check(not machine.ram_on(), "the ROM is back in place of the RAM")
  space()
  wait_screen("S5D1  3.5 inch disk")
  client.wait(4)
  machine.sony[1]:unload()
  local file = assert(io.open(DISKS .. "/one.po", "rb"))
  local saved = file:read("a")
  file:close()
  local bad = {}
  for b = 0, BLOCKS - 1 do if saved:sub(b * 512 + 1, b * 512 + 512) ~= disk[b] and (b < 600 or b > 663) then bad[#bad + 1] = b end end
  check(#bad == 0, "MAME saved the disk, %d blocks wrong %s", #bad, table.concat(bad, " ", 1, math.min(#bad, 8)))
end

-- Going from one 3.5 inch drive to the other, as a copy does.
function runs.both35()
  local data = {}
  for n = 1, 2 do
    local t = {}
    for i = 1, 3200 do t[i] = random_sector() end
    data[n] = table.concat(t)
    local name = DISKS .. "/both" .. n .. ".po"
    local f = assert(io.open(name, "wb"))
    f:write(data[n])
    f:close()
    check(not machine.sony[n]:load(name), "S5D%d has a disk", n)
  end
  connect()
  local function identify(n)
    local f = expect("IDENTIFY S5D" .. n, "OK", TYPE.IDENTIFY, string.char(0x4F + n, 0, 0, 0), { timeout = 10 })
    check(f.payload:byte(2) & 2 ~= 0, "it has a disk, FLAGS 0x%02X, %.2f s", f.payload:byte(2), f.time)
  end
  local function part(n, at)
    local f = expect(string.format("READ of S5D%d, 8 blocks from %d", n, at), "OK", TYPE.READ, string.pack(">BBI2I4I8", 0x4F + n, 0, 512, 8, at))
    check(f.payload == data[n]:sub(at * 512 + 1, at * 512 + 4096), "it is what is there")
  end
  identify(1)
  identify(2)
  part(1, 0)
  for i = 1, 4 do
    for n = 1, 2 do part(n, i * 200) end
  end
  client.wait(5)
  part(1, 8)
  identify(2)
  identify(1)
  part(2, 8)
  part(1, 16)
end

-- Formatting a 3.5 inch disk: one with data on it, and one that was never formatted.
function runs.format35()
  local function range(at, count) return string.pack(">BBI2I4I8", 0x50, 0, 512, count, at) end
  local f = assert(io.open(DISKS .. "/one.po", "wb"))
  for _ = 1, 3200 do f:write(random_sector()) end
  f:close()
  check(not machine.sony[1]:load(DISKS .. "/one.po"), "S5D1 has a disk")
  connect()
  local function format(what)
    local start = now()
    local f = expect("DRIVE_COMMAND 3, " .. what, "OK", TYPE.DRIVE_COMMAND, "\x50\0" .. string.pack(">I2I2I2", 900, 1, 0) .. "\3\0\0\0",
                     { timeout = 900 })
    check(f.payload == "\0\0\0\0", "the response is %s, after %.1f s", hex(f.payload), now() - start)
    local wrong, nonzero = 0, 0
    for at = 0, 1599, 8 do
      f = client.request(TYPE.READ, range(at, 8))
      if f.status ~= 0 then wrong = wrong + 1 elseif f.payload ~= ("\0"):rep(4096) then nonzero = nonzero + 1 end
    end
    check(wrong == 0, "every block can be read, %d of 200 READs wrong, and %d with something but 0", wrong, nonzero)
    local data = random_sector() .. random_sector()
    expect("WRITE of block 1599", "OK", TYPE.WRITE, range(1599, 1) .. data)
    f = expect("READ of it", "OK", TYPE.READ, range(1599, 1))
    check(f.payload == data, "it is what was written")
  end
  format("a disk with data on it")
  f = client.request(TYPE.DRIVE_COMMAND, "\x50\0" .. string.pack(">I2I2I2", 300, 1, 0) .. "\4\0\0\0")
  check(f.status == STATUS.BAD_REQUEST, "another command is refused")
  f = client.request(TYPE.DRIVE_COMMAND, "\x60\0" .. string.pack(">I2I2I2", 300, 1, 0) .. "\3\0\0\0")
  check(f.status == STATUS.UNSUPPORTED, "a Disk II refuses it")
  machine.sony[1]:unload()
  check(not machine.sony[1]:load(DISKS .. "/blank.woz"), "S5D1 has a disk that was never formatted")
  client.wait(2)
  f = expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\x50\0\0\0", { timeout = 30 })
  check(#f.payload > 16 and f.payload:byte(2) & 2 ~= 0 and string.unpack(">I4", f.payload, 13) == 1600, "it is there, with FLAGS 0x%02X and %d blocks",
        f.payload:byte(2) or 0, #f.payload > 16 and string.unpack(">I4", f.payload, 13) or 0)
  f = client.request(TYPE.READ, range(0, 1), { timeout = 30 })
  check(f.status ~= 0 and f.status ~= -1, "a disk that was never formatted can't be read, 0x%02X, %.1f s", f.status, f.time)
  format("a disk that was never formatted")
end

-- Apple's own ROM starts from a 3.5 inch disk after suspend mode.  There is no Disk II.
function runs.suspend35()
  local code = "\x01\xA2\x06\xBD\x0E\x08\x9D\x80\x04\xCA\x10\xF7\x30\xFE" .. "\xD3\xD4\xC1\xD2\xD4\xC5\xC4"
  local f = assert(io.open(DISKS .. "/start.po", "wb"))
  f:write(code .. ("\0"):rep(1600 * 512 - #code))
  f:close()
  check(not machine.sony[1]:load(DISKS .. "/start.po"), "S5D1 has a disk")
  connect()
  f = expect("READ of S5D1", "OK", TYPE.READ, string.pack(">BBI2I4I8", 0x50, 0, 512, 1, 0))
  check(f.payload:sub(1, #code) == code, "it is the disk that starts")
  f = assert(io.open(env("A2_OWN_ROM"), "rb"))
  local apple = f:read("a")
  f:close()
  expect("SUSPEND", "OK", TYPE.SUSPEND, client.suspend { mode = 1, slot = 0, offset = AT, resume = "RESUME!!",
         reboot = "REBOOT!!", restore = apple:sub(AT + 1, AT + 8) }, { timeout = 1 })
  wait_screen("Suspended")
  client.wait(1)
  device.program(apple, 1)
  client.wait(2)
  device.poke(AT, "REBOOT!!")
  -- The ROM of a II+ and of the first IIe doesn't start from this card.  Without a disk it starts BASIC.
  if env("A2_MACHINE") == "apple2e" then
    client.wait(3)
    manager.machine.natkeyboard:post("PR#5\n")
  end
  wait_screen("STARTED", 30, apple_row)
end

function runs.suspend()
  local disk = random_disk()
  -- A disk that starts: Apple's ROM loads track 0 sector 0 to $0800 and jumps to $0801.  This puts STARTED on
  -- the screen's second row.  Apple's ROM uses the first, and on_screen doesn't look there.
  local code = "\x01\xA2\x06\xBD\x0E\x08\x9D\x80\x04\xCA\x10\xF7\x30\xFE" .. "\xD3\xD4\xC1\xD2\xD4\xC5\xC4"
  disk[0][0] = code .. disk[0][0]:sub(#code + 1)
  insert(1, "one.dsk", disk)
  connect()
  local own = device.read(AT, 8)
  check(own:sub(1, 4) == "ORDM", "the mark for or-dm reboot is there")
  local function suspend(mode, restore)
    expect("SUSPEND with CMD_RESP " .. mode, "OK", TYPE.SUSPEND, client.suspend {
      mode = mode, slot = 0, offset = AT, resume = "RESUME!!", reboot = "REBOOT!!", restore = restore or own },
      { timeout = 1 })
    wait_screen("Suspended")
    client.wait(1)
  end
  local function resumed(what, sessions)
    local limit = now() + 20
    while device.stats.sessions == sessions and now() < limit do coroutine.yield() end
    check(device.stats.sessions == sessions + 1, "it starts again after %s", what)
    wait_screen("Not connected", 10)
    hello()
    local f = read(0x60, 3, 0, 16)
    check(f.payload == sectors(disk, 3, 0, 16), "it reads the disk")
    check(device.read(AT, 8) == own, "RESTORE is at the instruction location")
  end
  expect("RESUME", "NOT_SUSPENDED", TYPE.RESUME)
  for _, what in ipairs { "RESUME", "REBOOT" } do
    read(0x60, 1, 0, 1)                 -- so the motor is on
    suspend(0)
    expect("READ", "NO_SESSION", TYPE.READ, client.range(0x60, { track = 1, sector = 0, count = 1 }))
    local sessions = device.stats.sessions
    expect(what, "OK", TYPE[what])
    resumed(what, sessions)
  end
  for mode = 1, 2 do
    suspend(mode)
    check(not device.in_session(), "command-response mode has ended")
    device.strays(AT, 8)
    device.program(nil, 1)
    client.wait(2)
    local n = device.strays()
    check(n == 0, "%d reads of the image but for the instruction location", n)
    local sessions = device.stats.sessions
    device.poke(AT, "RESUME!!")
    resumed("the resume instruction", sessions)
  end

  -- Apple's own ROM, if there is one to try
  if not env("A2_OWN_ROM") then return end
  local f = assert(io.open(env("A2_OWN_ROM"), "rb"))
  local apple = f:read("a")
  f:close()
  read(0x60, 20, 0, 1)
  suspend(1, apple:sub(AT + 1, AT + 8))
  device.program(apple, 1)
  client.wait(2)
  local sessions = device.stats.sessions
  device.poke(AT, "RESUME!!")
  client.wait(2)
  check(device.stats.sessions == sessions and device.read(AT, 8) == "RESUME!!", "it doesn't resume with another image")
  device.poke(AT, "REBOOT!!")
  wait_screen("STARTED", 15, apple_row)
  check(device.read(AT, 8) == apple:sub(AT + 1, AT + 8), "RESTORE is at the instruction location")
end

-- Starting without everything it requires
local function stops(text)
  local limit = began + (II and 60 or 30)
  local row_of = text == "Incompatible One ROM firmware" and screen_row or EARLY
  if row_of == apple_row then text = text:upper() end
  while not on_screen(text, row_of) and now() < limit do coroutine.yield() end
  check(on_screen(text, row_of), "\"%s\" is on the screen after %.2f s", text, now() - began)
  client.wait(0.2)
  snapshot(RUN)
end
function runs.no_image2() device.flash[2] = nil stops("Second Disk Manager ROM image not found") end
function runs.other_image2()                    -- from another version
  local i = device.flash[2]
  local at = HEADER + 8
  device.flash[2] = i:sub(1, at) .. string.char(i:byte(at + 1) ~ 1) .. i:sub(at + 2)
  stops(II and "Disk Manager 2/8: wrong version" or "Second Disk Manager ROM image not found")
end
function runs.damaged_image2()
  local i, at = device.flash[2], II and 0x0200 or 0x0400      -- in what is loaded
  device.flash[2] = i:sub(1, at) .. string.char(i:byte(at + 1) ~ 1) .. i:sub(at + 2)
  stops("Second Disk Manager ROM image not found")
end
function runs.no_one_rom() device.deaf = true stops("One ROM not found") end
function runs.incompatible() device.version = { 0, 2, 0 } stops("Incompatible One ROM firmware") end

-- ---------------------------------------------------------------------------

client.thread = coroutine.create(function () runs[RUN]() end)
print("START " .. RUN)
io.stdout:flush()

a2_frame = emu.add_machine_frame_notifier(function ()
  client.step()
  if client.finished then
    if client.failed then failures = failures + 1 end
    if machine.second_half then
      local n = machine.second_half()
      check(n == 0, "%d reads of the second half of the 32KB socket", n)
    end
    print(string.format("%s %s, %d checks, %d failures", failures == 0 and "PASS" or "FAIL", RUN, checks, failures))
    io.stdout:flush()
    a2_frame = nil
    manager.machine:exit()
  end
end)
