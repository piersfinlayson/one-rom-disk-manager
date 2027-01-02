-- drive_test.lua — runs the drive test's requests in MAME and checks the
-- results against the disk image.
--
-- run.sh sets the environment.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

-- A soft reset runs this script again.
_G.CBM_GEN = (_G.CBM_GEN or 0) + 1
if _G.CBM_GEN > 1 then
  print("FAIL the machine was reset")
  manager.machine:exit()
  return
end

local function env(name)
  local v = os.getenv(name)
  if v ~= "" then return v end
end

local RUN    = env("CBM_RUN")           -- a function in runs
local DISKS  = env("CBM_DISKS")
local LABELS = env("CBM_LABELS")
local TARGET = env("CBM_TARGET")
local IS_C64 = TARGET:sub(1, 3) == "c64"

math.randomseed(tonumber(env("CBM_SEED") or "1"))

local cpu = manager.machine.devices[IS_C64 and ":u7" or ":ue10"]
local mem = cpu.spaces["program"]

local function now() return manager.machine.time:as_double() end

-- The order is OP_TABLE in drive_test.s.
local OPS = { find = 0, id = 1, command = 2, status = 3, open = 4, read = 5,
              write = 6, send_buffer = 7, write_buffer = 8, verify = 9,
              reply = 10 }

local ABSENT, TIMEOUT = 0x80, 0x81

-- ---------------------------------------------------------------------------
-- Addresses, from the linker's label file
-- ---------------------------------------------------------------------------

local sym = {}
for line in io.lines(LABELS) do
  local addr, name = line:match("^al (%x+) %.([%w_]+)$")
  if addr then sym[name] = tonumber(addr, 16) end
end
local ZP = 0xC0                         -- CONFIG_CBM_ZP_BASE
sym.DOS_DEVICE = ZP + 6

local function peek(a) return mem:read_u8(a) end
local function poke(a, v) mem:write_u8(a, v) end

-- ---------------------------------------------------------------------------
-- Results
-- ---------------------------------------------------------------------------

local checks, failures = 0, 0

local function check(ok, fmt, ...)
  checks = checks + 1
  local text = string.format(fmt, ...)
  if not ok then failures = failures + 1 end
  print((ok and "  ok    " or "  FAIL  ") .. text)
  return ok
end

local function note(fmt, ...) print("        " .. string.format(fmt, ...)) end

-- ---------------------------------------------------------------------------
-- Disk images and drives, from cbm.lua
-- ---------------------------------------------------------------------------

local cbm = assert(loadfile(env("CBM_LIB")))(DISKS, IS_C64, mem)
local TRACKS, sectors_in, index, all =
  cbm.tracks(), cbm.sectors_in, cbm.index, cbm.all
local random_sector, random_disk = cbm.random_sector, cbm.random_disk
local save_disk, load_disk, save_g64 = cbm.save_disk, cbm.load_disk, cbm.save_g64
local in_order, every_track = cbm.in_order, cbm.every_track
local images, drive_cpu = cbm.images, cbm.drive_cpu

-- ---------------------------------------------------------------------------
-- The mailbox.  The taps run inside the write, so their times are exact and
-- the buffer changes between two instructions.
-- ---------------------------------------------------------------------------

local job                               -- the request that is running

local function sector_begin()
  job.at = job.at + 1
  job.t0 = now()
  if job.data then
    local s = job.data(job.at)
    for i = 1, 256 do poke(sym.mb_buffer + i - 1, s:byte(i)) end
  end
end

local function sector_end(code)
  job.times[job.at] = now() - job.t0
  job.codes[job.at] = code
  if job.op == "read" then
    local b = {}
    for i = 0, 255 do b[i + 1] = string.char(peek(sym.mb_buffer + i)) end
    job.read[job.at] = table.concat(b)
  end
end

-- Globals, because a tap is removed when Lua collects the object.
cbm_tap_sector = mem:install_write_tap(sym.mb_begin, sym.mb_end, "sector",
  function (offset, data)
    if not job then return end
    if offset == sym.mb_begin then sector_begin() else sector_end(data) end
  end)
cbm_tap_go = mem:install_write_tap(sym.mb_go, sym.mb_go, "go",
  function (_, data)
    if job and data == 0 then job.done = now() end
  end)

local function wait(seconds)
  local til = now() + seconds
  while now() < til do coroutine.yield() end
end

-- Runs a request and returns it.  list is the sectors for a sector request,
-- and data(i) returns what to write to the i-th.
local function request(op, o)
  o = o or {}
  job = { op = op, at = 0, times = {}, codes = {}, read = {}, data = o.data }
  if o.text then
    for i = 1, #o.text do poke(sym.mb_cmd + i - 1, o.text:byte(i)) end
    o.arg = #o.text
  end
  if o.buffer then
    for i = 1, 256 do poke(sym.mb_buffer + i - 1, o.buffer:byte(i)) end
  end
  if o.list then
    for i, ts in ipairs(o.list) do
      poke(sym.mb_list + i * 2 - 2, ts[1])
      poke(sym.mb_list + i * 2 - 1, ts[2])
    end
    poke(sym.mb_count, #o.list & 0xFF)
    poke(sym.mb_count + 1, #o.list >> 8)
  end
  poke(sym.DOS_DEVICE, o.device or 8)
  poke(sym.mb_op, OPS[op])
  poke(sym.mb_arg, o.arg or 0)
  poke(sym.mb_limit, o.wait or 255)
  local r = job
  r.start = now()
  poke(sym.mb_go, 1)
  while not r.done do
    coroutine.yield()
    if now() - r.start > (o.limit or 3000) then
      check(false, "%s stopped responding", op)
      error("the test program is stuck")
    end
  end
  job = nil
  r.time = r.done - r.start
  r.a = peek(sym.mb_result)
  r.failed = peek(sym.mb_carry) & 0x80 ~= 0
  r.waits = peek(sym.mb_waits)
  r.text = {}
  for i = 0, peek(sym.dos_text_len) - 1 do
    r.text[i + 1] = string.char(peek(sym.dos_text + i) & 0x7F)
  end
  r.text = table.concat(r.text)
  return r
end

-- "ok", or the error.
local function result(r)
  if not r.failed then return "ok" end
  if r.a == ABSENT then return "absent" end
  if r.a == TIMEOUT then return "timeout" end
  return tostring(r.a)
end

local function expect(what, want, op, o)
  local r = request(op, o)
  check(result(r) == want, "%s: %s%s, %.2f s", what, result(r),
        result(r) == want and "" or ", not " .. want, r.time)
  return r
end

-- Formats a disk.  With a comma and an ID after the name it is a full format.
local function format(what, want, name)
  local r = request("command", { text = "N0:" .. name })
  local time = r.time
  if not r.failed then r = request("status") end
  r.time = r.time + time
  check(result(r) == want, "%s: %s%s, %.2f s", what, result(r),
        result(r) == want and "" or ", not " .. want, r.time)
  return r
end

-- Sends a command and reads its status.
local function command(what, want, text)
  expect(what .. ", sent", "ok", "command", { text = text })
  return expect(what .. ", status", want, "status")
end

-- Reads a list of sectors and compares them with a disk.
local function read_and_compare(what, list, disk)
  local r = request("read", { list = list })
  local bad, first = 0, nil
  for i, ts in ipairs(list) do
    if r.codes[i] ~= 0 or r.read[i] ~= disk[index[ts[1]][ts[2]]] then
      bad = bad + 1
      first = first or string.format(", first track %d sector %d error %s",
                                     ts[1], ts[2], tostring(r.codes[i]))
    end
  end
  check(not r.failed and bad == 0, "%s: %d of %d sectors match%s", what,
        #list - bad, #list, first or "")
  return r
end

-- Writes disk's data for a list of sectors.
local function write_from(what, list, disk)
  local r = request("write", { list = list, data = function (i)
    return disk[index[list[i][1]][list[i][2]]]
  end })
  local bad = 0
  for i = 1, #list do if r.codes[i] ~= 0 then bad = bad + 1 end end
  check(not r.failed and bad == 0, "%s: %d of %d sectors written", what,
        #list - bad, #list)
  return r
end

local function set_screen(on)
  if not IS_C64 then return end
  poke(0xD011, on and 0x1B or 0x0B)
  wait(0.1)
end

-- Compares an image file with the disk it should hold.
local function compare_file(what, name, disk)
  local got, size = load_disk(name)
  if not got then
    return check(false, "%s: MAME wrote no %s", what, name)
  end
  local bad, first = 0, nil
  for i, ts in ipairs(all) do
    if got[i] ~= disk[i] then
      bad = bad + 1
      first = first or string.format(", first track %d sector %d", ts[1], ts[2])
    end
  end
  return check(bad == 0, "%s: %d of %d sectors match in the saved %s of %d bytes%s",
               what, #all - bad, #all, name, size, first or "")
end

-- ---------------------------------------------------------------------------
-- The runs
-- ---------------------------------------------------------------------------

local runs = {}

-- No drive on the bus.
function runs.empty()
  expect("find with no drives", "absent", "find", { arg = 8 })
  expect("status with no drives", "absent", "status")
  expect("command with no drives", "absent", "command", { text = "I0" })
end

-- Puts a disk in drive 8 and opens the sector buffer.
local function insert(name)
  images[8]:load(DISKS .. "/" .. name)
  wait(1)
  expect("ID", "ok", "id")
  command("I0", "ok", "I0")
  expect("open", "ok", "open")
end

local ONE = { { 1, 0 } }

-- Checks a request on one sector for the error the drive returns.
local function expect_error(what, want, op, list, sector)
  local r = request(op, { list = list or ONE, data = op == "write" and
                          function () return sector end or nil })
  check(r.codes[1] == want, "%s: %s%s, %.2f s", what, r.text,
        r.codes[1] == want and "" or ", not " .. want, r.time)
end

-- Drives 8 and 9.
function runs.bus()
  wait(3)                               -- the drives' own reset
  local r = expect("find from 8", "ok", "find", { arg = 8 })
  check(r.a == 8, "found drive %d", r.a)
  r = expect("find from 9", "ok", "find", { arg = 9 })
  check(r.a == 9, "found drive %d", r.a)
  expect("find from 10", "absent", "find", { arg = 10 })
  for n = 8, 9 do
    r = expect("ID of drive " .. n, "ok", "id", { device = n })
    check(r.text == "73,CBM DOS V2.6 1541,00,00", "ID text: %s", r.text)
  end

  print("a missing drive, with others on the bus")
  for _, op in ipairs { "id", "status", "reply", "open", "send_buffer" } do
    expect(op, "absent", op, { device = 10 })
  end
  expect("command", "absent", "command", { device = 10, text = "I0" })
  for _, op in ipairs { "read", "verify", "write", "write_buffer" } do
    expect(op, "absent", op, { device = 10, list = ONE })
  end
  expect("the status of drive 8 still reads", "ok", "status")

  print("a drive that stops answering")
  cbm.halt_drive(9)
  for _, op in ipairs { "find", "open", "status" } do
    r = expect(op, "timeout", op, { arg = 9, device = 9, wait = 5 })
    check(r.waits == 5, "bus_waiting called %d times", r.waits)
  end
end

-- A disk image of random sectors, in drive 8.
local function insert_random(name)
  local disk = random_disk("AB")
  save_disk(name, disk)
  insert(name)
  return disk
end

-- The first and last track of each zone.
local EDGES = { 1, 17, 18, 24, 25, 30, 31, 35 }

function runs.read()
  local disk = insert_random("read.d64")
  local r = expect("status", "ok", "status")
  check(r.text == "00, OK,00,00", "status text: %s", r.text)
  read_and_compare("read", in_order(EDGES, 9), disk)

  print("drive speeds")
  set_screen(false)                     -- UI- is too fast for a C64's screen
  for _, c in ipairs { "UI-", "UI+" } do
    command(c, "ok", c)
    expect("open", "ok", "open")
    read_and_compare("read after " .. c, in_order({ 3 }, 9), disk)
  end
end

function runs.write()
  local disk = insert_random("write.d64")
  local new = random_disk("AB")
  local list = in_order({ 1, 24, 35 }, 9)
  list[#list + 1] = { 18, 5 }
  write_from("write", list, new)
  for _, x in ipairs(list) do
    local i = index[x[1]][x[2]]
    disk[i] = new[i]
  end
  read_and_compare("read back", list, disk)

  local same = random_sector()
  list = in_order({ 2, 30 }, 9)
  expect("send_buffer", "ok", "send_buffer", { buffer = same })
  local r = request("write_buffer", { list = list })
  local bad = 0
  for i, x in ipairs(list) do
    disk[index[x[1]][x[2]]] = same
    if r.codes[i] ~= 0 then bad = bad + 1 end
  end
  check(not r.failed and bad == 0, "write_buffer: %d of %d sectors written",
        #list - bad, #list)
  read_and_compare("read back", list, disk)

  r = request("verify", { list = list, buffer = same })
  bad = 0
  for i = 1, #list do if r.codes[i] ~= 0 then bad = bad + 1 end end
  check(not r.failed and bad == 0, "verify: %d of %d sectors are the same",
        #list - bad, #list)
  r = request("verify", { list = ONE, buffer = same })
  check(not r.failed and r.codes[1] == 1, "verify of another sector: differs")

  request("command", { text = "M-R\0\3\8" })
  r = expect("the reply to M-R", "ok", "reply")
  local dmem, right = drive_cpu(8).spaces["program"], true
  for i = 0, 7 do
    right = right and peek(sym.mb_buffer + i) == dmem:read_u8(0x0300 + i)
  end
  check(right, "the 8 bytes match the drive's memory")
  -- The drive ends the reply with a carriage return of its own.
  check(r.a == 9 and peek(sym.mb_buffer + 8) == 13, "%d bytes, the last is %d",
        r.a, peek(sym.mb_buffer + r.a - 1))

  format("quick format", "ok", "QUICK")
  expect("open", "ok", "open")
  r = request("read", { list = { { 18, 0 }, { 18, 1 } } })
  check(r.read[1]:sub(0x91, 0xA4) == "QUICK" .. ("\xA0"):rep(13) .. "AB",
        "new name and the old ID")
  disk[index[18][0]], disk[index[18][1]] = r.read[1], r.read[2]
  images[8]:unload()
  wait(1)
  compare_file("the image MAME saves", "write.d64", disk)
end

function runs.errors()
  insert_random("errors.d64")
  local sector = random_sector()
  expect_error("track 36", 66, "read", { { 36, 0 } })
  expect_error("track 0", 66, "read", { { 0, 0 } })
  expect_error("sector 21 of track 17", 66, "write", { { 17, 21 } }, sector)
  expect_error("track 255", 66, "write_buffer", { { 255, 255 } })
  command("a bad command", "31", "XYZZY")
  expect("ID, which closes the buffer", "ok", "id")
  expect_error("read with the buffer closed", 70, "read")
end

-- No disk, a write-protected disk and bad sectors.
function runs.faults()
  wait(3)
  local sector = random_sector()
  print("no disk")
  expect("ID", "ok", "id")
  command("I0", "21", "I0")
  expect("open", "ok", "open")
  expect_error("read", 21, "read")
  expect_error("write", 21, "write", ONE, sector)
  format("full format", "21", "NODISK,ND")
  format("quick format", "21", "NODISK")

  print("a write-protected disk")
  local protected = random_disk("WP")
  save_disk("protected.d64", protected)
  os.execute("chmod 444 '" .. DISKS .. "/protected.d64'")
  insert("protected.d64")
  read_and_compare("read", in_order({ 9 }, 9), protected)
  expect_error("write", 26, "write", ONE, sector)
  expect_error("write_buffer", 26, "write_buffer")
  format("full format", "21", "NO,NO")
  format("quick format", "26", "NO")
  images[8]:unload()

  print("bad sectors")
  local damaged = random_disk("BS")
  local faults = { [2] = { [3] = 20 }, [3] = { [3] = 22 }, [4] = { [3] = 23 },
                   [5] = { [3] = "checksum" }, [6] = { [3] = "ID" }, [7] = { [-1] = 21 } }
  save_g64("damaged.g64", damaged, "BS", faults)
  insert("damaged.g64")
  for t = 2, 6 do
    local want = faults[t][3]
    -- The drive looks for the whole header, so any fault in it is error 20.
    if type(want) == "string" then want = 20 end
    expect_error("sector 3 of track " .. t, want, "read", { { t, 3 } })
    read_and_compare("the sectors either side", { { t, 2 }, { t, 4 } }, damaged)
  end
  expect_error("track 7", 21, "read", { { 7, 0 } })
  read_and_compare("the next track", in_order({ 8 }, 9), damaged)
  images[8]:unload()

  print("a disk with another DOS version in its block availability map")
  local other = random_disk("DV")
  local bam = other[index[18][0]]
  other[index[18][0]] = bam:sub(1, 2) .. "B" .. bam:sub(4)
  save_disk("other.d64", other)
  insert("other.d64")
  read_and_compare("read", in_order({ 9 }, 9), other)
  expect_error("write", 73, "write", ONE, sector)
  command("setting the drive's copy of the version", "ok", "M-W\1\1\1A")
  expect_error("write", 0, "write", ONE, sector)
end

-- Formatting.  MAME can't save every formatted disk as a D64 or a G64, so the
-- disk is an MFI, MAME's own format, and is read back through the drive.
function runs.format()
  images[8]:create(DISKS .. "/new.mfi")
  wait(3)
  expect("ID", "ok", "id")
  format("quick format of an unformatted disk", "21", "QUICK")
  local r = format("full format", "ok", "FULL FORMAT,FF")
  check(math.abs(r.waits - r.time) < r.time / 10, "bus_waiting called %d times",
        r.waits)
  expect("open", "ok", "open")
  r = request("read", { list = { { 18, 0 }, { 1, 0 } } })
  check(r.codes[1] == 0 and r.read[1]:sub(0x91, 0xA4) ==
        "FULL FORMAT" .. ("\xA0"):rep(7) .. "FF", "disk name and ID")
  local list = { { 5, 5 }, { 35, 16 } }
  local new = random_disk("FF")
  write_from("write", list, new)
  format("quick format", "ok", "QUICK")
  -- MAME 0.285 crashes when it loads an MFI.
  print("the disk after the drive has started again")
  cbm.reset_drive(8)
  wait(3)
  expect("status", "73", "status")
  expect("ID", "ok", "id")
  command("I0", "ok", "I0")
  expect("open", "ok", "open")
  r = request("read", { list = { { 18, 0 } } })
  check(r.codes[1] == 0 and r.read[1]:sub(0x91, 0xA4) ==
        "QUICK" .. ("\xA0"):rep(13) .. "FF", "new name and the old ID")
  read_and_compare("the sectors written before the quick format", list, new)
  list = in_order(EDGES, 10)
  r = request("read", { list = list })
  local bad = 0
  for i = 1, #list do if r.codes[i] ~= 0 then bad = bad + 1 end end
  check(bad == 0, "read: %d of %d sectors without an error", #list - bad, #list)
end

-- ---------------------------------------------------------------------------
-- Times
--
-- A time runs from the program calling a routine to the routine returning, in
-- emulated time.  A list's time also has the few instructions between
-- sectors.  The script takes no emulated time to fill or check the buffer.
-- ---------------------------------------------------------------------------

-- The last track of each length.
local ZONES = { 17, 24, 30, 35 }

local function zone_of(track)
  for i, last in ipairs(ZONES) do
    if track <= last then return i end
  end
end

local function wrong(r, list, disk)
  local n = 0
  for i, x in ipairs(list) do
    if r.codes[i] ~= 0
       or (r.op == "read" and r.read[i] ~= disk[index[x[1]][x[2]]]) then
      n = n + 1
    end
  end
  return n
end

local function spread(t)
  local lo, hi, sum = math.huge, 0, 0
  for _, v in ipairs(t) do
    lo, hi, sum = math.min(lo, v), math.max(hi, v), sum + v
  end
  return string.format("mean %.3f s, %.3f to %.3f", sum / #t, lo, hi)
end

-- Runs op on a list with disk's data.
local function sectors(op, list, disk)
  return request(op, { list = list, data = op == "write" and function (i)
    return disk[index[list[i][1]][list[i][2]]]
  end or nil })
end

-- Sets the drive's speed from CBM_SPEED.  A C64's screen is off.
local function times_disk()
  local disk = insert_random("times.d64")
  set_screen(false)
  command(env("CBM_SPEED"), "ok", env("CBM_SPEED"))
  expect("open", "ok", "open")
  return disk
end

-- One sector at a time, without moving the head, starting at a random point in
-- the disk's turn.
function runs.one()
  local disk = times_disk()
  sectors("read", { { 9, 0 } }, disk)
  for _, op in ipairs { "read", "write", "write_buffer" } do
    local times, bad = {}, 0
    for _ = 1, 30 do
      wait(math.random() * 0.3)
      local list = { { 9, math.random(0, 20) } }
      if op == "write_buffer" then request("send_buffer", { buffer = disk[1] }) end
      local r = sectors(op, list, disk)
      times[#times + 1] = r.time
      bad = bad + wrong(r, list, disk)
      if r.failed then request("status") end
    end
    note("%s: %s, %d of 30 wrong", op, spread(times), bad)
    if not check(bad == 0, "%s is correct", op) then return end
  end
  local times = {}
  for i = 1, 5 do times[i] = request("send_buffer", { buffer = disk[1] }).time end
  note("send_buffer: %s", spread(times))
end

-- A whole disk, in the interleaves in CBM_STEPS, one for each track length.
function runs.disk()
  local disk = times_disk()
  local op, steps = env("CBM_OP"), {}
  for n in env("CBM_STEPS"):gmatch("%d+") do steps[#steps + 1] = tonumber(n) end
  local list = in_order(every_track(), function (t) return steps[zone_of(t)] end)
  local first = random_sector()
  sectors("read", { { 1, 0 } }, disk)
  if op == "write" then disk = random_disk("AB") end
  if op == "write_buffer" then
    expect("send_buffer", "ok", "send_buffer", { buffer = first })
    for i = 1, #all do disk[i] = first end
  end
  local r = sectors(op, list, disk)
  local bad = wrong(r, list, disk)
  check(bad == 0 and not r.failed, "%s, %d of %d sectors", op, #list - bad, #list)
  note("%s: %.1f s, interleave %s", op, r.time, env("CBM_STEPS"))
  local sorted, slow = { table.unpack(r.times) }, 0
  table.sort(sorted)
  local typical = sorted[#sorted // 2]
  for _, t in ipairs(sorted) do if t > typical * 2 then slow = slow + 1 end end
  note("typical sector %.3f s, %d took over twice that, longest %.3f s", typical,
       slow, sorted[#sorted])
  if op ~= "read" then
    images[8]:unload()
    wait(1)
    compare_file("the image MAME saves", "times.d64", disk)
  end
end

-- Formatting.
function runs.format_times()
  save_g64("times.g64", random_disk("AB"), "AB", {})
  insert("times.g64")
  note("quick format: %.1f s", format("quick format", "ok", "QUICK").time)
  note("full format: %.1f s", format("full format", "ok", "FULL,FU").time)
  expect("open", "ok", "open")
  local list = in_order({ 1, 18, 35 }, 10)
  local r = request("read", { list = list })
  local bad = 0
  for i = 1, #list do if r.codes[i] ~= 0 then bad = bad + 1 end end
  check(bad == 0, "read: %d of %d sectors without an error", #list - bad, #list)
end

-- ---------------------------------------------------------------------------
-- Runs from the frame callback, one step a frame
-- ---------------------------------------------------------------------------

local main = coroutine.create(function ()
  while peek(sym.mb_ready) ~= 0xA5 do coroutine.yield() end
  print("START " .. TARGET .. " " .. RUN)
  runs[RUN]()
  if failures == 0 then
    print(string.format("PASS %d checks", checks))
  else
    print(string.format("FAIL %d of %d checks", failures, checks))
  end
end)

local finished = false
cbm_frame = emu.add_machine_frame_notifier(function ()
  if finished then return end
  local ok, err = coroutine.resume(main)
  if not ok then print("FAIL " .. tostring(err)) end
  if not ok or coroutine.status(main) == "dead" then
    finished = true
    manager.machine:exit()
  end
end)
