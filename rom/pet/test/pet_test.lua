-- pet_test.lua — runs a client against the PET disk manager in MAME, through a fake One
-- ROM in one of its option ROM sockets
--
-- run.sh sets the environment.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

-- MAME runs this again when the machine is reset, which nothing here does.
if _G.PET_RUNNING then
  print("FAIL the machine was reset")
  manager.machine:exit()
  return
end
_G.PET_RUNNING = true

local RUN    = os.getenv("PET_RUN")
local SOCKET = tonumber(os.getenv("PET_SOCKET"))        -- the address
local DISK   = os.getenv("PET_DISK")                    -- a disk in drive 8, or ""
local DRIVE  = os.getenv("PET_DRIVE")                   -- MAME's name for it
math.randomseed(1)

local cpu
for tag, d in pairs(manager.machine.devices) do
  if tag:match("^:[^:]+$") and d.shortname == "m6502" then cpu = d end
end
local mem = cpu.spaces["program"]
local function now() return manager.machine.time:as_double() end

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
local device = assert(loadfile(os.getenv("PET_ONE_ROM")))(mem, {
  base = SOCKET, size = 0x1000,
  sent = function (b) client.byte(b) end,           -- runs.link has its own
  flash = { os.getenv("PET_IMAGE1"), os.getenv("PET_IMAGE2"), os.getenv("PET_IMAGE3"), os.getenv("PET_IMAGE4") },
})
-- What PET_SLOTS puts in the flash slots.  See run.sh.
local images, slots = device.flash, {}
for what in os.getenv("PET_SLOTS"):gmatch("%S+") do
  local n = tonumber(what:match("%d"))
  local s = n and images[n] or what == "o" and ("\234"):rep(0x1000) or ""
  if what:sub(1, 1) == "w" then s = s:sub(1, 11) .. "\1\2\3\4" .. s:sub(16) end   -- the build
  slots[#slots + 1] = s
  if what == "1" then device.served, device.booted = #slots - 1, #slots - 1 end
end
device.flash = slots
device.program(images[1], 0)
client = assert(loadfile(os.getenv("PET_CLIENT")))({
  write = device.receive, now = now, check = check,
})
local TYPE, STATUS, request = client.TYPE, client.STATUS, client.request
local wait, range = client.wait, client.range

-- The disk, as 256 byte strings by track and sector.
local function sectors_in(t)
  return t < 18 and 21 or t < 25 and (DRIVE == "c2040" and 20 or 19) or t < 31 and 18 or 17
end
local function load_disk(name)
  local d, f = {}, assert(io.open(name, "rb"))
  for t = 1, 35 do
    d[t] = {}
    for s = 0, sectors_in(t) - 1 do d[t][s] = f:read(256) end
  end
  f:close()
  return d
end
local disk = DISK ~= "" and load_disk(DISK) or {}
local function track(t) return table.concat(disk[t], "", 0, sectors_in(t) - 1) end

-- dm_link, by its address in ld65's labels.
local LABELS = {}
for l in io.lines(os.getenv("PET_LABELS")) do
  local at, name = l:match("^al (%x+) %.(.+)$")
  if at then LABELS[name] = tonumber(at, 16) end
end
local LINK = { [0] = "opening", "no device", "incompatible", "closed", "open", "suspended", "no image 2" }
local function link() return mem:read_u8(LABELS.dm_link) end
local function wait_link(want, seconds)
  local til = now() + seconds
  while link() ~= want and now() < til do coroutine.yield() end
  return link() == want
end

local function expect(what, status, type, payload, opt)
  local f = request(type, payload, opt)
  check(f.status == status, "%s: %s%s", what, client.status_name(f.status),
        f.status == status and "" or ", not " .. client.status_name(status))
  return f
end

-- The first rows of the screen as text.
local function screen(rows)
  for r = 0, rows - 1 do
    local s = {}
    for i = 0, 39 do
      local v = mem:read_u8(0x8000 + r * 40 + i) & 0x7F
      s[#s + 1] = v < 32 and string.char(v + 64) or v < 96 and string.char(v) or "?"
    end
    note("%2d |%s", r, (table.concat(s):gsub("%s+$", "")))
  end
end

-- Copies the screen to a file.
local function save_screen(name)
  local columns = manager.machine.system.name:find("80") and 80 or 40
  local f = assert(io.open(os.getenv("PET_WORK") .. "/" .. name .. ".screen", "wb"))
  for i = 0, columns * 25 - 1 do f:write(string.char(mem:read_u8(0x8000 + i))) end
  f:close()
end

-- When each LOAD_SLOT is sent, so the time between two is the time one image takes.
local loads = {}
device.fault = function (g, c, a) if g == 2 and c == 2 then loads[#loads + 1] = { now(), a[2] } end end

-- MAME starts a 2031's head half a track from where the drive has it, until the head has been
-- to track 1.  This has the drive's job queue move it there once the drive has started.
local cpu_2031
if DRIVE == "c2031" then
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") and d.shortname == "m6502" then cpu_2031 = d end
  end
end
local function place_head()
  if not cpu_2031 or os.getenv("PET_RUN") == "lost" then return end
  while now() < 2.5 do coroutine.yield() end
  cpu_2031.spaces["program"]:write_u8(0, 0xC0)
  wait(1.5)
end

-- Types SYS and waits for the disk manager.
local function start(want)
  if SOCKET ~= 0xF000 then wait(3) end           -- BASIC's own start
  mem:write_u8(LABELS.dm_link, 0xFF)
  local at = now()
  local line = string.format("SYS%d\r", SOCKET)          -- in BASIC 2's and 4's keyboard buffer
  if SOCKET ~= 0xF000 then
    for i = 1, #line do mem:write_u8(0x026E + i, line:byte(i)) end
    mem:write_u8(0x9E, #line)
  end
  check(wait_link(want or 3, 15), "%s starts it: %s", SOCKET == 0xF000 and "power" or "SYS" .. SOCKET, LINK[link()] or "?")
  if link() ~= (want or 3) then
    screen(25)
    note("PC $%04X", cpu.state["PC"].value)
  end
  note("%.1f s after that, %d RBCP commands", now() - at, device.stats.commands)
  for i, l in ipairs(loads) do
    note("flash slot %d loaded at %.2f s%s", l[2], l[1] - at, loads[i + 1] and string.format(", %.2f s until the next", loads[i + 1][1] - l[1]) or "")
  end
  note("the state at %.2f s", now() - at)
  place_head()
end

local function connect()
  local f = expect("HELLO", STATUS.OK, TYPE.HELLO, "\1\0\0\0")
  check(f.payload:sub(5, 20) == "PET             ", "the machine is %q", f.payload:sub(5, 20))
  f = expect("GET_CAPABILITIES", STATUS.OK, TYPE.GET_CAPS)
  local count, data = string.unpack(">I4I4", f.payload, 49)
  note("MAX_COUNT %d, MAX_DATA %d", count, data)
  return data
end

local runs, PATTERNS = {}, false

-- The session, without a drive.
function runs.session()
  start()
  -- The PET's own ROMs, after the socket and around the I/O.
  local reads = 0
  pet_rom_taps = {}
  local others = SOCKET == 0xF000 and { { 0x9000, 0xE7FF } } or { { SOCKET + 0x1000, 0xE7FF }, { 0xF000, 0xFFFF } }
  for i, r in ipairs(others) do
    pet_rom_taps[i] = mem:install_read_tap(r[1], r[2], "own", function () reads = reads + 1 end)
  end
  connect()
  local commands, resets, failed = device.stats.commands, device.stats.resets, 0
  for i = 1, 500 do
    local f = request(TYPE.NOP)
    if f.status ~= 0 then check(false, "NOP %d: %s", i, client.status_name(f.status)) failed = i break end
  end
  check(failed == 0 and device.stats.resets == resets, "500 NOPs, %d RBCP commands and %d resets, and %d resets before them",
    device.stats.commands - commands, device.stats.resets - resets, resets)
  local f = expect("LIST_DRIVES", STATUS.OK, TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 30 })
  check(#f.payload == 0, "it has no drives")
  expect("BYE", STATUS.OK, TYPE.BYE, "\1\0\0\0" .. (" "):rep(40))
  check(reads == 0, "it never reads the PET's own ROMs: %d reads", reads)
end

-- A PET with too little RAM.
function runs.ram()
  wait(3)
  local s = {}
  for i = 0, 39 do
    local v = mem:read_u8(0x8000 + 12 * 40 + i)
    s[#s + 1] = v < 27 and string.char(v + 64) or string.char(v & 0x7F)
  end
  local text = table.concat(s)
  check(text:find("^ +16 KB OF RAM REQUIRED +$"), "%q", text)
  save_screen("ram")
end

-- Slots that aren't as they should be.  PET_SLOTS says how.
function runs.slots()
  local have = " " .. os.getenv("PET_SLOTS") .. " "
  local good = have:find(" 2 ") and have:find(" 3 ") and have:find(" 4 ")
  start(good and 3 or 6)
  wait(1)
  local s = {}
  for i = 0, 39 do
    local v = mem:read_u8(0x8000 + 21 * 40 + i)
    s[#s + 1] = v < 27 and string.char(v + 96) or string.char(v & 0x7F)
  end
  note("%q", (table.concat(s):gsub(" +$", "")))
  save_screen("slots")
  if good then connect() end
end

-- Presses Space, which selects the next screen.
local function press()
  local space = {}
  for _, port in pairs(manager.machine.ioport.ports) do
    for name, field in pairs(port.fields) do if name:lower() == "space" then space[#space + 1] = field end end
  end
  check(#space > 0, "the keyboard has Space")
  for _, f in ipairs(space) do f:set_value(1) end
  wait(0.3)
  for _, f in ipairs(space) do f:set_value(0) end
  wait(0.3)
end

-- Each screen, copied to a file.
function runs.screens()
  local function keep(name)
    wait(1)
    save_screen(name)
    if os.getenv("PET_VIDEO") == "soft" then
      for _, s in pairs(manager.machine.screens) do s:snapshot(name .. ".png") end
    end
    note("%s", name)
  end
  start()
  keep("home-closed")
  connect()
  keep("home")
  press()
  keep("drives")
  request(TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 30 })
  for t = 1, 3 do
    for s = 0, 20 do request(TYPE.READ, range(8, { track = t, sector = s, count = 1 })) end
  end
  keep("drives-read")
  press()
  keep("about")
  press()
  keep("home-again")
end

-- The drive's processor and its ports, for a drive that stops.
local function drive_state(what)
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") and d.shortname == "m6502" then
      local m = d.spaces["program"]
      note("%s: drive PC $%04X, VIA $%02X $%02X, DDR $%02X $%02X, PET VIA $%02X", what, d.state["PC"].value,
           m:read_u8(0x1800), m:read_u8(0x180F), m:read_u8(0x1802), m:read_u8(0x1803), mem:read_u8(0xE840))
    end
  end
end

-- Commands on a drive one at a time, with the drive's state after each.
function runs.debug()
  start()
  connect()
  drive_state("start")
  request(TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 30 })
  drive_state("LIST_DRIVES")
  for _, c in ipairs { "I0", "I0" } do
    local f = request(TYPE.DRIVE_COMMAND, client.drive_command(8, c, 3), { timeout = 8 })
    note("%s: %s %q", c, client.status_name(f.status), client.reply(f))
    drive_state(c)
  end
end

-- The byte that stops a 2031 or a 4040 driving its head against its stop, while the disk
-- manager uses the drive and after it suspends.
local STOP = { c2031 = { 0x6A, 0xCF, 0x05 }, c4040 = { 0x435C, 0x94, 0x0A } }
local function check_stop()
  local dos, s = nil, STOP[DRIVE]
  if not s then return end
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") and d.shortname == "m6502" then dos = d.spaces["program"] end
  end
  check(dos:read_u8(s[1]) == s[2], "the drive's byte is $%02X, and has to be $%02X", dos:read_u8(s[1]), s[2])
  expect("SUSPEND", STATUS.OK, TYPE.SUSPEND, client.suspend { mode = 1, offset = 0x308, resume = "RESUME!!",
         reboot = "REBOOT!!", restore = images[1]:sub(0x309, 0x310) }, { timeout = 30 })
  wait(1)
  check(dos:read_u8(s[1]) == s[3], "after SUSPEND it is $%02X, and has to be $%02X", dos:read_u8(s[1]), s[3])
end

-- Every request on a drive, through the ROM.
function runs.drive()
  start()
  local most = connect() // 256
  local f = expect("LIST_DRIVES", STATUS.OK, TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 30 })
  check(#f.payload == 72 and f.payload:byte(3) == 8, "it has drive 8 only")
  f = expect("IDENTIFY", STATUS.OK, TYPE.IDENTIFY, "\8\0\0\0")
  note("MODEL %q", f.payload:sub(21, 60))
  f = expect("DRIVE_COMMAND I0", STATUS.OK, TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
  note("reply %q", client.reply(f))

  -- Whole tracks, or as much of one as a request allows.
  local function each(t, act)
    local n = sectors_in(t)
    for s = 0, n - 1, most do act(s, math.min(most, n - s)) end
  end
  for _, t in ipairs { 1, 18, 25, 35 } do
    local got, took = {}, 0
    each(t, function (s, n)
      local r = request(TYPE.READ, range(8, { track = t, sector = s, count = n }))
      got[#got + 1], took = r.payload, took + r.time
    end)
    check(table.concat(got) == track(t), "READ track %d, %.0f ms a sector", t, took * 1000 / sectors_in(t))
  end
  local new = {}
  for s = 0, 20 do
    local b = {}
    for i = 1, 256 do b[i] = string.char(math.random(0, 255)) end
    new[s] = table.concat(b)
  end
  local took, ok = 0, true
  each(5, function (s, n)
    local r = request(TYPE.WRITE, range(8, { track = 5, sector = s, count = n })
                      .. table.concat(new, "", s, s + n - 1))
    ok, took = ok and r.status == 0, took + r.time
  end)
  check(ok, "WRITE track 5, %.0f ms a sector", took * 1000 / 21)
  local got = {}
  each(5, function (s, n)
    got[#got + 1] = request(TYPE.READ, range(8, { track = 5, sector = s, count = n })).payload
  end)
  check(table.concat(got) == table.concat(new, "", 0, 20), "it reads back")

if PATTERNS then
  local r = { track = 6, sector = 0, count = 21 }
  f = expect("WRITE_TEST_PATTERN", STATUS.OK, TYPE.WRITE_TEST, client.test_request(8, r, 0x12345678, 0x5A5A5A5A))
  note("%.0f ms a sector", f.time * 1000 / 21)
  f = expect("VERIFY_TEST_PATTERN", STATUS.OK, TYPE.VERIFY_TEST, client.test_request(8, r, 0x12345678, 0x5A5A5A5A))
  check(f.status == 0 and f.payload:sub(5) == ("\0"):rep(8), "every sector is the pattern, %.0f ms a sector", f.time * 1000 / 21)
  f = request(TYPE.READ, range(8, { track = 6, sector = 3, count = 1 }))
  check(f.payload == client.pattern(0x12345678, 0x5A5A5A5A), "a sector read back is the pattern")
end

  f = expect("READ track 36", STATUS.DRIVE_ERROR, TYPE.READ, range(8, { track = 36, sector = 0, count = 1 }))
  note("%q", client.failure(f).message)
  f = expect("READ sector 21", STATUS.DRIVE_ERROR, TYPE.READ, range(8, { track = 1, sector = 21, count = 1 }))
  note("%q", client.failure(f).message)
  f = expect("READ drive number 1", STATUS.DRIVE_ERROR, TYPE.READ,
             range(8, { track = 1, sector = 0, count = 1, number = 1 }))
  note("%q", client.failure(f).message)
  expect("READ drive number 2", STATUS.OUT_OF_RANGE, TYPE.READ,
         range(8, { track = 1, sector = 0, count = 1, number = 2 }))
  f = request(TYPE.READ, range(8, { track = 2, sector = 0, count = 1 }))
  check(f.payload == disk[2][0], "READ works after the errors")
  check_stop()
end

-- How often each head in a 2040 or 4040 is driven against its stop.  The head moves for each
-- step of its motor, whose phase is two bits of port B on the controller's VIA.  MAME starts it
-- at track 1, and a step outwards from there is against the stop.  Steps less than 0.7 s apart
-- are one knock.
-- An 8050, an 8250 and an SFD-1001 have the phases in another order, and MAME moves a head only
-- while its motor is on.  That is with the controller ROMs for MPI and Tandon drives, which move
-- a phase for each track.
-- A 2031 has a 1541's head, which head.lua counts.
local heads = {}
local function watch_heads()
  if DRIVE == "c2031" then
    heads[0] = assert(loadfile((os.getenv("PET_CLIENT"):gsub("client%.lua$", "head.lua"))))(cpu_2031)
    heads[0].steps = 0
    heads[1] = { knocks = 0, steps = 0 }
    return
  end
  local controller
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") and d.shortname == "m6504" then controller = d end
  end
  local big = DRIVE == "c8050" or DRIVE == "c8250" or DRIVE == "sfd1001"
  local order = big and { [0] = 0, 1, 3, 2 } or { [0] = 0, 1, 2, 3 }
  for n = 0, 1 do heads[n] = { knocks = 0, steps = 0, at = 0, furthest = 0, last = -1, phase = big and 0 or nil } end
  pet_heads = controller.spaces["program"]:install_write_tap(0x40, 0x40, "heads", function (_, data)
    for n, h in pairs(heads) do
      local phase = order[data >> (n == 0 and 2 or 0) & 3]
      if big and data >> (n == 0 and 5 or 4) & 1 == 1 then phase = h.phase end      -- its motor is off
      local step = h.phase and (phase - h.phase) & 3 or 0
      h.phase = phase
      if step ~= 0 then h.steps = h.steps + 1 end
      if step == 1 then
        h.at = h.at + 1
        h.furthest = math.max(h.furthest, h.at)
      elseif step == 3 and h.at > 0 then
        h.at = h.at - 1
      elseif step == 3 then
        if h.last < 0 or now() - h.last > 0.7 then h.knocks = h.knocks + 1 end
        h.last = now()
      end
    end
  end)
end

-- Where MAME has each head: the track from 0, and quarters of one.
local function head_position()
  local t = {}
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") then
      local cyl, sub
      for name, item in pairs(d.items) do
        if name:match("m_cyl$") then cyl = emu.item(item):read(0) end
        if name:match("m_subcyl$") then sub = emu.item(item):read(0) end
      end
      if cyl then t[#t + 1] = string.format("%d and %s", cyl, tostring(sub)) end
    end
  end
  return table.concat(t, ", ")
end

-- Runs a job, and checks how often it drives a head against its stop.
local function job(what, most, act)
  local before, steps, at = { heads[0].knocks, heads[1].knocks }, heads[0].steps + heads[1].steps, now()
  act()
  wait(0.8)
  local a, b = heads[0].knocks - before[1], heads[1].knocks - before[2]
  check(a <= most and b <= most, "%s: %d and %d against the stop, %d steps, %.1f s", what, a, b,
        heads[0].steps + heads[1].steps - steps, now() - at - 0.8)
end

local function command(text, timeout)
  local f = request(TYPE.DRIVE_COMMAND, client.drive_command(8, text, timeout or 30))
  local function shown(t) return (t:gsub("\r", ""):gsub("[^ -~]", function (c) return string.format("<%02X>", c:byte()) end)) end
  note("%s: %s %q, %.1f s", shown(text), client.status_name(f.status), shown(client.reply(f)), f.time)
  return client.reply(f)
end

-- Where a sector is wrong.
local function differ(what, got, want)
  local first, last, n = nil, 0, 0
  for i = 1, 256 do
    if got:byte(i) ~= want:byte(i) then first, last, n = first or i, i, n + 1 end
  end
  note("%s: %d bytes differ, from %d to %d, %s for %s", what, n, first - 1, last - 1,
       got:sub(first, first + 7):gsub(".", function (c) return string.format("%02X", c:byte()) end),
       want:sub(first, first + 7):gsub(".", function (c) return string.format("%02X", c:byte()) end))
end

-- Reads tracks of one of the two drives.  Returns how many sectors are wrong, how many requests
-- failed and the last error.
local function read_tracks(number, from, to, want)
  local most, wrong, failed, message = client.most, 0, 0, ""
  for t = from, to do
    for s = 0, sectors_in(t) - 1, most do
      local n = math.min(most, sectors_in(t) - s)
      local f = request(TYPE.READ, range(8, { track = t, sector = s, count = n, number = number }), { timeout = 60 })
      if f.status ~= 0 then failed, message = failed + 1, client.failure(f).message end
      for i = 0, n - 1 do
        local got = f.payload:sub(i * 256 + 1, i * 256 + 256)
        if want and got ~= want[t][s + i] then
          wrong = wrong + 1
          if #got == 256 then differ(string.format("%d:%d %d", number, t, s + i), got, want[t][s + i]) end
        end
      end
    end
  end
  return wrong, failed, message
end

-- The start of every run with a unit that has two drives.
local function start_unit()
  watch_heads()
  local two = DRIVE ~= "c2031" and load_disk(os.getenv("PET_DISK2"))
  start()
  client.most = connect() // 256
  note("the head is at %s", head_position())
  job("LIST_DRIVES", 0, function ()
    local f = expect("LIST_DRIVES", STATUS.OK, TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 30 })
    check(#f.payload == 72 and f.payload:byte(3) == 8, "it has drive 8 only")
  end)
  job("IDENTIFY", 0, function ()
    local f = expect("IDENTIFY", STATUS.OK, TYPE.IDENTIFY, "\8\0\0\0")
    local model = f.payload:sub(21, 60):gsub(" +$", "")
    check(model == ({ c2031 = "CBM DOS V2.6 2031", c2040 = "CBM DOS V1 2040", c4040 = "CBM DOS V2 4040" })[DRIVE],
          "it is %q", model)
    check(f.payload:byte(8) == (two and 2 or 0) and f.payload:byte(2) == 1, "it has %d drives, and FLAGS is %d", f.payload:byte(8), f.payload:byte(2))
  end)
  return two
end

-- A unit with two drives: a 2040 or a 4040, with its own disk controller.
function runs.unit()
  local two = start_unit()
  for n = 0, 1 do
    job("I" .. n, 0, function () check(command("I" .. n):find("^00, OK"), "it worked") end)
  end
  for n = 0, 1 do
    job("READ tracks 1, 2, 17 to 19 and 35 of 8:" .. n, 0, function ()
      local wrong, failed, message = 0, 0, ""
      for _, r in ipairs { { 1, 2 }, { 17, 19 }, { 35, 35 } } do
        local w, f, m = read_tracks(n, r[1], r[2], n == 0 and disk or two)
        wrong, failed, message = wrong + w, failed + f, message .. m
      end
      check(wrong == 0 and failed == 0, "%d sectors are wrong, and %d requests failed %q", wrong, failed, message)
    end)
  end
if PATTERNS then
  job("COPY_TRACK track 3 of 8:0 to 8:1", 0, function ()
    local f = expect("COPY_TRACK", STATUS.OK, TYPE.COPY_TRACK,
                     range(8, { track = 3, sector = 0, count = 21, option = 8 }) .. client.address(3, 0, 0, 1), { timeout = 60 })
    two[3] = disk[3]
    local wrong, failed = read_tracks(1, 3, 3, two)
    check(wrong == 0 and failed == 0, "it reads back: %d are wrong, and %d requests failed", wrong, failed)
  end)
  job("WRITE_TEST_PATTERN and VERIFY_TEST_PATTERN on 8:1", 0, function ()
    local r = { track = 6, sector = 0, count = 21, number = 1 }
    local f = expect("WRITE_TEST_PATTERN", STATUS.OK, TYPE.WRITE_TEST, client.test_request(8, r, 0x12345678, 0x5A5A5A5A), { timeout = 60 })
    f = expect("VERIFY_TEST_PATTERN", STATUS.OK, TYPE.VERIFY_TEST, client.test_request(8, r, 0x12345678, 0x5A5A5A5A), { timeout = 60 })
    check(f.payload:sub(5) == ("\0"):rep(#f.payload - 4), "every sector is the pattern")
  end)
end
  for _, a in ipairs { { 0, 0 }, { 36, 0 }, { 1, 21 }, { 18, 20 }, { 255, 255 } } do
    job(string.format("READ track %d sector %d", a[1], a[2]), 0, function ()
      local f = request(TYPE.READ, range(8, { track = a[1], sector = a[2], count = 1 }), { timeout = 60 })
      check(client.failure(f).message:find("^66"), "%s %q", client.status_name(f.status), client.failure(f).message)
    end)
  end
  local wrong, failed, message = read_tracks(0, 2, 2, disk)
  check(wrong == 0 and failed == 0, "READ works after the errors: %d wrong, %d failed %q", wrong, failed, message)
end

-- The requests for modules without a module, and WRITE_SET, on drive 8.
function runs.modules()
  start_unit()
  local f = expect("MODULE_INFO", STATUS.OK, 0x15, "")
  local groups, glen, areas, alen = f.payload:byte(9, 12)
  check(#f.payload == (12 + groups * glen + areas * alen + 3) // 4 * 4, "%d bytes, %d groups, %d areas", #f.payload, groups, areas)
  local slot = f.payload:byte(5)
  check(slot >= 2 and f.payload:byte(8) == 8, "the first free slot is %d, and there are %d places", slot, f.payload:byte(8))
  for i = 0, areas - 1 do
    local kind, _, at, size = string.unpack(">BBI2I2", f.payload, 13 + groups * glen + i * alen)
    note("area %02X $%04X %d", kind, at, size)
  end
  f = expect("MODULE_LIST", STATUS.OK, 0x14, "\0\0\0\0")
  check(f.payload == ("\0"):rep(8) .. "\44\0\0\0", "no modules: %d bytes", #f.payload)
  for s = 0, slot - 1 do
    expect("MODULE_WRITE to slot " .. s .. ", which is the ROM's", STATUS.BAD_REQUEST, 0x12, string.char(s, 4, 255, 0, 0, 0, 0, 0) .. ("x"):rep(256))
  end
  expect("MODULE_START of another build", STATUS.UNSUPPORTED, 0x13, ("\0"):rep(56))
  if DRIVE == "c2040" then                      -- a module has DOS 1's sectors and commands
    expect("I0", STATUS.UNSUPPORTED, TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
    expect("READ", STATUS.UNSUPPORTED, TYPE.READ, range(8, { track = 9, sector = 2, count = 1 }))
    expect("WRITE", STATUS.UNSUPPORTED, TYPE.WRITE, range(8, { track = 9, sector = 2, count = 1 }) .. ("a"):rep(256))
    return
  end
  check(command("I0"):find("^00, OK"), "I0 worked")
  f = expect("READ with TRIES 1", STATUS.OK, TYPE.READ, range(8, { track = 9, sector = 2, count = 1, option = 1 }))
  check(f.payload == disk[9][2], "it matches the disk")
  if client.most < 4 then return end
  local a, b = ("a"):rep(256), ("b"):rep(256)
  expect("WRITE_SET of sectors 4 and 11", STATUS.OK, 0x16, range(8, { track = 9, sector = 3, count = 9 }) .. a .. b .. "\2\1\0\0")
  f = expect("READ it back", STATUS.OK, TYPE.READ, range(8, { track = 9, sector = 3, count = 9 }))
  disk[9][4], disk[9][11] = a, b
  check(f.payload == table.concat(disk[9], "", 3, 11), "the two sectors are written, and no other")
end

-- A disk with bad sectors in 8:0 and an unformatted one in 8:1.  A 2031 has one after the other.
function runs.bad()
  local disks = {}
  for tag, d in pairs(manager.machine.images) do
    if d.brief_instance_name:find("^flop") then disks[d.brief_instance_name] = d end
  end
  disks.flop1 = disks.flop1 or disks.flop               -- a 2031 has one
  disks.flop1:load(os.getenv("PET_WORK") .. "/bad.g64")
  if disks.flop2 then disks.flop2:create(os.getenv("PET_WORK") .. "/blank.mfi") end
  start_unit()
  job("I0", 0, function () command("I0") end)
  note("the head is at %s", head_position())
  job("READ tracks 4 to 6 of 8:0, with 4 bad sectors", 0, function ()
    local wrong, failed, message = read_tracks(0, 4, 6, disk)
    check(failed > 0, "%d requests failed %q", failed, message)
  end)
if PATTERNS then
  job("VERIFY_TEST_PATTERN of track 5, with 3 bad sectors", 0, function ()
    local f = request(TYPE.VERIFY_TEST, client.test_request(8, { track = 5, sector = 0, count = 21 }, 1, 0), { timeout = 100 })
    local bad = 0
    for i = 0, 20 do if f.status == 0 and client.bit(f.payload:sub(5), i) then bad = bad + 1 end end
    check(bad == 3, "%s, and %d are unreadable", client.status_name(f.status), bad)
  end)
end
  local n = disks.flop2 and 1 or 0
  if n == 0 then disks.flop1:create(os.getenv("PET_WORK") .. "/blank.mfi") end
  -- A 2040 doesn't know where the head of 8:1 is yet, so this is how it is found.
  job("I" .. n .. ", unformatted", DRIVE == "c2040" and 1 or 0, function () command("I" .. n) end)
  job("READ sectors 0 to 5 of track 1 of 8:" .. n .. ", unformatted", 0, function ()
    for s = 0, 5 do
      local f = request(TYPE.READ, range(8, { track = 1, sector = s, count = 1, number = n }), { timeout = 60 })
      check(client.failure(f).message:find("^2[0-9],"), "%s %q, %.1f s", client.status_name(f.status),
            client.failure(f).message, f.time)
    end
  end)
  if n == 1 then
    job("READ track 4 of 8:0, after that", 0, function ()
      local wrong, failed, message = read_tracks(0, 4, 4, disk)
      check(wrong == 0 and failed == 0, "%d are wrong, and %d requests failed %q", wrong, failed, message)
    end)
  end
  check_stop()
end

-- Both kinds of format, of 8:1, and a full format of a disk that has never been formatted.
function runs.format()
  start_unit()
  local function full(id)
    job("N1 with an ID", 1, function () check(command("N1:FULL," .. id, 250):find("^00, OK"), "it worked") end)
    command("I1")
    -- DOS 1 writes only the headers, so it has error 22 for a sector that was never written.
    local first, last = 1, 35
    if DRIVE == "c2040" then
      first, last = 18, 18
      local _, failed, message = read_tracks(1, 5, 5)
      check(failed > 0 and message:find("^22,"), "a track with no data: %q", message)
    end
    job(string.format("READ tracks %d to %d of 8:1", first, last), 0, function ()
      local wrong, failed, message = read_tracks(1, first, last)
      check(failed == 0, "%d requests failed %q", failed, message)
    end)
  end
  job("N1 without an ID", DRIVE == "c2040" and 1 or 0, function ()
    check(command("N1:QUICK", 60):find("^00, OK"), "it worked")
  end)
  full("AB")
  for _, d in pairs(manager.machine.images) do
    if d.brief_instance_name == "flop2" then d:unload() d:create(os.getenv("PET_WORK") .. "/blank.mfi") end
  end
  full("CD")
end

-- TRIES in READ, on a 2040: each sector of a full disk and of one that was only formatted.
function runs.once()
  start_unit()
  local function each(number, want)
    local kinds, wrong, longest, start = {}, 0, 0, now()
    for t = 1, 35 do
      for s = 0, sectors_in(t) - 1 do
        local r = range(8, { track = t, sector = s, count = 1, number = number })
        local f = request(TYPE.READ, r:sub(1, 1) .. "\1" .. r:sub(3), { timeout = 60 })
        local message = f.status == 0 and "OK" or client.failure(f).message
        if f.status ~= 0 and not message:find(string.format(",READ ERROR,%02d,%02d", t, s), 1, true) then message = "other: " .. message end
        local kind = message:match("^%d+") or message
        kinds[kind] = (kinds[kind] or 0) + 1
        if want and f.payload:sub(1, 256) ~= want[t][s] then wrong = wrong + 1 end
        longest = math.max(longest, f.time)
      end
    end
    local list = {}
    for k, n in pairs(kinds) do list[#list + 1] = k .. " " .. n end
    table.sort(list)
    note("%s, %.0f s, %.2f s at most", table.concat(list, ", "), now() - start, longest)
    return kinds, wrong
  end
  command("I0")
  job("READ each sector of a full disk once", 0, function ()
    local kinds, wrong = each(0, disk)
    check(kinds.OK == 690 and wrong == 0, "all 690 are right")
  end)
  local r = range(8, { track = 4, sector = 0, count = 21 })
  for tries = 0, 1 do
    local f = request(TYPE.READ, r:sub(1, 1) .. string.char(tries) .. r:sub(3), { timeout = 60 })
    check(f.status == 0 and f.payload:sub(1, 21 * 256) == table.concat(disk[4], "", 0, 20), "a track with TRIES %d, %.1f s", tries, f.time)
  end
  check(command("N1:EMPTY,EM", 250):find("^00, OK"), "N1 worked")
  command("I1")
  job("READ each sector of an empty disk once", 0, function ()
    local kinds = each(1)
    check(kinds.OK == 20 and kinds["22"] == 670, "the directory's track is read and the rest have error 22")
  end)
  local f = request(TYPE.READ, range(8, { track = 5, sector = 5, count = 1, number = 1 }), { timeout = 60 })
  check(client.failure(f).message:find("^22,READ ERROR,05,05"), "with TRIES 0: %q, %.1f s", client.failure(f).message, f.time)
end

-- Two disks from a 2040, in a 4040: PET_OTHER is one that was only formatted and PET_OTHER2 a full one, with its
-- D67 in PET_OTHER3.  MAME writes to the first two, so they have to be copies.
function runs.other()
  start_unit()
  for _, d in pairs(manager.machine.images) do
    if d.brief_instance_name == "flop1" then d:unload() d:load(os.getenv("PET_OTHER")) end
    if d.brief_instance_name == "flop2" then d:unload() d:load(os.getenv("PET_OTHER2")) end
  end
  wait(1)
  local f, full = assert(io.open(os.getenv("PET_OTHER3"), "rb")), {}
  for t = 1, 35 do
    full[t] = {}
    for s = 0, (t < 18 and 21 or t < 25 and 20 or t < 31 and 18 or 17) - 1 do full[t][s] = f:read(256) end
  end
  f:close()
  for n = 0, 1 do
    job("a 2040's disk in 8:" .. n, 0, function ()
      command("I" .. n)
      local kinds, wrong, start = {}, 0, now()
      for t = 1, 35 do
        for s = 0, #full[t] do
          local f = request(TYPE.READ, range(8, { track = t, sector = s, count = 1, number = n }), { timeout = 60 })
          local kind = f.status == 0 and "OK" or client.failure(f).message:match("^%d+") or client.status_name(f.status)
          if s >= sectors_in(t) then kind = kind .. " on sector 19" end
          kinds[kind] = (kinds[kind] or 0) + 1
          if n == 1 and f.status == 0 and f.payload:sub(1, 256) ~= full[t][s] then wrong = wrong + 1 end
        end
      end
      local list = {}
      for k, c in pairs(kinds) do list[#list + 1] = k .. ": " .. c end
      table.sort(list)
      note("%s, %d wrong, %.0f s", table.concat(list, ", "), wrong, now() - start)
      local r = range(8, { track = 1, sector = 0, count = 1, number = n })
      local f = request(TYPE.WRITE, r .. ("x"):rep(256), { timeout = 60 })
      note("a WRITE: %s %s", client.status_name(f.status), f.status ~= 0 and client.failure(f).message or "")
      f = request(TYPE.READ, r, { timeout = 60 })
      note("and a READ after it: %s", f.status == 0 and (f.payload:sub(1, 256) == ("x"):rep(256) and "it was written" or "it wasn't written") or client.failure(f).message)
    end)
  end
end

-- One wrong bit in the address of an M-W, on the PET's data lines.  The request has to fail with the error for a drive that
-- has to be turned off and on.  A 2031 is reset too, and works afterwards.
function runs.wrong()
  start_unit()
  local seen, armed, was = "", false, nil
  local busy = false                            -- each byte is written, and then $FF
  pet_wrong = mem:install_write_tap(0xE822, 0xE822, "wrong", function (_, data)
    busy = not busy
    if not busy then return end
    seen = (seen .. string.char(data ~ 0xFF)):sub(-5)
    if not armed or seen:sub(1, #seen - 1):sub(-3) ~= "M-W" and seen:sub(1, 3) ~= "M-W" then return end
    local high = seen:sub(1, 3) == "M-W"
    if high ~= (DRIVE ~= "c2031") then return end
    armed, was = false, data ~ 0xFF
    return data ~ (DRIVE == "c4040" and 0x01 or DRIVE == "c2031" and 0x20 or 0x02)     -- $42 for $43, $4A for $6A, $10 for $12
  end)
  if DRIVE == "c2040" then check(command("I1"):find("^00, OK"), "I1 worked") end
  local text = DRIVE == "c2040" and "N1:NEW,AB" or "I0"
  job("a wrong address", 1, function ()
    armed = true
    local f = request(TYPE.DRIVE_COMMAND, client.drive_command(8, text, 250), { timeout = 260 })
    check(was, "$%02X was changed", was or 0)
    check(client.status_name(f.status) == "DRIVE_TIMEOUT", "%s: %s", text, client.status_name(f.status))
    wait(8)
  end)
  pet_wrong:remove()
  if DRIVE == "c2040" then return end           -- its controller has to be turned off and on
  expect("IDENTIFY", STATUS.OK, TYPE.IDENTIFY, "\8\0\0\0")
  job("I0 afterwards", 1, function () check(command("I0"):find("^00, OK"), "it worked") end)
  local wrong, failed, message = read_tracks(0, 2, 3, disk)
  check(wrong == 0 and failed == 0, "%d are wrong, and %d requests failed %q", wrong, failed, message)
end

-- Half a command.  After some bytes of one the PET sees the drive as busy until the ROM has given up, and the drive is
-- still waiting for the rest.  The next command has to work.
function runs.half()
  start_unit()
  check(command("I0"):find("^00, OK"), "I0 worked")
  local memory_write = "M-W\0" .. (DRIVE == "c2031" and "\x06" or "\x23") .. "\x18" .. ("\x55"):rep(24)     -- to a buffer that isn't used
  for _, cut in ipairs { 1, 3, 10, 24, 29 } do
    local atn, busy, head, inside, left, stopped = false, false, "", false, cut, false
    pet_atn = mem:install_write_tap(0xE840, 0xE840, "atn", function (_, data)
      local on = data & 4 == 0
      if on == atn then return end
      if on then head = "" else inside = head == "\x28\x6F" end
      atn, busy = on, false
    end)
    pet_half = mem:install_write_tap(0xE822, 0xE822, "half", function (_, data)
      busy = not busy                           -- each byte is written, and then $FF
      if not busy then return end
      local b = string.char(data ~ 0xFF)
      if atn then head = head .. b return end
      if not inside or not left then return end
      left = left - 1
      if left == 0 then left, stopped = nil, true end
    end)
    pet_look = mem:install_read_tap(0xE840, 0xE840, "look", function (_, data)
      if stopped then return data & 0xBF end    -- NRFD, which the drive holds low while it is busy
    end)
    local f = request(TYPE.DRIVE_COMMAND, client.drive_command(8, memory_write, 10), { timeout = 60 })
    pet_atn:remove()
    pet_half:remove()
    pet_look:remove()
    check(stopped and f.status ~= 0, "it stopped after %d bytes: %s, %.1f s", cut, client.status_name(f.status), f.time)
    wait(2)
    check(command("I0"):find("^00, OK"), "the next command works")
    local wrong, failed, message = read_tracks(0, 2, 2, disk)
    check(wrong == 0 and failed == 0, "%d are wrong, and %d requests failed %q", wrong, failed, message)
  end
end

-- A head past the last track, in a drive that doesn't know where its head is: a 2031 or a 2040.
-- MAME also starts a 2031's half a track out.  One of each has to be found, with the stop.
function runs.lost()
  start_unit()
  local function works(what, most)
    job(what, most, function () check(command("I0"):find("^00, OK"), "it worked") end)
    local wrong, failed, message = read_tracks(0, 2, 3, disk)
    check(wrong == 0 and failed == 0, "%d are wrong, and %d requests failed %q", wrong, failed, message)
  end
  local function write(at, ...) command("M-W" .. string.pack("<I2B", at, select("#", ...)) .. string.char(...)) end
  local two = DRIVE == "c2040"
  local function blank()
    for _, d in pairs(manager.machine.images) do
      if d.brief_instance_name == "flop2" then d:unload() d:create(os.getenv("PET_WORK") .. "/blank.mfi") end
    end
  end
  if two then
    -- The I finds the head with the stop, so the N doesn't have to.  The tracks have to be where the stop is counted from.
    blank()
    job("I1 and N1 for an unformatted disk, when the drive has just been turned on", 1, function ()
      check(command("I1"):find("^2[01],"), "it has no readable disk")
      check(command("N1:NEW,AB", 250):find("^00, OK"), "N1 worked")
    end)
    check(heads[1].furthest == 68, "it went to track %.1f", heads[1].furthest / 2 + 1)
    check(command("I1"):find("^00, OK"), "I1 works after it")
    local _, failed, message = read_tracks(1, 18, 18)
    check(failed == 0, "track 18 is read %q", message)
  end
  works("I0 when the drive has just been turned on", 1)
  local function lose()
   if two then
    write(0x1013, 39)
    write(0x1029, 0x31, 0x31, 39, 0)
    write(0x1004, 0x80)                         -- reads track 39 in drive 0
    wait(4)
    write(0x1200, 0xA9, 0x80, 0x85, 0x03, 0x4C, 0xC1, 0xFE)
    write(0x1013, 39)
    write(0x1004, 0xE0)                         -- runs that in the controller, which clears the track of drive 0's head
  else
    write(0x0006, 39, 0)
    write(0x0000, 0x80)
    wait(4)
    write(0x0022, 0)
   end
   wait(2)
   note("the head is at %s", head_position())
   expect("IDENTIFY", STATUS.OK, TYPE.IDENTIFY, "\8\0\0\0")
  end
  lose()
  works("I0 with a lost head", 1)
  works("I0 again", 0)
  for _, what in ipairs { "an unformatted disk", "no disk" } do
    for _, d in pairs(manager.machine.images) do
      if d.brief_instance_name:find("^flop1?$") then
        d:unload()
        if what ~= "no disk" then d:create(os.getenv("PET_WORK") .. "/blank0.mfi") end
      end
    end
    lose()
    for n, when in ipairs { "with a lost head", "again" } do
      job("I0 with " .. what .. ", " .. when, 2 - n, function () check(command("I0"):find("^[27][0-9],"), "it has no readable disk") end)
    end
  end
  if two then
    blank()
    job("I1 for an unformatted disk, when it knows where the head is", 0, function () check(command("I1"):find("^2[01],"), "it has no readable disk") end)
  end
end

-- The time for each request on a track of 21 sectors, for each step between them.  CONFIG_DRV_STEP_
-- has the step the ROM uses, in 256ths of a turn.
function runs.speed()
  start_unit()
  command("I0")
  -- Every ldx #CONFIG_DRV_STEP_ is before a jsr or a jmp.
  local values, at = {}, {}
  for l in io.lines(os.getenv("PET_CONFIG")) do
    local v = l:match("^CONFIG_DRV_STEP_%u+%s*=%s*(%d+)")
    if v then values[tonumber(v)] = true end
  end
  for a = 0x500, 0x3FFF do
    local op = mem:read_u8(a + 2)
    if mem:read_u8(a) == 0xA2 and values[mem:read_u8(a + 1)] and (op == 0x20 or op == 0x4C) then at[#at + 1] = a + 1 end
  end
  if DRIVE == "c2031" then for i = 0, 3 do at[i + 1], at[5 + i] = LABELS.steps_2031 + i, nil end end
  check(#at == (DRIVE == "c2031" and 4 or 7), "a step is in %d places", #at)
  local data = table.concat(disk[4], "", 0, 20)
  local r = { track = 4, sector = 0, count = 21 }
  local acts = {
    { "READ", TYPE.READ, range(8, r) }, { "WRITE", TYPE.WRITE, range(8, r) .. data },
    { "WRITE_TEST", TYPE.WRITE_TEST, client.test_request(8, r, 1, 0) },
    { "VERIFY_TEST", TYPE.VERIFY_TEST, client.test_request(8, r, 1, 0) },
  }
  local best = {}
  local first, last = os.getenv("PET_STEPS"):match("(%d+) (%d+)")
  for step = tonumber(first), tonumber(last) do
    local line = {}
    for _, a in ipairs(at) do mem:write_u8(a, (step - 1) * 256 // 21 + 6) end
    for i, a in ipairs(acts) do
      local f = request(a[2], a[3], { timeout = 60 })
      if f.status ~= 0 then check(false, "%s: %s", a[1], client.status_name(f.status)) end
      line[#line + 1] = string.format("%s %4.0f", a[1], f.time * 1000 / 21)
      if not best[i] or f.time < best[i][2] then best[i] = { step, f.time } end
    end
    note("step %2d: %s ms a sector", step, table.concat(line, ", "))
  end
  for i, a in ipairs(acts) do note("%s is best with %d, %.0f ms", a[1], best[i][1], best[i][2] * 1000 / 21) end
  check(true, "done")
end

-- Joins the ROM to files in PET_LINK, which run_client.py relays to and from or-dm: to_rom and
-- to_rom.read, from_rom, and stop, which ends the run.  knocks has the time and how often each
-- head has been driven against its stop.  PET_LINK_DISKS is what the two drives have: good, bad
-- or blank for each.
--
-- A file called do has things to do to the drives, a line for each: load <n> <file>, new <n> for an
-- unformatted disk, empty <n>, hang, which stops the unit's processors, and reset, which starts
-- them again as switching it off and on does.  It is removed when they are done.
function runs.link()
  local LINK = os.getenv("PET_LINK")
  watch_heads()
  local disks = {}
  for _, d in pairs(manager.machine.images) do disks[d.brief_instance_name] = d end
  disks.flop1 = disks.flop1 or disks.flop
  local n = 0
  for kind in os.getenv("PET_LINK_DISKS"):gmatch("%S+") do
    n = n + 1
    if kind == "bad" then disks["flop" .. n]:load(LINK .. "/bad" .. n .. ".mfi") end
    if kind == "blank" then disks["flop" .. n]:create(LINK .. "/blank" .. n .. ".mfi") end
  end
  start()
  local out, inp = assert(io.open(LINK .. "/from_rom", "ab")), assert(io.open(LINK .. "/to_rom", "rb"))
  local pending, taken, reported = {}, 0, -1
  client.byte = function (b) pending[#pending + 1] = string.char(b) end
  local function replace(name, text)
    local f = assert(io.open(LINK .. "/" .. name .. ".tmp", "w"))
    f:write(text)
    f:close()
    os.rename(LINK .. "/" .. name .. ".tmp", LINK .. "/" .. name)
  end
  pet_link = emu.register_periodic(function ()
    if #pending > 0 then
      out:write(table.concat(pending))
      out:flush()
      pending = {}
    end
    inp:seek("set", taken)
    local s = inp:read("a")
    if s and #s > 0 then
      device.receive(s)
      taken = taken + #s
    end
    if taken - device.waiting() ~= reported then
      reported = taken - device.waiting()
      replace("to_rom.read", tostring(reported))
    end
  end)
  local processors = {}
  for tag, d in pairs(manager.machine.devices) do
    if tag:match("^:ieee8:") and (d.shortname == "m6502" or d.shortname == "m6504") then processors[#processors + 1] = d end
  end
  -- Each runs a loop in its own memory, at an address that both of these drives have as RAM.
  local function hang()
    for _, d in ipairs(processors) do
      local m, at = d.spaces["program"], d.shortname == "m6504" and 0x30 or 0x1000
      m:write_u8(at, 0x78)                       -- sei
      m:write_u8(at + 1, 0x4C)                   -- jmp to itself
      m:write_u16(at + 2, at + 1)
      for _ = 1, 100 do
        d.state["PC"].value = at
        coroutine.yield()
        if d.state["PC"].value >= at and d.state["PC"].value <= at + 4 then break end
      end
    end
  end
  local function reset()
    for _, d in ipairs(processors) do
      local m, at = d.spaces["program"], d.shortname == "m6504" and 0x30 or 0x1000
      m:write_u8(at + 4, 0x6C)                   -- jmp ($FFFC)
      m:write_u16(at + 5, 0xFFFC)
      m:write_u16(at + 2, at + 4)
    end
  end
  local count = 0
  local function act(what, n, name)
    local disk = n ~= "" and disks["flop" .. n]
    if what == "load" then disk:load(name)
    elseif what == "new" then count = count + 1 disk:create(LINK .. "/new" .. count .. ".mfi")
    elseif what == "empty" then disk:unload()
    elseif what == "press" then press() screen(25) replace("screen", tostring(mem:read_u8(LABELS.scr_which)))
    elseif what == "hang" then hang()
    elseif what == "reset" then reset()
    else error("do " .. what) end
    print("did " .. what .. " " .. n .. " " .. name)
    io.stdout:flush()
  end
  print("LINKED")
  io.stdout:flush()
  while true do
    local todo = io.open(LINK .. "/do", "r")
    if todo then
      for l in todo:lines() do act(l:match("^(%S+) ?(%S*) ?(.*)$")) end
      todo:close()
      os.remove(LINK .. "/do")
    end
    replace("knocks", string.format("%.2f %d %d %d", now(), heads[0].knocks, heads[1].knocks, heads[0].steps + heads[1].steps))
    local f = io.open(LINK .. "/stop", "rb")
    if f then f:close() return end
    wait(0.2)
  end
end

-- Suspend mode, then a reboot into this image and into one that isn't a disk manager.
-- From suspend mode into the disk manager's own image, and then into another ROM: in $9000 and
-- $A000 one the PET doesn't start, and in the kernal's socket the PET's own kernal.
function runs.reboot()
  start()
  connect()
  local at = 0x300 + 8
  local values = { mode = 1, slot = 0, offset = at, resume = "RESUME!!", reboot = "REBOOT!!",
                   restore = images[1]:sub(at + 1, at + 8) }
  local function suspend()
    expect("SUSPEND", STATUS.OK, TYPE.SUSPEND, client.suspend(values))
    wait(0.5)
    check(link() == 5, "it is suspended: %s", LINK[link()] or "?")
  end
  suspend()
  device.program(images[1], 1)
  wait(1.5)
  mem:write_u8(LABELS.dm_link, 0xFF)
  device.poke(at, values.reboot)
  check(wait_link(3, 15), "it starts again by itself: %s", LINK[link()] or "?")
  connect()
  suspend()
  local other = ("\xAA"):rep(0x1000)
  if SOCKET == 0xF000 then
    local f = assert(io.open(os.getenv("PET_KERNAL"), "rb"))
    other = f:read("a")
    f:close()
  end
  device.program(other, 0)
  device.poke(at, values.reboot)
  wait(4)
  local s = {}
  for i = 0, 39 do
    local v = mem:read_u8(0x8000 + i) & 0x7F
    s[#s + 1] = v < 32 and string.char(v + 64) or string.char(v)
  end
  local text = table.concat(s)
  check(text:find("COMMODORE BASIC", 1, true), "another ROM in the socket starts BASIC: %q", text:gsub("%s+$", ""))
end

client.thread = coroutine.create(function ()
  print("START " .. manager.machine.system.name .. string.format(" $%04X ", SOCKET) .. RUN)
  runs[RUN]()
end)
pet_frame = emu.add_machine_frame_notifier(function ()
  client.step()
  if client.finished then
    if client.failed then failures = failures + 1 end
    print(string.format("%s %d checks, %d failed", failures == 0 and "PASS" or "FAIL", checks, failures))
    client.thread, client.finished = nil, nil
    manager.machine:exit()
  end
end)
