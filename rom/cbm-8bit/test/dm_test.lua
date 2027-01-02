-- dm_test.lua — runs a client against a disk manager ROM in MAME, through a
-- fake One ROM
--
-- dm_run.sh sets the environment.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local function env(name)
  local v = os.getenv(name)
  if v ~= "" then return v end
end

local RUN    = env("CBM_RUN")           -- a function in runs

-- MAME runs this again when the machine is reset.  Only the image2 run does that.
_G.CBM_GEN = (_G.CBM_GEN or 0) + 1
if _G.CBM_GEN > 1 and RUN ~= "image2" then
  print("FAIL the machine was reset")
  manager.machine:exit()
  return
end

local DISKS  = env("CBM_DISKS")
local TARGET = env("CBM_TARGET")
local HERE   = env("CBM_TEST")          -- this directory
local BASE   = tonumber(env("CBM_ROM_BASE"))
local IS_C64 = TARGET:sub(1, 3) == "c64"

math.randomseed(tonumber(env("CBM_SEED") or "1"))

local cpu = manager.machine.devices[IS_C64 and ":u7" or ":ue10"]
local mem = cpu.spaces["program"]

local function now() return manager.machine.time:as_double() end

local began = now()
local during                            -- called in each frame
local checks, failures = _G.CBM_CHECKS or 0, _G.CBM_FAILURES or 0
local function check(ok, fmt, ...)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print((ok and "  ok    " or "  FAIL  ") .. string.format(fmt, ...))
  io.stdout:flush()
  return ok
end
local function note(fmt, ...) print("        " .. string.format(fmt, ...)) end

local cbm = assert(loadfile(HERE .. "/cbm.lua"))(DISKS, IS_C64, mem)
local index, in_order = cbm.index, cbm.in_order

-- With 16 KB the cartridge is at $A000, in place of that half of a C64C's ROM.
-- MAME 0.285 has other names for the port and the RAM than 0.289.
local function item(device, ...)
  for _, name in ipairs { ... } do
    if device.items["0/" .. name] then return emu.item(device.items["0/" .. name]) end
  end
  error("MAME has no item " .. ...)
end
local port = IS_C64 and item(cpu, "m_port", "port")
local hidden = RUN == "cartridge" and env("CBM_OP") == "16" and BASE == 0xA000

local client
local device = assert(loadfile(HERE .. "/one_rom.lua"))(mem, {
  cpu = cpu, port = IS_C64 and cpu, base = BASE, size = TARGET == "c64c" and 0x4000 or 0x2000, upper = 0xE000, sent = function (b) client.byte(b) if dm_sent then dm_sent(b) end end,
  flash = { env("CBM_IMAGE"), env("CBM_IMAGE2") }, basic = IS_C64 and BASE ~= 0xA000 and 0xA000 or not IS_C64 and 0xC000 or nil,
  selected = hidden and function (at) return at >= 0xC000 and port:read(0) & 0x02 ~= 0 end or nil,
})
-- Image 2 is in the next flash slot, or in the BASIC ROM's place, which is in image 1 on a C64C.
if env("CBM_PLACE") == "basic" then
  device.flash[2], device.basic = nil, device.flash[2]
end
client = assert(loadfile(HERE .. "/client.lua"))({
  write = device.receive, now = now, check = check,
})
local TYPE, STATUS = client.TYPE, client.STATUS
-- How deep the stack goes.  Its first $60 bytes are variables.
if not IS_C64 and _G.CBM_GEN == 1 then for i = 0x160, 0x1FF do mem:write_u8(i, 0xA5) end end
local function stack_depth()
  local at = 0x160
  while at < 0x200 and mem:read_u8(at) == 0xA5 do at = at + 1 end
  return 0x200 - at
end
local wait, range = client.wait, client.range

-- The requests on which the ROM's count of errors goes up.
local errors = 0
local function request(...)
  local f = client.request(...)
  if f.status > STATUS.BAD_FRAME and f.status ~= STATUS.SUSPENDED then errors = errors + 1 end
  return f
end

-- MAME's 3K expansion doesn't decode A10, so $0C00-$0FFF is $0800-$0BFF again.
-- These taps keep the two apart.
if env("CBM_EXP") == "3k" then
  local ram = {}
  dm_3k_write = mem:install_write_tap(0x0800, 0x0FFF, "3k",
    function (offset, data) ram[offset] = data & 0xFF end)
  dm_3k_read = mem:install_read_tap(0x0800, 0x0FFF, "3k",
    function (offset, data) return ram[offset] or data end)
end

-- ---------------------------------------------------------------------------
-- The screen, as text
-- ---------------------------------------------------------------------------

local COLS, ROWS = IS_C64 and 40 or 22, IS_C64 and 25 or 23
local SCREEN = IS_C64 and 0x0400 or 0x1000

-- The disk manager's screen on a C64 is a bitmap.  A cell is the character of the C64's own
-- ROM that is the same.  The C64's own kernal has a text screen.
local vic_registers = IS_C64 and item(manager.machine.devices[":u19"], "m_reg")
local function is_bitmap() return IS_C64 and vic_registers:read(0x11) & 0x20 ~= 0 end
local vic = IS_C64 and item(manager.machine.devices[":ram"], "m_pointer", "reinterpret_cast<u8 *>(m_pointer.get())")
local glyphs
local function bitmap_row(row)
  if not glyphs then
    glyphs = {}
    local f = assert(io.open(env("CBM_CHARS"), "rb"))
    f:seek("set", 0x800)
    for code = 0, 127 do
      local g = f:read(8)
      glyphs[g] = glyphs[g] or code
    end
    f:close()
  end
  local s = {}
  for c = 0, COLS - 1 do
    local g = {}
    for y = 0, 7 do g[y + 1] = string.char(vic:read(0xE000 + row * 320 + c * 8 + y)) end
    local v = glyphs[table.concat(g)] or 63
    if v >= 1 and v <= 26 then v = v + 0x60 end
    s[c + 1] = v >= 32 and v < 127 and string.char(v) or "?"
  end
  return (table.concat(s):gsub("%s+$", ""))
end

local function screen_row(row)
  if is_bitmap() then return bitmap_row(row) end
  local s = {}
  for c = 0, COLS - 1 do
    local v = mem:read_u8(SCREEN + row * COLS + c) & 0x7F
    if v >= 1 and v <= 26 then v = v + 0x60 end
    s[#s + 1] = v >= 32 and v < 127 and string.char(v) or "?"
  end
  return (table.concat(s):gsub("%s+$", ""))
end

-- A VIC-20's screen is too narrow for the C64's text.
local NO_IMAGE2 = IS_C64 and "Second Disk Manager ROM image not found" or "Second image not found"

local function print_screen()
  for r = 0, ROWS - 1 do
    local s = screen_row(r)
    if s ~= "" then print(string.format("  %2d |%s", r, s)) end
  end
end

local function on_screen(text)
  for r = 0, ROWS - 1 do
    if screen_row(r):find(text, 1, true) then return true end
  end
  return false
end

local function check_screen(text)
  check(on_screen(text), "the screen has \"%s\"", text)
end

local space_key
local function press_space()
  if not space_key then
    for _, port in pairs(manager.machine.ioport.ports) do
      for name, field in pairs(port.fields) do if name:find("^Space") then space_key = field end end
    end
  end
  space_key:set_value(1)
  wait(0.1)
  space_key:clear_value()
  wait(0.3)                             -- the ROM ignores a shorter gap
end

-- Goes to the screen that has the heading.
local function show(heading)
  for _ = 1, 3 do
    if on_screen(heading) then break end
    press_space()
    wait(3)
  end
  check_screen(heading)
end
local function row_of(text)
  for r = 0, ROWS - 1 do if screen_row(r):find(text, 1, true) then return r end end
end

-- The drives displayed, which are at these addresses.
local function check_drives(...)
  local here = {}
  for _, d in ipairs { ... } do here[d] = true end
  show("Floppy disk map:")
  local first = row_of("Not detected") or row_of(cbm.DOS)
  for r = 0, ROWS - 1 do if screen_row(r):find("^8 ") then first = r break end end
  for d = 8, 11 do
    local want = here[d] and cbm.DOS:gsub("^COPYRIGHT ", "") or "Not detected"
    local got = screen_row(first + d - 8)
    check(got:find("^" .. d .. " +") and got:gsub("^%d+ +", "") == want, "the screen has %s", got)
  end
end

-- The last request failed.
local function check_error()
  show("Activity since reset:")
  wait(3)
  local got = screen_row(row_of("Errors")):match("%d+")
  check(got == tostring(errors), "Errors is %s after %d", got, errors)
end

local function dump(name)
  local pixels, w, h = manager.machine.screens:at(1):pixels()
  local f = assert(io.open(DISKS .. "/" .. name .. ".raw", "wb"))
  f:write(string.pack("<I4I4", w, h), pixels)
  f:close()
  print("        saved " .. name)
end

-- The bottom line has what Space does once Space works.
local function check_foot(space)
  local limit = now() + 3               -- it is drawn between RBCP commands
  while space and not screen_row(ROWS - 1):find("Space", 1, true) and now() < limit do coroutine.yield() end
  if not IS_C64 then
    check(screen_row(22) == (space and "Space: Next screen" or ""), "the bottom line is \"%s\"", screen_row(22))
    return
  end
  local foot = screen_row(24)
  check(foot:find("2026 piers.rocks", 1, true) and (foot:find("^Space: Next screen ") ~= nil) == space,
        "the bottom line is %s", foot:gsub("^ +", ""))
end

-- The text above can be in memory with the screen off.  This looks at what the
-- machine displays, and at a C64's register.
local function check_lit(when)
  local screen = manager.machine.screens:at(1)
  local seen, colours = {}, 0
  local pixels, width = screen:pixels()
  for i = 1, #pixels, 4 do
    local colour = pixels:sub(i, i + 3)
    if not seen[colour] then seen[colour], colours = true, colours + 1 end
  end
  check(colours > 1 and (not IS_C64 or mem:read_u8(0xD011) & 0x10 ~= 0),
        "the screen is on %s, with %d colours", when, colours)
end

-- ---------------------------------------------------------------------------
-- Checked requests
-- ---------------------------------------------------------------------------

local function expect(what, status, type, payload, opt)
  local f = request(type, payload, opt)
  local got = f.status == -1 and "no response" or client.status_name(f.status)
  check(f.status == STATUS[status], "%s: %s%s, %.2f s", what, got,
        f.status == STATUS[status] and "" or ", not " .. status, f.time)
  if f.status ~= STATUS[status] and f.status == STATUS.DRIVE_ERROR then note("%s", client.failure(f).message) end
  return f
end

local function hello(timeout)
  return expect("HELLO", "OK", TYPE.HELLO, "\1\0\0\0", { timeout = timeout or 1 })
end

-- Waits for the ROM to start and opens a session.
local function connect()
  while device.stats.sessions == 0 and now() < began + 60 do coroutine.yield() end
  while not on_screen("Not connected") and now() < began + 60 do coroutine.yield() end
  note("RESULT the ROM started in %.2f s", now() - began)
  wait(0.5)
  check_lit("before the first request")
  check_foot(true)
  hello()
  expect("GET_CAPABILITIES", "OK", TYPE.GET_CAPS, "", { timeout = 1 })
  local f = expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  local all, next = f.payload, f.payload
  while #next > 0 do                    -- one drive in each response
    check(#next == 72, "one entry of 72 bytes")
    next = expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, string.char(next:byte(3) + 1, 0, 0, 0)).payload
    all = all .. next
  end
  f.payload = all
  return f
end

-- Without a name the disk is the one that is in.
local function insert(drive, name)
  if name then
    cbm.images[drive]:load(DISKS .. "/" .. name)
    wait(1)
  end
  local f = expect("I0 to drive " .. drive, "OK", TYPE.DRIVE_COMMAND,
                   client.drive_command(drive, "I0"))
  check(client.reply(f) == "00, OK,00,00\r", "reply: %s", client.reply(f):sub(1, -2) .. (client.reply(f) == "" and client.hex and "" or "") .. (#client.reply(f) == 0 and (f.payload:gsub(".", function (c) return string.format("%02X ", c:byte()) end)) or ""))
end

-- The file for a disk of the kind the drive has.
local function image(name) return name .. "." .. cbm.layout() end

-- The message a drive has after a reset.
local function dos_message(position) return "73," .. cbm.DOS .. "," .. position end

-- A bitmap of count sectors from 0, less the ones listed.
local function bitmap(count, ...)
  local bits = (1 << count) - 1
  for _, s in ipairs { ... } do bits = bits & ~(1 << s) end
  return string.pack("<I" .. (count + 31) // 32 * 4, bits)
end

local function disk_sectors(disk, r)
  local t = {}
  for i = 0, r.count - 1 do t[i + 1] = disk[index[r.track][r.sector + i]] end
  return table.concat(t)
end

local function set_sectors(disk, r, data)
  for i = 0, r.count - 1 do
    disk[index[r.track][r.sector + i]] = data:sub(i * 256 + 1, i * 256 + 256)
  end
end

local function read_check(what, drive, r, disk)
  local f = expect(what, "OK", TYPE.READ, range(drive, r))
  check(f.payload == disk_sectors(disk, r), "%d sectors match the disk", r.count)
  return f
end

local function expect_failure(what, status, message, type, payload, opt)
  local f = expect(what, status, type, payload, opt)
  local e = client.failure(f)
  e.time = f.time
  check(e.message:sub(1, #message) == message, "message: %s, DONE %s, %s ms",
        e.message, tostring(e.done), tostring(e.elapsed))
  return e
end

-- Removes a drive's disk.  A 1581 writes the last sectors to the disk about half
-- a second after the command that wrote them.
local function eject(drive)
  if cbm.layout() == "d81" then wait(1) end
  cbm.images[drive]:unload()
  wait(1)
end

-- Switches a drive off and on, once a 1581 has written the last sectors.
local function reset_drive(drive)
  wait(1)
  cbm.reset_drive(drive)
  wait(3)
end

local function compare_file(name, disk)
  local got, size = cbm.load_disk(name)
  local bad = 0
  for i, x in ipairs(cbm.all) do
    if not got or got[i] ~= disk[i] then
      bad = bad + 1
      note("track %d sector %d is different", x[1], x[2])
    end
  end
  check(bad == 0, "%d of %d sectors match in the saved %s of %d bytes",
        #cbm.all - bad, #cbm.all, name, size)
end

local MAX_SECTORS                       -- MAX_DATA in sectors

local function read_caps()
  local f = request(TYPE.GET_CAPS)
  MAX_SECTORS = string.unpack(">I4", f.payload, 53) // 256
  return f
end

-- ---------------------------------------------------------------------------
-- The runs
-- ---------------------------------------------------------------------------

-- A C64's border, which has a colour for each activity while the screen is off.
local BLACK, RED, GREEN, BLUE, YELLOW, GREY = 0, 2, 5, 6, 7, 12
local function check_border(name, colour)
  if not IS_C64 then return end
  local now_is = mem:read_u8(0xD020) & 15
  check(now_is == colour, "the border is %s", name)
end

local labels
local function label(name)
  if not labels then
    labels = {}
    for line in io.lines(env("CBM_LABELS")) do
      local at, n = line:match("^al (%x+) %.(.+)$")
      if at then labels[n] = tonumber(at, 16) end
    end
  end
  return assert(labels[name], name)
end

local SCR_WHICH = 0x0E                   -- scr_which in dm_display.s, on both machines

local runs = {}

-- Whether the ROM has its own drive code, whether the drive's DOS compares test data, and
-- whether the ROM copies and has the test patterns.  Any other drive has it read back.
local HELPED, COMPARES, PATTERNS = false, false, false

-- A run that is switched off fails, so that it isn't taken for one that passed.
local function off() check(false, "this run is switched off") end
local BACK = IS_C64 and 0x200 or 0x110

-- As halt_drive and reset_drive in cbm.lua: a run of NOPs, a loop, and then a jump through the reset vector.  A
-- C64's reset also makes its processor port input, which switches the ROMs in.  The vector is in one.
local function stop_computer()
  for a = 0x3D00, 0x3DEF do mem:write_u8(a, 0xEA) end
  local code = { 0x78, 0x4C, 0xF1, 0x3D, 0x6C, 0xFC, 0xFF }
  if IS_C64 then table.move({ 0xA9, 0x00, 0x85, 0x00, 0x6C, 0xFC, 0xFF }, 1, 7, 5, code) end
  for i, b in ipairs(code) do mem:write_u8(0x3DEF + i, b) end
  cpu.state["PC"].value = 0x3D80
end
local function reset_computer()
  local pc = cpu.state["PC"]
  stop_computer()
  for _ = 1, 100 do
    coroutine.yield()
    if pc.value >= 0x3DF0 and pc.value <= 0x3DF4 then mem:write_u8(0x3DF2, 0xF4) return end
    pc.value = 0x3D80
  end
  error("the computer's processor didn't stop")
end

-- Frames, the session and requests that don't use a drive.  There is no drive.
function runs.session()
  device.deaf = true
  while not on_screen("One ROM not found") and now() < 30 do coroutine.yield() end
  wait(0.1)
  check_screen("One ROM not found")
  check_lit("without One ROM")
  device.deaf = false
  while device.stats.sessions == 0 do coroutine.yield() end
  local opened = now()
  while not on_screen("Not connected") and now() < opened + 3 do coroutine.yield() end
  check_lit("before the first request")
  check_screen("Disk Manager")
  check_screen("Not connected")
  check_drives()

  print("no session")
  expect("NOP", "NO_SESSION", TYPE.NOP)
  expect("READ", "NO_SESSION", TYPE.READ, range(8, { track = 1, sector = 0, count = 1 }))
  expect("FLUSH", "UNKNOWN_COMMAND", TYPE.FLUSH, ("\0"):rep(20))
  expect("BYE", "OK", TYPE.BYE, "\1" .. ("\0"):rep(3) .. (" "):rep(40))
  local f = expect("HELLO from version 2.0", "BAD_VERSION", TYPE.HELLO, "\2\0\0\0")
  check(f.payload:sub(1, 4) == "\1\0\0\0", "the ROM's version is 1.0")
  expect("NOP", "NO_SESSION", TYPE.NOP)
  expect("a HELLO too short", "BAD_REQUEST", TYPE.HELLO, "")

  print("a session")
  f = hello()
  local name = IS_C64 and "C64" or "VIC-20"
  check(f.payload == "\1\0\0\0" .. name .. (" "):rep(16 - #name),
        "MACHINE is \"%s\"", f.payload:sub(5))
  wait(0.1)
  check_screen("Connected")
  f = expect("NOP", "OK", TYPE.NOP, "", { timeout = 1 })
  f = expect("NOP with 256 bytes it doesn't use", "OK", TYPE.NOP, ("x"):rep(256))
  f = expect("GET_CAPABILITIES", "OK", TYPE.GET_CAPS)
  local set = {}
  for n = 0, 127 do if client.bit(f.payload, n) then set[#set + 1] = n end end
  local commands = "1 2 3 4 5 9 10 11 12 13 14 15 16 18 19 20 21 22 23"
  check(table.concat(set, " ") == commands,
        "commands %s", table.concat(set, " "))
  set = {}
  for n = 0, 255 do
    if client.bit(f.payload:sub(17), n) then set[#set + 1] = n end
  end
  check(table.concat(set, " ") == "2", "notifications %s", table.concat(set, " "))
  local max_count, max_data = string.unpack(">I4I4", f.payload, 49)
  check(#f.payload == 56 and max_count >= 40 and max_data >= 256
        and max_data % 256 == 0, "MAX_COUNT %d, MAX_DATA %d", max_count, max_data)
  expect("FLUSH", "UNKNOWN_COMMAND", TYPE.FLUSH, ("\0"):rep(40))
  expect("FORMAT_TRACK", "NO_DRIVE", TYPE.FORMAT_TRACK,
         ("\0"):rep(40))
  f = expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  check(f.payload == "", "no drives")
  expect("IDENTIFY", "NO_DRIVE", TYPE.IDENTIFY, "\8\0\0\0")
  expect("READ", "NO_DRIVE", TYPE.READ, range(8, { track = 1, sector = 0, count = 1 }))

  print("bad frames")
  local good = client.frame(TYPE.NOP, 0x1234, "")
  local function send(what, s, want)
    client.seq = 0x1234
    device.receive(s)
    f = client.response(3)
    if want then
      check(f and f.status == STATUS[want] and f.seq == 0x1234, "%s: %s", what,
            f and client.status_name(f.status) or "no response")
    else
      check(f == nil, "%s: no response", what)
    end
  end
  send("bytes before a frame", "\xA5\xA5junk\xA5" .. good, "OK")
  send("a wrong HCRC", good:sub(1, 15) .. "\0")
  local h = "\xA5\2\x12\x35\0\0\0\3" .. ("\0"):rep(6)
  send("a header cut short", good:sub(1, 9))
  good = client.frame(TYPE.NOP, 0x1234, ("y"):rep(20))
  send("a wrong PCRC", good:sub(1, -2) .. string.char(good:byte(-1) ~ 1), "BAD_FRAME")
  send("the same frame, correct", good, "OK")
  send("a payload cut short", client.frame(TYPE.NOP, 0x1236, ("y"):rep(20)):sub(1, 30))
  send("a type that isn't a request", client.frame(0x81, 0x1234, "abcd"))
  send("a notification", client.frame(0xFF, 0x1234, ""))
  -- A request inside a rejected payload is never executed.
  local inside = client.frame(TYPE.BYE, 0x9999, "\1" .. ("\0"):rep(43))
  local outer = client.frame(TYPE.NOP, 0x1234, inside)
  client.seq = 0x1234
  device.receive(outer:sub(1, -2) .. string.char(outer:byte(-1) ~ 1))
  f = client.response(3)
  check(f and f.status == STATUS.BAD_FRAME, "a bad payload with a BYE in it: BAD_FRAME")
  f = client.response(2)
  check(f == nil, "the BYE isn't executed")

  print("a request that is too long")
  local long = client.frame(TYPE.WRITE, 0x1234, ("\xA5\9"):rep(32766))
  device.receive(long)
  f = client.response(3)
  check(f and f.status == STATUS.BAD_REQUEST, "65532 bytes: %s",
        f and client.status_name(f.status) or "no response")
  f = client.response(10)
  check(f == nil, "its payload isn't searched for frames")
  expect("NOP after it", "OK", TYPE.NOP)
  local cut = client.frame(TYPE.WRITE, 0x1235, ("z"):rep(60000)):sub(1, 1000)
  device.receive(cut)
  f = client.response(3)
  check(f and f.status == STATUS.BAD_REQUEST, "60000 bytes, cut short: BAD_REQUEST")
  wait(2)
  expect("NOP after it", "OK", TYPE.NOP)

  print("retransmission")
  f = expect("GET_CAPABILITIES", "OK", TYPE.GET_CAPS)
  local again = request(TYPE.GET_CAPS, "", { seq = client.seq })
  check(again.raw == f.raw, "the same response is sent again")
  hello()
  expect("a new session's first NOP, with HELLO's SEQ", "OK", TYPE.NOP, "",
         { seq = client.seq })

  print("a full pipe")
  device.full = true
  device.receive(client.frame(TYPE.NOP, 0x2222, ""))
  f = client.response(3)
  check(f == nil, "no response while the pipe is full")
  device.full = false
  f = request(TYPE.NOP, "", { seq = 0x2222 })
  check(f.status == STATUS.OK, "the retransmission: %s", client.status_name(f.status))

  print("One ROM restarts")
  local sessions = device.stats.sessions
  device.restart()
  wait(2)
  check(device.stats.sessions > sessions, "the ROM opens the RBCP session again")
  expect("NOP", "OK", TYPE.NOP)

  print("ending the session")
  for _ = 1, 25 do wait(1) request(TYPE.NOP) end
  expect("NOP after 25 s of NOPs", "OK", TYPE.NOP)
  wait(28)
  expect("NOP 28 s later", "OK", TYPE.NOP)
  local last = now()
  while not on_screen("Not connected") and now() - last < 40 do
    coroutine.yield()
  end
  check(now() - last >= 29.9 and now() - last < 34,
        "the session closes %.1f s after the last request", now() - last)
  expect("NOP", "NO_SESSION", TYPE.NOP)
  hello()
  expect("BYE", "OK", TYPE.BYE, "\1" .. ("\0"):rep(3) .. (" "):rep(40))
  expect("NOP", "NO_SESSION", TYPE.NOP)
end

-- Drives 8 and 9: finding them, commands and copying.
function runs.drives()
  local f = connect()
  local function entries(p)
    local t = {}
    while #p > 0 do
      local len, drive, type, addressing = string.unpack(">I2BBB", p)
      t[#t + 1] = { drive = drive, type = type, addressing = addressing,
                    name = p:sub(9, 24), commands = p:sub(25, 40),
                    generators = p:sub(41, 72), len = len }
      p = p:sub(len + 1)
    end
    return t
  end
  if f.status ~= STATUS.OK then return end
  local e = entries(f.payload)
  check(#e == 2 and e[1].drive == 8 and e[2].drive == 9, "%d drives", #e)
  for _, d in ipairs(e) do
    local set = {}
    for n = 0, 127 do if client.bit(d.commands, n) then set[#set + 1] = n end end
    check(d.len == 72 and d.type == 3 and d.addressing == 2
          and d.name == d.drive .. (" "):rep(15)
          and table.concat(set, " ") == "3 4 5 15 22 23"
          and d.generators == ("\0"):rep(32),
          "drive \"%s\", commands %s", d.name, table.concat(set, " "))
  end
  f = expect("LIST_DRIVES from 9", "OK", TYPE.LIST_DRIVES, "\9\0\0\0")
  check(#entries(f.payload) == 1, "one entry")
  f = expect("LIST_DRIVES from 10", "OK", TYPE.LIST_DRIVES, "\10\0\0\0")
  check(f.payload == "", "no entries")
  check_drives(8, 9)

  for n = 8, 9 do
    f = expect("IDENTIFY " .. n, "OK", TYPE.IDENTIFY, string.char(n, 0, 0, 0))
    local p = f.payload
    local cylinders = HELPED and 35 or 0
    check(#p == 88 and p:sub(1, 20) == "\3\1\1\0" .. ("\0"):rep(13) .. string.char(cylinders) .. "\0\0"
          and p:sub(61) == (" "):rep(28), "the fields")
    check(p:sub(21, 60) == dos_message("00,00") .. (" "):rep(40 - #dos_message("00,00")),
          "MODEL is \"%s\"", p:sub(21, 60))
  end
  expect("IDENTIFY 10", "NO_DRIVE", TYPE.IDENTIFY, "\10\0\0\0")
  expect("IDENTIFY 255", "NO_DRIVE", TYPE.IDENTIFY, "\255\0\0\0")

  print("drive commands")
  local from, to = cbm.random_disk("FR"), cbm.random_disk("TO")
  local bad, source = { 3, 20 }, "from.g64"
  if cbm.layout() == "d64" then
    cbm.save_g64(source, from, "FR", { [2] = { [3] = 23, [20] = 20 } })
  else                                  -- MAME has no format for a bad sector
    bad, source = {}, image"from"
    cbm.save_disk(source, from)
  end
  cbm.save_disk(image"to", to)
  insert(8, source)
  insert(9, image"to")
  f = expect("M-R", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "M-R\0\xC1\4"))
  local dmem, want = cbm.drive_cpu(8).spaces["program"], ""
  for i = 0, 3 do want = want .. string.char(dmem:read_u8(0xC100 + i)) end
  check(client.reply(f) == want .. "\r" and #f.payload == 12, "4 bytes and a return")
  f = expect("M-R of 256", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "M-R\0\xC1\0"))
  check(#client.reply(f) == 256, "%d bytes", #client.reply(f))
  -- The client looks for a changed disk with this.  It is 0 once I0 has read the disk.
  local changed = cbm.layout() == "d81" and 0x25 or 0x1C
  f = expect("M-R of a byte that is 0", "OK", TYPE.DRIVE_COMMAND,
             client.drive_command(8, "M-R" .. string.char(changed, 0, 1)))
  check(client.reply(f) == "\0\r", "the reply has the byte")
  f = expect("a bad command", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "XYZ"))
  check(client.reply(f) == "31,SYNTAX ERROR,00,00\r", "reply: %s", client.reply(f):sub(1, -2))
  expect("no command", "BAD_REQUEST", TYPE.DRIVE_COMMAND, client.drive_command(8, ""))
  expect("a TIMEOUT of 0", "BAD_REQUEST", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0", 0))
  expect("COMMAND_LEN past the end", "BAD_REQUEST", TYPE.DRIVE_COMMAND,
         "\8\0\0\1\0\9\0\0I0\0\0")
  expect("drive 10", "NO_DRIVE", TYPE.DRIVE_COMMAND, client.drive_command(10, "I0"))
  local one = { track = 1, sector = 0, count = 1 }
  read_check("READ after the commands", 8, one, from)
  f = expect("UJ, which resets the drive", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "UJ"))
  check(client.reply(f) == dos_message("00,00") .. "\r", "reply: %s",
        client.reply(f):sub(1, -2))
  read_check("READ after the reset", 8, one, from)

if PATTERNS then
  print("copying")
  local n = cbm.sectors_in(2)
  f = expect("COPY_TRACK 2 to 5", "OK", TYPE.COPY_TRACK,
             range(8, { track = 2, sector = 0, count = n, option = 9 })
             .. client.address(5, 0))
  local data = {}
  for i = 0, n - 1 do data[i] = disk_sectors(from, { track = 2, sector = i, count = 1 }) end
  local unreadable = 0
  for _, x in ipairs(bad) do
    data[x] = ("\0"):rep(256)
    unreadable = unreadable | 1 << x
  end
  set_sectors(to, { track = 5, sector = 0, count = n }, table.concat(data, "", 0, n - 1))
  local none = ("\0"):rep(#bitmap(n))
  check(f.payload == "\0\0\0\0" .. string.pack("<I" .. #none, unreadable) .. none,
        "%d sectors are UNREADABLE", #bad)
  check(#client.progress >= 5, "%d PROGRESS, the last %d of %d", #client.progress,
        string.unpack(">I4I4", client.progress[#client.progress].payload, 5))
  f = expect("COPY_TRACK of 3 sectors", "OK", TYPE.COPY_TRACK,
             range(8, { track = 18, sector = 2, count = 3, option = 9 })
             .. client.address(35, 10))
  check_border("yellow", YELLOW)
  set_sectors(to, { track = 35, sector = 10, count = 3 },
              disk_sectors(from, { track = 18, sector = 2, count = 3 }))
  f = expect("from drive 10", "NO_DRIVE", TYPE.COPY_TRACK,
             range(10, { track = 1, sector = 0, count = 1, option = 9 })
             .. client.address(1, 0))
  check(f.payload == "\0\0\0\0", "FAILED is 0")
  f = expect("to drive 10", "NO_DRIVE", TYPE.COPY_TRACK,
             range(8, { track = 1, sector = 0, count = 1, option = 10 })
             .. client.address(1, 0))
  check(f.payload == "\1\0\0\0", "FAILED is 1")
  f = expect("to side 1", "OUT_OF_RANGE", TYPE.COPY_TRACK,
             range(8, { track = 1, sector = 0, count = 1, option = 9 })
             .. client.address(1, 0, 1))
  check(f.payload == "\1\0\0\0", "FAILED is 1")
  local past = cbm.tracks() + 1
  f = expect_failure("to track " .. past, "DRIVE_ERROR",
             string.format("66,ILLEGAL TRACK OR SECTOR,%02d,00", past),
             TYPE.COPY_TRACK, range(8, { track = 1, sector = 0, count = 1, option = 9 })
             .. client.address(cbm.tracks() + 1, 0))
  check(f.failed == 1, "FAILED is %d", f.failed)
  check_error()
end
  eject(9)
  compare_file(image"to", to)

  print("a drive that stops answering")
  cbm.halt_drive(9)
  expect_failure("DRIVE_COMMAND with 5 s", "DRIVE_TIMEOUT", "", TYPE.DRIVE_COMMAND,
                 client.drive_command(9, "I0", 5))
  check_error()
  expect_failure("READ", "DRIVE_TIMEOUT", "", TYPE.READ, range(9, one))
  check(#client.progress >= 8, "%d PROGRESS while it waited", #client.progress)
  print_screen()
end

-- Loads the module in DM_MODULE as or-dm would.  Returns true if it's loaded.
local load_helper

-- Four drives, one of which stops answering.  It holds the bus, so none of them can answer.  CBM_OP is the
-- modules that are loaded: 3 is the three in waits.s, and helper is the drive code.
function runs.hung()
  local op = env("CBM_OP")
  STATUS.BAD_MODULE = 9
  local f, listed = connect(), 0
  while #f.payload > 0 do               -- a VIC-20 has memory for three entries in a response
    listed = listed + #f.payload // 72
    local last = f.payload:byte(#f.payload - 72 + 3)
    f = expect("LIST_DRIVES from " .. last + 1, "OK", TYPE.LIST_DRIVES, string.char(last + 1, 0, 0, 0))
  end
  check(listed == 4, "%d drives", listed)
  if op == "3" then
    for l in io.lines(env("DM_MODULE")) do
      local b = l:gsub("..", function (x) return string.char(tonumber(x, 16)) end)
      expect(#b > 60 and "MODULE_WRITE" or "MODULE_START", "OK", #b > 60 and 0x12 or 0x13, b)
    end
  elseif op == "helper" then
    if not load_helper() then return end
    local disk = cbm.random_disk("HU")
    cbm.save_disk(image"hung", disk)
    for d = 8, 11 do                    -- the drive code is then in each
      expect("IDENTIFY", "OK", TYPE.IDENTIFY, string.char(d, 0, 0, 0))
      insert(d, image"hung")
      read_check("READ from " .. d, d, { track = 5, sector = 0, count = 3 }, disk)
    end
  end
  if op then
    local list = expect("MODULE_LIST", "OK", 0x14, "\0\0\0\0").payload
    check((#list - 12) // 44 == (op == "3" and 3 or 1), "%d modules are loaded", (#list - 12) // 44)
  end
  cbm.halt_drive(10)
  local one = { track = 1, sector = 0, count = 1 }
  expect_failure("READ from another", "DRIVE_TIMEOUT", "", TYPE.READ, range(8, one))
  local at = 0x0300
  f = expect("SUSPEND", "OK", TYPE.SUSPEND,
             client.suspend { mode = 0, slot = 0, offset = at, resume = "RESUME!!",
                              reboot = "REBOOT!!", restore = device.read(at, 8) },
             { timeout = 20 })
  check(f.time < 10, "it took %.1f s, and the client waits 10", f.time)
  if not IS_C64 then                    -- the wait and SUSPEND's variables are both in zero page
    local mode, slot = mem:read_u8(label"susp_mode"), mem:read_u8(label"susp_slot")
    check(mode == 0 and slot == 0, "SUSPEND has mode %d and slot %d, as it was sent", mode, slot)
  end
end

-- The order the ROM does a request's sectors in.  A wrong one still reads and
-- writes the right data, but takes longer.
local DOS_SECTOR = 0xC8                 -- CONFIG_CBM_ZP_BASE + 9
local order
dm_sector_tap = mem:install_write_tap(DOS_SECTOR, DOS_SECTOR, "sector",
  function (_, data)
    if order and order[#order] ~= data then order[#order + 1] = data end
  end)

local function check_order(what, setting, sectors, type, payload)
  local fraction
  for line in io.lines(env("CBM_CONFIG")) do
    fraction = fraction or line:match("^CONFIG_DRV_STEP_" .. setting .. "%s*=%s*(%d+)")
  end
  local step = tonumber(fraction) * sectors // 256 + 1
  if sectors > 21 then step = 1 end     -- a 1581
  order = {}
  expect(what, "OK", type, payload)
  if HELPED then                        -- the drive helper has its own order, in the drive
    -- The request's first sector is stored first.  One that fails three times is written
    -- with the drive's DOS.  MAME's 1541 often loses a bit as it writes: in
    -- src/devices/machine/64h156.cpp, live_sync runs live_run with a limit, and
    -- write_next_bit then drops the bit that doesn't fit before it.
    local by_dos = #order - 1
    check(order[1] == 0 and by_dos < (what:find("^WRITE") and sectors or 1),
          "sectors done with the drive's DOS: %d", by_dos)
    order = nil
    return
  end
  local seen, done, at = {}, {}, 0
  for i = 1, sectors do
    while done[at] do at = (at + 1) % sectors end
    seen[i], done[at] = at, true
    at = (at + step) % sectors
  end
  -- The drive code sets it back to the first sector at the end.
  local got = table.concat(order, " ", 1, math.min(#order, sectors))
  order = nil
  check(got == table.concat(seen, " "), "in steps of %d", step)
end

-- The SEED and MASK of the test pattern.
local seed, mask = 0x12345678, 0xFFFF0000

-- Reading and writing on drive 8.
function runs.sectors()
  connect()
  read_caps()
  local disk = cbm.random_disk("AB")
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  local n = math.min(MAX_SECTORS, cbm.sectors_in(1))
  local last = { track = cbm.tracks(), sector = cbm.sectors_in(cbm.tracks()) - 1, count = 1 }
  read_check("READ 1 sector", 8, { track = 1, sector = 0, count = 1 }, disk)
  read_check("READ the last sector", 8, last, disk)
  for _, t in ipairs { 1, 18, 25, cbm.tracks() } do
    local count = math.min(MAX_SECTORS, cbm.sectors_in(t))
    local f = read_check("READ track " .. t, 8, { track = t, sector = 0, count = count }, disk)
    -- One every 2 s, or later while a sector is being read.  With the drive helper a track
    -- takes less than that.
    check(#client.progress >= f.time // 4, "%d PROGRESS in %.1f s", #client.progress, f.time)
  end
  if n > 1 then
    read_check("READ sectors 5 to 9", 8, { track = 3, sector = 5, count = math.min(5, MAX_SECTORS) }, disk)
  end

  print("writing")
  for _, r in ipairs { { track = 1, sector = 0, count = n },
                       { track = 24, sector = 7, count = math.min(n, 5) },
                       last } do
    local data = {}
    for i = 1, r.count do data[i] = cbm.random_sector() end
    data = table.concat(data)
    expect("WRITE track " .. r.track, "OK", TYPE.WRITE, range(8, r) .. data)
    set_sectors(disk, r, data)
    read_check("READ it back", 8, r, disk)
  end

  -- A retransmitted WRITE isn't executed again.
  local r = { track = 7, sector = 7, count = 1 }
  local first, second = cbm.random_sector(), cbm.random_sector()
  expect("WRITE", "OK", TYPE.WRITE, range(8, r) .. first)
  local f = request(TYPE.WRITE, range(8, r) .. first, { seq = client.seq })
  check(f.status == STATUS.OK and f.time < 0.3, "its retransmission: %s in %.2f s",
        client.status_name(f.status), f.time)
  f = request(TYPE.WRITE, range(8, r) .. second, { seq = client.seq })
  check(f.status == STATUS.OK, "other data with the same SEQ")
  set_sectors(disk, r, first)
  read_check("the disk has the first data", 8, r, disk)
  f = expect("a READ", "OK", TYPE.READ, range(8, r))
  local again = request(TYPE.READ, range(8, r), { seq = client.seq })
  check(again.raw == f.raw and again.time < 0.3, "its retransmission: the same in %.2f s",
        again.time)

  print("requests that aren't allowed")
  local ok = { track = 1, sector = 0, count = 1 }
  local function bad(what, status, change, type, tail)
    local t = {}
    for k, v in pairs(ok) do t[k] = v end
    for k, v in pairs(change) do t[k] = v end
    expect(what, status, type or TYPE.READ, range(t.drive or 8, t) .. (tail or ""))
  end
  bad("COUNT 0", "BAD_REQUEST", { count = 0 })
  bad("COUNT over MAX_DATA", "BAD_REQUEST", { count = MAX_SECTORS + 1 })
  bad("COUNT 65537", "BAD_REQUEST", { count = 65537 })
  bad("SECTOR_SIZE 512", "BAD_REQUEST", { size = 512 })
  bad("TRACK 256", "OUT_OF_RANGE", { track = 256 })
  bad("SIDE 1", "OUT_OF_RANGE", { side = 1 })
  bad("DRIVE_NUMBER 1", "OUT_OF_RANGE", { number = 1 })
  bad("SECTOR 256", "OUT_OF_RANGE", { sector = 256 })
  bad("drive 9", "NO_DRIVE", { drive = 9, count = 0 })
  expect("READ too short", "BAD_REQUEST", TYPE.READ, range(9, ok):sub(1, 12))
  bad("WRITE without its data", "BAD_REQUEST", { drive = 9 }, TYPE.WRITE, ("a"):rep(252))
if PATTERNS then
  local t = client.test_request(8, ok, seed, mask)
  expect("SEED 0", "BAD_REQUEST", TYPE.WRITE_TEST, client.test_request(8, ok, 0, mask))
  expect("GENERATOR 1", "UNSUPPORTED", TYPE.WRITE_TEST,
         client.test_request(8, { track = 1, sector = 0, count = 1, option = 1 }, seed, mask))
  expect("PARAMS cut short", "BAD_REQUEST", TYPE.WRITE_TEST, t:sub(1, -5))
  expect("COUNT over MAX_COUNT", "BAD_REQUEST", TYPE.WRITE_TEST,
         client.test_request(8, { track = 1, sector = 0, count = 65 }, seed, mask))
end

  eject(8)
  compare_file(image"main", disk)
end

-- A C64 with a cartridge, whose ROM is read in place of the RAM at $8000.
function runs.cartridge()
  local big = env("CBM_OP") == "16"
  if hidden then                        -- One ROM's command page is under the cartridge
    while not on_screen("One ROM not found") and now() < 30 do coroutine.yield() end
    check_screen("One ROM not found")
    return
  end
  connect()
  read_caps()
  local function has(at)                -- the ROM switches it out while it draws
    for _ = 1, 50 do
      if mem:read_u8(at) == 0x5A then return true end
      coroutine.yield()
    end
  end
  check(has(0x8000) and has(0x9FFF), "the cartridge is at $8000")
  if big then check(has(0xA000) and has(0xBFFF), "and at $A000") end
  check(MAX_SECTORS >= 21, "MAX_DATA is %d sectors", MAX_SECTORS)
  local from, to = cbm.random_disk("AB"), cbm.random_disk("CD")
  cbm.save_disk(image"from", from)
  cbm.save_disk(image"to", to)
  insert(8, image"from")
  insert(9, image"to")

  -- A whole track, in as few requests as MAX_DATA allows.
  local function parts(t)
    local list, n = {}, cbm.sectors_in(t)
    for s = 0, n - 1, MAX_SECTORS do
      list[#list + 1] = { track = t, sector = s, count = math.min(MAX_SECTORS, n - s) }
    end
    return list
  end
  for _, t in ipairs { 1, 18, cbm.tracks() } do
    for _, r in ipairs(parts(t)) do read_check("READ track " .. t, 8, r, from) end
  end

  for _, r in ipairs(parts(2)) do
    local data = {}
    for i = 1, r.count do data[i] = cbm.random_sector() end
    data = table.concat(data)
    expect("WRITE track 2", "OK", TYPE.WRITE, range(8, r) .. data)
    set_sectors(from, r, data)
    read_check("READ it back", 8, r, from)
  end

if PATTERNS then
  local n = cbm.sectors_in(3)
  local whole = { track = 3, sector = 0, count = n, option = 9 }
  local f = expect("COPY_TRACK 3 to 5", "OK", TYPE.COPY_TRACK, range(8, whole) .. client.address(5, 0))
  check(f.payload == ("\0"):rep(4 + 2 * #bitmap(n)), "every sector is copied")
  set_sectors(to, { track = 5, sector = 0, count = n }, disk_sectors(from, whole))

  whole = { track = 10, sector = 0, count = n }
  f = expect("WRITE_TEST_PATTERN", "OK", TYPE.WRITE_TEST, client.test_request(9, whole, seed, mask))
  check(f.payload == ("\0"):rep(4 + #bitmap(n)), "every sector is written")
  set_sectors(to, whole, client.pattern(seed, mask):rep(n))
  f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, client.test_request(9, whole, seed, mask))
  check(f.payload == ("\0"):rep(4 + 2 * #bitmap(n)), "every sector is the same")
end

  eject(8)
  eject(9)
  compare_file(image"from", from)
  compare_file(image"to", to)
end

-- FORMAT_TRACK on drive 8, and the tracks after 35, which only the drive helper reaches.
function runs.format()
  connect()
  local disk, name = cbm.random_disk("FT"), "format.g64"
  if cbm.layout() == "d64" then
    cbm.save_g64(name, disk, "FT", {})
  else
    name = image"format"
    cbm.save_disk(name, disk)
  end
  insert(8, name)
  local function format(what, status, r, id)
    return expect(what, status, TYPE.FORMAT_TRACK, range(8, r) .. (id or "FT") .. "\0\0")
  end
  local function whole(t) return { track = t, sector = 0, count = t > 35 and 17 or cbm.sectors_in(t) } end
  if not HELPED then
    format("FORMAT_TRACK", "UNSUPPORTED", whole(1))
    return
  end
  expect("I0", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
  for _, t in ipairs { 2, 17, 24, 30, 35 } do
    local f = format("FORMAT_TRACK " .. t, "OK", whole(t))
    check(f.payload == ("\0"):rep(4), "no retries")
    f = expect("READ track " .. t, "OK", TYPE.READ, range(8, whole(t)))
    check(f.payload == ("\0"):rep(whole(t).count * 256), "every byte is 0")
  end
  read_check("READ the track before", 8, whole(16), disk)

  print("requests that aren't allowed")
  format("one sector fewer", "BAD_REQUEST", { track = 1, sector = 0, count = 20 })
  format("from sector 1", "BAD_REQUEST", { track = 18, sector = 1, count = 19 })
  local two_sided = cbm.DOS:match("1571$")
  format("track 0", "OUT_OF_RANGE", { track = 0, sector = 0, count = 21 })
  format("past the last track", "OUT_OF_RANGE",
         { track = two_sided and 71 or 41, sector = 0, count = 17 })
  if two_sided then return end

  print("tracks 36 to 40")
  local f = expect_failure("READ track 36", "DRIVE_ERROR", "66,", TYPE.READ, range(8, whole(36)))
  for _, t in ipairs { 36, 40 } do
    format("FORMAT_TRACK " .. t, "OK", whole(t))
    local data = client.pattern(seed + t, mask):rep(17)
    expect("WRITE track " .. t, "OK", TYPE.WRITE, range(8, whole(t)) .. data)
    f = expect("READ track " .. t, "OK", TYPE.READ, range(8, whole(t)))
    check(f.payload == data, "it is what was written")
  end
end

-- The test patterns on drive 8.
function runs.patterns()
  if not PATTERNS then return off() end
  connect()
  read_caps()
  local disk = cbm.random_disk("AB")
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  local pattern = client.pattern(seed, mask)
  local n = cbm.sectors_in(10)
  local r = { track = 10, sector = 0, count = n }
  local f = expect("WRITE_TEST_PATTERN", "OK", TYPE.WRITE_TEST, client.test_request(8, r, seed, mask))
  check(f.payload == ("\0"):rep(4 + #bitmap(n)), "every sector is written")
  check_border("green", GREEN)
  set_sectors(disk, r, pattern:rep(n))
  read_check("READ one", 8, { track = 10, sector = 20, count = 1 }, disk)
  check_border("blue", BLUE)
  f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, client.test_request(8, r, seed, mask))
  check(f.payload == ("\0"):rep(4 + 2 * #bitmap(n)), "every sector is the same")
  r.track = 11
  f = expect("VERIFY another track", "OK", TYPE.VERIFY_TEST, client.test_request(8, r, seed, mask))
  local tries = COMPARES and 4 or 0     -- more, for a sector that differs
  check(f.payload == string.pack(">I4", n * tries) .. ("\0"):rep(#bitmap(n)) .. bitmap(n),
        "every sector DIFFERS, after %d more tries each", tries)
  r = { track = 10, sector = 4, count = 3 }
  f = expect("VERIFY with another MASK", "OK", TYPE.VERIFY_TEST, client.test_request(8, r, seed, 0))
  check(f.payload == string.pack(">I4", 3 * tries) .. ("\0"):rep(4) .. bitmap(3), "3 sectors DIFFER")

  -- As the first use of the drive after a command, and after the drive was switched
  -- off and on.
  r = { track = 9, sector = 5, count = 2 }
  local request9 = client.test_request(8, r, seed, mask)
  expect("I0", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
  check_border("grey", GREY)
  expect("WRITE_TEST_PATTERN after a command", "OK", TYPE.WRITE_TEST, request9)
  set_sectors(disk, r, pattern:rep(2))
  for n = 5, 6 do read_check("READ sector " .. n, 8, { track = 9, sector = n, count = 1 }, disk) end
  expect("I0", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
  f = expect("VERIFY_TEST_PATTERN after a command", "OK", TYPE.VERIFY_TEST, request9)
  check(f.payload == ("\0"):rep(12), "every sector is the same")
  reset_drive(8)
  f = expect("VERIFY_TEST_PATTERN after a reset", "OK", TYPE.VERIFY_TEST, request9)
  check(f.payload == ("\0"):rep(12), "every sector is the same")
  local data = cbm.random_sector()
  local r9 = { track = 9, sector = 7, count = 1 }
  reset_drive(8)
  expect("WRITE after a reset", "OK", TYPE.WRITE, range(8, r9) .. data)
  check_border("red", RED)
  wait(3)
  check_border("black, with the screen on", BLACK)
  set_sectors(disk, r9, data)
  read_check("READ it", 8, r9, disk)
  reset_drive(8)
  expect("WRITE_TEST_PATTERN after a reset", "OK", TYPE.WRITE_TEST, request9)
  for n = 5, 6 do read_check("READ sector " .. n, 8, { track = 9, sector = n, count = 1 }, disk) end

  -- IDENTIFY resets the drive, and a 1581 has the last sectors in memory for a while.
  data = cbm.random_sector()
  expect("WRITE", "OK", TYPE.WRITE, range(8, r9) .. data)
  set_sectors(disk, r9, data)
  expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  expect("IDENTIFY at once", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  read_check("READ it", 8, r9, disk)

  -- The drive compares sectors without its DOS, so it has to have read the ID of
  -- a disk that was changed.
  eject(8)
  compare_file(image"main", disk)
  local swapped = cbm.random_disk("ZZ")
  n = cbm.sectors_in(14)
  r = { track = 14, sector = 0, count = n }
  set_sectors(swapped, r, pattern:rep(n))
  cbm.save_disk(image"swapped", swapped)
  cbm.images[8]:load(DISKS .. "/" .. image"swapped")
  wait(1)
  f = expect("VERIFY after a disk change", "OK", TYPE.VERIFY_TEST,
             client.test_request(8, r, seed, mask))
  check(f.payload == ("\0"):rep(4 + 2 * #bitmap(n)), "every sector is the same")
  eject(8)
  compare_file(image"swapped", swapped)
end

-- How often drive 8's head is driven against its stop, which can put a 1541 out of
-- alignment.  Once is all a job can take, and only if the drive has read nothing since it
-- was switched on and can't read the disk where the head is.  An error never does.
function runs.head()
  connect()
  if not HELPED then return off() end
  if cbm.two_sided then return end
  local head = assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local function knocks(what, most)
    check(head.knocks <= most, "%s: %d against the stop", what, head.knocks)
    head.knocks = 0
  end
  local function whole(t) return { track = t, sector = 0, count = cbm.sectors_in(t) } end
  local function format(t)
    expect("FORMAT_TRACK " .. t, "OK", TYPE.FORMAT_TRACK, range(8, whole(t)) .. "HD\0\0")
  end
  local function command_fails(text)
    local f = expect(text, "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, text))
    check(client.reply(f):sub(1, 1) == "2", "reply: %s", client.reply(f):sub(1, -2))
  end

  print("an unformatted disk, in a drive that has read nothing")
  cbm.images[8]:create(DISKS .. "/blank.mfi")
  wait(1)
  command_fails("I0")
  expect_failure("READ track 18", "DRIVE_ERROR", "2", TYPE.READ, range(8, whole(18)))
  expect_failure("READ track 1", "DRIVE_ERROR", "2", TYPE.READ, range(8, whole(1)))
  knocks("finding the head, and the errors", 1)
  local data = client.pattern(seed, mask)
  format(18)
  insert(8)                             -- the drive reads the disk's ID
  for t = 1, 3 do
    format(t)
    expect("WRITE track " .. t, "OK", TYPE.WRITE, range(8, whole(t)) .. data:rep(21))
  end
  knocks("formatting 4 tracks and writing 3", 0)
  expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  format(4)
  knocks("the next job", 0)
  eject(8)

  print("a disk with bad sectors")
  local disk = cbm.random_disk("HD")
  cbm.save_g64("bad.g64", disk, "HD", { [1] = { [3] = 23 }, [5] = { [3] = 22 }, [35] = { [3] = 23 } })
  insert(8, "bad.g64")
  for _, t in ipairs { 1, 5, 35 } do
    expect_failure("READ track " .. t, "DRIVE_ERROR", "2", TYPE.READ, range(8, whole(t)))
  end
  expect("UI", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "UI"))
  expect_failure("READ after UI", "DRIVE_ERROR", "2", TYPE.READ, range(8, whole(1)))
  knocks("the errors", 0)
  for t = 33, 35 do
    format(t)
    expect("WRITE track " .. t, "OK", TYPE.WRITE, range(8, whole(t)) .. data:rep(17))
  end
  knocks("formatting and writing 3 tracks", 0)
  check(head.furthest <= 68, "the furthest track is %.1f", 1 + head.furthest / 2)
end

-- Wrong bits on the serial bus while the drive helper sends or receives.  Makes the same
-- line wrong at the same place in two bursts of a block, which an exclusive or doesn't find
-- when the data repeats.  Then holds a line high or low for the rest of a block, and has
-- each sample be the one before it for the rest of a burst.  Those can use up every try,
-- and then the request has to fail: a line held high makes sync marks of the data, which
-- can be written before the check finds it.
function runs.bus()
  connect()
  if not HELPED then return off() end
  local errors, count, blocks = 0, 0, 0
  local kind                            -- "high", "low" or "late", or nil for two wrong bits
  local random = seed
  local processor = cbm.drive_cpu(8)
  local function number(n)
    random = random * 1103515245 + 12345 & 0x7FFFFFFF
    return (random >> 8) % n
  end
  -- A sample is 16 us after the one before it, and a new block is at least 2.5 ms after.
  -- errors is how many blocks in 4 have one, or -1 for one block.
  local function samples(space, port, least, most, lines)
    local last, run, burst, place, line, before = 0, 0, 0, nil, nil, 0
    return space:install_read_tap(port, port, "bus", function (_, data)
      local now = manager.machine.time:as_double() * 1e6
      local gap = now - last
      last = now
      local pc = processor.state["PC"].value
      if gap < least or gap > most or pc < 0x0300 or pc > 0x06FF then
        run, before = 0, data
        if gap > 2500 then burst = 0 end
        return
      end
      run = run + 1
      if run == 4 then
        burst = burst + 1
        if burst == 1 then
          blocks = blocks + 1
          place = (errors == -1 and count == 0 or number(4) < errors) and 8 + number(60)
          line = lines[1 + number(2)]
        end
      end
      local was = before
      before = data
      if not place then return end
      if not kind then
        if run == place and (burst == 2 or burst == 4) then
          count = count + 1
          return data ~ line
        end
      elseif kind == "late" then
        if burst == 2 and run >= place then
          if was ~= data then count = count + 1 end
          return was
        end
      elseif burst >= 2 then
        local held = kind == "high" and data | line or data & ~line
        if held ~= data then count = count + 1 end
        return held
      end
    end)
  end
  local drive = cbm.drive_cpu(8).spaces["program"]
  local taps = { samples(mem, 0xDD00, 14.5, 17.5, { 0x40, 0x80 }),
                 samples(drive, 0x1800, 15.8, 16.2, { 0x01, 0x04 }) }
  local function wrong(n)
    errors, count, blocks = n, 0, 0
  end
  local function whole(t) return { track = t, sector = 0, count = cbm.sectors_in(t) } end
  local function repeats(t)
    return (cbm.random_sector():sub(1, 16):rep(16 * cbm.sectors_in(t)))
  end

  local disk = cbm.random_disk("BU")
  for _, t in ipairs { 3, 20, 33 } do set_sectors(disk, whole(t), repeats(t)) end
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  for _, t in ipairs { 3, 20, 33 } do
    wrong(2)
    read_check("READ track " .. t, 8, whole(t), disk)
    check(count >= 8, "with %d wrong bits in %d blocks", count, blocks)
  end
  for _, t in ipairs { 4, 21, 34 } do
    local data = repeats(t)
    wrong(2)
    expect("WRITE track " .. t, "OK", TYPE.WRITE, range(8, whole(t)) .. data)
    check(count >= 8, "with %d wrong bits in %d blocks", count, blocks)
    wrong(0)
    set_sectors(disk, whole(t), data)
    read_check("READ it back", 8, whole(t), disk)
  end
  local function right_or_fails(what, type, payload)
    local f = request(type, payload)
    local ok = f.status == STATUS.OK
    check(ok or f.status == STATUS.DRIVE_ERROR, "%s: %s, %.2f s, with %d wrong samples in %d blocks",
          what, client.status_name(f.status), f.time, count, blocks)
    check(count >= 8, "the samples were wrong")
    return ok and f
  end
  for _, k in ipairs { "high", "low", "late" } do
    print("samples that are " .. k)
    kind = k
    for _, t in ipairs { 3, 33 } do
      wrong(1)
      local f = right_or_fails("READ track " .. t, TYPE.READ, range(8, whole(t)))
      if f then check(f.payload == disk_sectors(disk, whole(t)), "it matches the disk") end
      local data = repeats(t)
      wrong(1)
      f = right_or_fails("WRITE track " .. t, TYPE.WRITE, range(8, whole(t)) .. data)
      wrong(0)
      set_sectors(disk, whole(t), data)
      if f then
        read_check("READ it back", 8, whole(t), disk)
      else
        expect("WRITE it again", "OK", TYPE.WRITE, range(8, whole(t)) .. data)
      end
    end
  end
  kind = nil
  wrong(-1)
  expect("FORMAT_TRACK 32", "OK", TYPE.FORMAT_TRACK, range(8, whole(32)) .. "BU\0\0")
  check(count == 2, "with %d wrong bits in %d blocks", count, blocks)
  wrong(0)
  set_sectors(disk, whole(32), ("\0"):rep(17 * 256))
  read_check("READ it back", 8, whole(32), disk)
  for _, tap in ipairs(taps) do tap:remove() end
  eject(8)
  compare_file(image"main", disk)
end

-- The order a request's sectors are done in.
function runs.order()
  connect()
  read_caps()
  local disk = cbm.random_disk("AB")
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  for _, t in ipairs { 12, 20, 27, 32 } do
    local count = cbm.sectors_in(t)
    local r = { track = t, sector = 0, count = math.min(count, MAX_SECTORS) }
    check_order("READ track " .. t, "READ", r.count, TYPE.READ, range(8, r))
    check_order("WRITE track " .. t, "WRITE", r.count, TYPE.WRITE,
                range(8, r) .. disk_sectors(disk, r))
    r.count = count
if PATTERNS then
    check_order("WRITE_TEST_PATTERN track " .. t, "BUFFER", count, TYPE.WRITE_TEST,
                client.test_request(8, r, seed, mask))
    check_order("VERIFY_TEST_PATTERN track " .. t, cbm.layout() == "d81" and "READ" or "COMPARE", count, TYPE.VERIFY_TEST,
                client.test_request(8, r, seed, mask))
    set_sectors(disk, r, client.pattern(seed, mask):rep(count))
end
  end
  eject(8)
  compare_file(image"main", disk)
  if not HELPED then return end

  print("sectors that a 1541 wrote, whose last two bytes aren't 0")
  local r, faults = { track = 9, sector = 0, count = 21 }, {}
  for s = 0, 20 do faults[s] = "filler" end
  set_sectors(disk, r, client.pattern(seed, mask):rep(21))
  cbm.save_g64("filler.g64", disk, "AB", { [8] = faults, [9] = faults })
  insert(8, "filler.g64")
  check_order("READ track 8", "READ", 21, TYPE.READ, range(8, { track = 8, sector = 0, count = 21 }))
  read_check("READ it again", 8, { track = 8, sector = 0, count = 21 }, disk)
  check_order("VERIFY_TEST_PATTERN track 9", "COMPARE", 21, TYPE.VERIFY_TEST,
              client.test_request(8, r, seed, mask))
end

-- A two-sided disk in a 1571.  Its second side is tracks 36 to 70.  U0>M1 selects the
-- mode that reads them, which the client sends.
function runs.sides()
  cbm.set_layout("d71")
  connect()
  read_caps()
  local function command(text, limit)
    local f = expect(text, "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, text, limit))
    check(client.reply(f) == "00, OK,00,00\r", "reply: %s", client.reply(f):sub(1, -2))
  end
  local disk = cbm.random_disk("TS")
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  command("U0>M1")
  command("I0")
  local n = math.min(MAX_SECTORS, 21)
  for _, t in ipairs { 1, 35, 36, 53, 70 } do
    read_check("READ track " .. t, 8,
               { track = t, sector = 0, count = math.min(n, cbm.sectors_in(t)) }, disk)
  end

  -- As few sectors as these go through the drive's DOS.
  local function few(t, count)
    local r = { track = t, sector = cbm.sectors_in(t) - count, count = count }
    local data = {}
    for i = 1, count do data[i] = cbm.random_sector() end
    data = table.concat(data)
    expect(string.format("WRITE %d of track %d", count, t), "OK", TYPE.WRITE, range(8, r) .. data)
    set_sectors(disk, r, data)
    read_check("READ it back", 8, r, disk)
  end

  local pattern = client.pattern(seed, mask)
  for _, t in ipairs { 36, 5, 58, 70 } do
    few(t, 1)
    few(t, math.min(MAX_SECTORS, 3))

    local count = cbm.sectors_in(t) - 1
    r = { track = t, sector = 0, count = count }
if PATTERNS then
    local test = client.test_request(8, r, seed, mask)
    local f = expect("WRITE_TEST_PATTERN on track " .. t, "OK", TYPE.WRITE_TEST, test)
    check(f.payload == ("\0"):rep(8), "every sector is written")
    set_sectors(disk, r, pattern:rep(count))
    f = expect("VERIFY_TEST_PATTERN", "OK", TYPE.VERIFY_TEST, test)
    check(f.payload == ("\0"):rep(12), "every sector is the same")
    r = { track = t, sector = count - 1, count = 2 }
    f = expect("VERIFY with a sector that differs", "OK", TYPE.VERIFY_TEST,
               client.test_request(8, r, seed, mask))
    check(f.payload == string.pack(">I4", COMPARES and 4 or 0) .. ("\0"):rep(4) .. "\2\0\0\0",
          "it DIFFERS")
end
  end
  eject(8)
  compare_file(image"main", disk)

  insert(8, image"main")
  command("U0>M0")
  expect_failure("track 36 with one side", "DRIVE_ERROR", "66,ILLEGAL TRACK OR SECTOR,36,00",
                 TYPE.READ, range(8, { track = 36, sector = 0, count = 1 }))
  few(5, 1)
  few(30, math.min(MAX_SECTORS, 3))
  eject(8)
  compare_file(image"main", disk)
end

-- Sectors a drive can't read.  MAME has no disk image for these in a 1581.
function runs.bad_sectors(one)
  print("bad sectors")
  local disk = cbm.random_disk("BS")
  local faults = { [2] = { [3] = 20 }, [3] = { [3] = 22 }, [4] = { [3] = 23 },
                   [7] = { [-1] = 21 } }
  cbm.save_g64("damaged.g64", disk, "BS", faults)
  insert(8, "damaged.g64")
  for t = 2, 4 do
    local e = expect_failure("sector 3 of track " .. t, "DRIVE_ERROR",
                   string.format("%d,READ ERROR,%02d,03", faults[t][3], t),
                   TYPE.READ, range(8, { track = t, sector = 3, count = 1 }))
    check(e.done == 0 and math.abs(e.elapsed / 1000 - e.time) < e.time / 10,
          "ELAPSED_MS is right to 10%%")
  end
  if MAX_SECTORS > 1 then
    local e = expect_failure("sectors 1 to 5 of track 4", "DRIVE_ERROR", "23,READ ERROR",
                   TYPE.READ, range(8, { track = 4, sector = 1, count = 5 }))
    check(e.done <= 2, "DONE is %d", e.done)
  end
if PATTERNS then
  local f = expect("VERIFY_TEST_PATTERN on track 2", "OK", TYPE.VERIFY_TEST,
                   client.test_request(8, { track = 2, sector = 0, count = 21 }, 1, 0))
  -- The drive's DOS tries each sector that differs 4 more times.
  check(f.payload == "\0\0\0" .. (COMPARES and "\84" or "\0") .. "\8\0\0\0\xF7\xFF\x1F\0",
        "sector 3 is UNREADABLE")
  f = expect("WRITE_TEST_PATTERN on track 2", "OK", TYPE.WRITE_TEST,
             client.test_request(8, { track = 2, sector = 0, count = 5 }, 1, 0))
  check(f.payload == "\0\0\0\0\8\0\0\0", "sector 3 is UNWRITTEN")
end
  read_check("a good sector", 8, { track = 3, sector = 4, count = 1 }, disk)
  cbm.images[8]:unload()

  print("a damaged directory sector")
  disk = cbm.random_disk("DD")
  cbm.save_g64("directory.g64", disk, "DD", { [18] = { [0] = 23 } })
  cbm.images[8]:load(DISKS .. "/directory.g64")
  wait(1)
  local f = expect("I0", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
  check(client.reply(f) == "23,READ ERROR,18,00\r", "reply: %s", client.reply(f):sub(1, -2))
  read_check("READ another sector", 8, one, disk)
  cbm.images[8]:unload()
end

-- What a request that can't work ends with: the drive's own error, however many sectors it
-- has, and also when the drive was switched off and on before it.  A program that ends early
-- is a drive that works, so nothing resets the drive.  Its head is driven against its stop
-- once after the drive was switched on, and only if there is no header where the head is.
function runs.errors()
  connect()
  if not HELPED then return off() end
  local head = not cbm.two_sided and assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  -- The reset routine starts at $EAA0.  It reads the ROM for its checksum too, so reads less
  -- than 2 s apart are one reset.
  local resets, last = 0, -9
  dm_reset = cbm.drive_cpu(8).spaces["program"]:install_read_tap(0xEAA0, 0xEAA0, "reset",
    function ()
      if now() - last > 2 then resets = resets + 1 end
      last = now()
    end)
  local data = client.pattern(seed, mask)
  local longest, silent, silent_in, doing = 0, 0

  local function try(what, type, r, message, knocks)
    local text = type == TYPE.READ and "READ" or type == TYPE.WRITE and "WRITE" or "VERIFY"
    text = string.format("%s, %s of %d", what, text, r.count)
    resets = 0
    if head then head.knocks = 0 end
    local e
    local last = now()
    if type == TYPE.VERIFY_TEST then
      e = expect(text, "OK", type, client.test_request(8, r, seed, mask))
    elseif message then
      e = expect_failure(text, "DRIVE_ERROR", message, type,
                         range(8, r) .. (type == TYPE.WRITE and data:rep(r.count) or ""))
    else
      e = expect(text, "OK", type, range(8, r) .. (type == TYPE.WRITE and data:rep(r.count) or ""))
    end
    longest = math.max(longest, e.time)
    local gap = 0
    for _, p in ipairs(client.progress) do gap, last = math.max(gap, p.at - last), p.at end
    gap = math.max(gap, now() - last)
    if gap > silent then silent, silent_in = gap, doing .. ": " .. text end
    check(resets == 0 and (not head or head.knocks == knocks), "%d resets, %d against the stop, not %d",
          resets, head and head.knocks or 0, knocks)
  end

  -- one is the sector that can't be written, and is in each of the requests.  blank returns
  -- true for a track without headers.  A drive that has lost its head there finds it at the
  -- stop, and lost is set if it has in the first request.
  local function kind(what, blank, lost, one, message, others)
    print(what)
    doing = what
    expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
    local n = one.track > 35 and 17 or cbm.sectors_in(one.track)
    for _, off in ipairs { false, true } do
      for _, r in ipairs { one, { track = one.track, sector = one.sector, count = 3 },
                           { track = one.track, sector = 0, count = n } } do
        for _, type in ipairs { TYPE.WRITE, table.unpack(others or {}) } do
          if off then
            reset_drive(8)
            lost = true
          end
          local t = head and 1 + head.at / 2
          try((off and "off and on" or "on") .. (t and ", head on " .. t or ""), type, r, message,
              lost and t and blank(t) and 1 or 0)
          lost = false
        end
      end
    end
  end

  local function every() return true end
  local function none() return false end
  kind("no disk", every, true, { track = 9, sector = 0, count = 1 }, "21,READ ERROR,09,", { TYPE.READ })

  cbm.images[8]:create(DISKS .. "/blank.mfi")
  wait(1)
  kind("an unformatted disk", every, false, { track = 9, sector = 0, count = 1 }, "2",
       { TYPE.READ, TYPE.VERIFY_TEST })
  eject(8)

  local disk = cbm.random_disk("ER")
  cbm.save_disk(image"protected", disk)
  os.execute("chmod 444 '" .. DISKS .. "/" .. image"protected" .. "'")
  insert(8, image"protected")
  kind("a write-protected disk", none, false, { track = 9, sector = 0, count = 1 }, "26, WRITE PROTECT ON,09,")
  eject(8)

  cbm.save_g64("header.g64", disk, "ER", { [9] = { [3] = 20 }, [10] = { [3] = 23 }, [11] = { [-1] = 21 } })
  insert(8, "header.g64")
  local function empty(t) return t == 11 or t > 35 end
  kind("a sector without a header", empty, false, { track = 9, sector = 3, count = 1 }, "20,READ ERROR,09,03")
  kind("a sector whose data is damaged", empty, false, { track = 10, sector = 3, count = 1 })
  read_check("READ it", 8, { track = 10, sector = 3, count = 1 }, { [index[10][3]] = data })
  kind("a track with nothing on it", empty, false, { track = 11, sector = 0, count = 1 }, "21,READ ERROR,11,",
       { TYPE.READ, TYPE.VERIFY_TEST })
  kind("track 36", empty, false, { track = 36, sector = 0, count = 1 }, "66,ILLEGAL TRACK OR SECTOR,36,",
       { TYPE.READ })
  note("the longest took %.1f s, and at most %.1f s passed without PROGRESS, in %s", longest, silent, silent_in)
end

-- The drive is switched off and on while a request is using it, and for a write or a format
-- while it writes to the disk.  The request can end either way, and then the next one works.
-- Its program is gone, and starting that would stop the drive until it is switched off and on
-- again.  Only the track that was being written can be damaged.
function runs.power()
  connect()
  if not HELPED then return off() end
  local head = not cbm.two_sided and assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local disk = cbm.random_disk("PW")
  -- MAME writes the file when the drive's motor stops.  For a D64 it never ends if there is
  -- half a format on a track.
  cbm.save_g64("power.g64", disk, "PW", {})
  insert(8, "power.g64")
  local space = cbm.drive_cpu(8).spaces["program"]
  local function writes() return space:read_u8(0x1C0C) & 0xE0 == 0xC0 end

  -- The time to switch, from the start of the request and then from when the drive next
  -- starts to write.
  local at, into, switched
  local function switch(pause)
    switched = into and (writes() and "while it writes" or "NOT while it writes") or "off"
    cbm.reset_drive(8, pause)
  end
  dm_gate = space:install_write_tap(0x1C0C, 0x1C0C, "gate", function (_, value)
    if not into or switched or not at or now() < at or value & 0xE0 ~= 0xC0 then return end
    at = nil
    coroutine.wrap(function ()
      emu.wait(into)
      switch(function () emu.wait(0.0005) end)
    end)()
  end)

  local longest = 0
  local function whole(t) return { track = t, sector = 0, count = cbm.sectors_in(t) } end
  for _, op in ipairs { "READ", "WRITE", "VERIFY_TEST", "FORMAT_TRACK" } do
    print(op)
    for i = 1, 6 do
      local before, r = whole(op == "FORMAT_TRACK" and 35 or 10 + i), whole(20 + i)
      local data
      local function payload(r)
        data = {}
        for n = 1, r.count do data[n] = op == "FORMAT_TRACK" and ("\0"):rep(256) or cbm.random_sector() end
        data = table.concat(data)
        if op == "READ" then return range(8, r) end
        if op == "WRITE" then return range(8, r) .. data end
        if op == "VERIFY_TEST" then return client.test_request(8, r, seed, mask) end
        return range(8, r) .. "PW\0\0"
      end
      local changes = op == "WRITE" or op == "FORMAT_TRACK"
      -- The program is in the drive.
      at, switched, into = nil, nil, nil
      expect("the program", "OK", TYPE[op], payload(before))
      if changes then set_sectors(disk, before, data) end
      if head then head.knocks = 0 end
      local after = op == "FORMAT_TRACK" and 0 or ({ 0.2, 0.6, 1.0, 1.4, 1.7, 1.9 })[i]
      -- A sector's write takes 9 ms, and a format's about 400.
      if changes then into = op == "WRITE" and 0.0014 * i or 0.07 * i - 0.05 end
      at = now() + after
      if not changes then
        local time = at
        local co = coroutine.create(function ()
          while now() < time do coroutine.yield() end
          switch()
        end)
        during = function ()
          if coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end
        end
      end
      local request_payload = payload(r)
      local f = request(TYPE[op], request_payload)
      local ended = f.time
      at, during = nil, nil
      if not switched then
        note("%.1f s: it had ended, %.2f s", after, ended)
        if changes then set_sectors(disk, r, data) end
      else
        longest = math.max(longest, ended)
        check((f.status == STATUS.OK or f.status >= STATUS.DRIVE_ERROR)
              and switched ~= "NOT while it writes",
              "switched off and on after %.1f s%s: %s, %.2f s", after,
              into and string.format(", %.1f ms into a write, %s", into * 1000, switched) or "",
              f.status == -1 and "no response" or client.status_name(f.status), ended)
        if op == "READ" and f.status == STATUS.OK then
          check(f.payload == disk_sectors(disk, r), "it is right")
        end
        wait(2)
        expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
        expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
        read_check("READ track 3", 8, whole(3), disk)
        read_check("READ the track before it", 8, whole(r.track - 1), disk)
        read_check("READ the one after it", 8, whole(r.track + 1), disk)
        if changes then
          if f.status ~= STATUS.OK then
            expect("the same again", "OK", TYPE[op], request_payload)
          end
          set_sectors(disk, r, data)
          read_check("READ what it wrote", 8, r, disk)
        end
        if head then check(head.knocks <= 1, "%d against the stop", head.knocks) end
      end
    end
  end
  print("the whole disk")
  for t = 1, 35 do read_check("READ track " .. t, 8, whole(t), disk) end
  note("the longest took %.1f s", longest)
end

-- One wrong bit in a command that has to do with the drive helper's program.  M-R and M-W
-- become I-R and I-W, which read the disk's block map, and the DOS uses more of its memory
-- for that than its buffers.  The high byte of the address in an M-W to page zero becomes
-- the program's.  Whatever the write then does, it says so, and the drive still works.
function runs.commands()
  connect()
  if not HELPED then return off() end
  local disk = cbm.random_disk("CM")
  -- A real block map ends in zeros.
  disk[index[18][0]] = "\18\1A\0" .. ("\21\255\255\31"):rep(35) .. "COMMANDS" .. ("\160"):rep(10)
                       .. "CM\1602A" .. ("\160"):rep(4) .. ("\0"):rep(85)
  cbm.save_disk(image"main", disk)
  insert(8, image"main")

  -- The DOS is at $C160 when it has a command, which is at $0200.
  local space = cbm.drive_cpu(8).spaces["program"]
  local wanted, change, seen = 0, nil, 0
  dm_command = space:install_read_tap(0xC160, 0xC160, "command", function ()
    if space:read_u8(0x0200) ~= 0x4D then return end    -- M
    if change == "address" and (space:read_u8(0x0202) ~= 0x57 or space:read_u8(0x0204) ~= 0) then
      return
    end
    seen = seen + 1
    if seen ~= wanted then return end
    if change == "address" then
      space:write_u8(0x0204, 0x04)
    else
      space:write_u8(0x0200, 0x49)
    end
  end)

  local n = 0
  local function write(what)
    n = n + 1
    local r = { track = 1 + n * 7 % 35, sector = n % 17, count = 1 }
    if r.track == 18 then r.track = 19 end
    local data = cbm.random_sector()
    local f = request(TYPE.WRITE, range(8, r) .. data)
    local hit = seen >= wanted
    wanted = 0
    if not hit then
      expect("a write with none of them", "OK", TYPE.WRITE, range(8, r) .. data)
      set_sectors(disk, r, data)
      return false
    end
    check(f.status == STATUS.OK or f.status == STATUS.DRIVE_ERROR, "%s: %s, %.2f s", what,
          f.status == -1 and "no response" or client.status_name(f.status), f.time)
    if f.status ~= STATUS.OK then
      expect("WRITE it again", "OK", TYPE.WRITE, range(8, r) .. data)
    end
    set_sectors(disk, r, data)
    return true
  end
  for _, c in ipairs { "letter", "address" } do
    for _, sent in ipairs { false, true } do
      print(c .. (sent and ", the program is sent" or ", the program is in the drive"))
      local at = 0
      repeat
        at = at + 1
        wanted, seen = 0, 0
        if sent then
          request(TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
        else
          write("the program")
        end
        seen, wanted, change = 0, at, c
      until not write("command " .. at)
      -- At least the byte that tells whether the program is still there, the disk's ID and
      -- the result.  To send it, also its blocks, there and back.
      check(at - 1 >= (c == "letter" and (sent and 30 or 3) or sent and 3 or 0), "%d commands", at - 1)
    end
  end
  read_check("READ track 3", 8, { track = 3, sector = 0, count = 21 }, disk)
  eject(8)
  compare_file(image"main", disk)
end

-- Every error a drive returns.
function runs.faults()
  connect()
  read_caps()
  local one = { track = 1, sector = 0, count = 1 }
  local data = cbm.random_sector()
  local test = client.test_request(8, one, 1, 0)

  local is_1581 = cbm.layout() == "d81"

  print("no disk")
  local none = is_1581 and "70,NO CHANNEL,00,00" or "21,READ ERROR,01,00"
  expect_failure("READ", "DRIVE_ERROR", none, TYPE.READ, range(8, one))
  expect_failure("WRITE", "DRIVE_ERROR", none, TYPE.WRITE, range(8, one) .. data)
  if is_1581 then
    local f = expect("I0", "OK", TYPE.DRIVE_COMMAND, client.drive_command(8, "I0"))
    check(client.reply(f):sub(1, 19) == "74,DRIVE NOT READY,", "reply: %s",
          client.reply(f):sub(1, -2))
  end

  print("a write-protected disk")
  local disk = cbm.random_disk("WP")
  cbm.save_disk(image"protected", disk)
  os.execute("chmod 444 '" .. DISKS .. "/" .. image"protected" .. "'")
  insert(8, image"protected")
  read_check("READ", 8, one, disk)
  expect_failure("WRITE", "DRIVE_ERROR", "26, WRITE PROTECT ON,01,00", TYPE.WRITE,
                 range(8, one) .. data)
if PATTERNS then
  expect_failure("WRITE_TEST_PATTERN", "DRIVE_ERROR", "26, WRITE PROTECT ON,01,00",
                 TYPE.WRITE_TEST, test)
end
  check_error()
  read_check("READ after the errors", 8, one, disk)
  cbm.images[8]:unload()

  if not is_1581 then runs.bad_sectors(one) end

  print("a disk with another DOS version at offset 2 of its header")
  disk = cbm.random_disk("DV")
  local header = index[is_1581 and 40 or 18][0]
  disk[header] = disk[header]:sub(1, 2) .. "B" .. disk[header]:sub(4)
  cbm.save_disk(image"version", disk)
  insert(8, image"version")
  if HELPED then                        -- only the drive's DOS looks at it
    local other = cbm.random_sector()
    expect("WRITE", "OK", TYPE.WRITE, range(8, one) .. other)
    read_check("READ it back", 8, one, { other })
  else
    expect_failure("WRITE", "DRIVE_ERROR", dos_message("01,00"), TYPE.WRITE,
                   range(8, one) .. data)
  end
  local f = expect("M-W to the drive's copy", "OK", TYPE.DRIVE_COMMAND,
             client.drive_command(8, is_1581 and "M-W\x6F\0\1D" or "M-W\1\1\1A"))
  expect("WRITE", "OK", TYPE.WRITE, range(8, one) .. data)
  read_check("READ it back", 8, one, { data })

  -- The drive repeats up to 10 tracks in a full format, and then returns error 21.  In
  -- MAME a 1541 often has to repeat some, and another CBM_SEED changes how many.  A
  -- two-sided format in a 1571 often fails with error 20 or 24 in MAME, and works in VICE.
  print("a format, which takes over T_RESP")
  cbm.images[8]:unload()
  local name = is_1581 and image"format" or "format.g64"
  if is_1581 then cbm.save_disk(name, disk) else cbm.save_g64(name, disk, "FT", {}) end
  insert(8, name)
  f = expect("a full format", "OK", TYPE.DRIVE_COMMAND,
             client.drive_command(8, "N0:TEST,TT", 200))
  check(client.reply(f) == "00, OK,00,00\r", "reply: %s", client.reply(f):sub(1, -2))
  local gap, last = 0, nil
  for _, p in ipairs(client.progress) do
    if last then gap = math.max(gap, p.at - last) end
    last = p.at
  end
  check(#client.progress > 10 and gap < 5, "%d PROGRESS, at most %.1f s apart",
        #client.progress, gap)
  local zeros = is_1581 or cbm.DOS:find("V170")         -- a 1540
  read_check("READ a blank sector", 8, { track = 35, sector = 0, count = 1 },
             { [index[35][0]] = zeros and ("\0"):rep(256) or "\75" .. ("\1"):rep(255) })

  print("a drive that leaves the bus")
  -- Its processor stops with its ATN acknowledge output set, so DATA stays
  -- released while ATN is pulled, as it does with no drive.
  cbm.halt_drive(8)
  cbm.drive_cpu(8).spaces["program"]:write_u8(is_1581 and 0x4001 or 0x1800,
                                              is_1581 and 0 or 0x10)
  expect_failure("READ", "DRIVE_ABSENT", "", TYPE.READ, range(8, one))
  check_error()
  f = expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  check(f.payload == "", "no drives")
  expect("READ", "NO_DRIVE", TYPE.READ, range(8, one))
end

local function press_restore()
  for _, port in pairs(manager.machine.ioport.ports) do
    for name, field in pairs(port.fields) do
      if name:upper():find("RESTORE") then
        for _ = 1, 3 do
          field:set_value(1)
          wait(0.1)
          field:set_value(0)
          wait(0.1)
        end
        return
      end
    end
  end
  check(false, "MAME has a RESTORE key")
end

-- Suspend mode, on drive 8.  The run ends with the machine's own ROM in place of the
-- disk manager.
function runs.suspend()
  connect()
  read_caps()
  local disk = cbm.random_disk("SU")
  if cbm.layout() == "d64" then         -- an empty directory, for LOAD"$",8
    disk[index[18][1]] = "\0\xFF" .. ("\0"):rep(254)
  end
  cbm.save_disk(image"main", disk)
  insert(8, image"main")
  local one = { track = 1, sector = 0, count = 1 }
  read_check("READ", 8, one, disk)

  local AT = 0x0300
  local own = device.read(AT, 8)
  local function request_with(change)
    local r = { mode = 0, slot = 0, offset = AT, resume = "RESUME!!", reboot = "REBOOT!!",
                restore = own }
    for k, v in pairs(change) do r[k] = v end
    return client.suspend(r)
  end
  -- A 1541's speed is in $23 of its memory.  It is 0 at the speed a drive starts at.
  local dos = cbm.DOS:match("15[47]1$")
  local function drive_byte(at) return cbm.drive_cpu(8).spaces["program"]:read_u8(at) end
  local function fast() return drive_byte(0x23) ~= 0 end
  local function suspend(mode, change)
    change = change or {}
    change.mode = mode
    if dos then check(fast(), "the drive is at the faster speed") end
    if dos and HELPED then check(drive_byte(0x6A) == 0xCF, "an error doesn't move its head") end
    expect("SUSPEND with CMD_RESP " .. mode, "OK", TYPE.SUSPEND, request_with(change),
           { timeout = 1 })
    if dos then check(not fast(), "the drive is at the speed it starts at") end
    if dos then check(drive_byte(0x6A) == 5, "its DOS does what it did about an error") end
  end
  -- The disk manager starts again, and opens another RBCP session.
  local function resumed(what, sessions)
    local limit = now() + 20
    while device.stats.sessions == sessions and now() < limit do coroutine.yield() end
    wait(0.1)
    check_lit("after " .. what)
    wait(1.9)
    hello(cbm.layout() == "d81" and 8)  -- a 1581 is slow to start
    expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
    read_check("READ after " .. what, 8, one, disk)
    check(device.read(AT, 8) == own, "RESTORE is at the instruction location")
  end

  print("outside suspend mode")
  expect("RESUME", "NOT_SUSPENDED", TYPE.RESUME)
  expect("REBOOT", "NOT_SUSPENDED", TYPE.REBOOT)

  print("requests that aren't allowed")
  local size = TARGET == "c64c" and 0x4000 or 0x2000
  local long = ("x"):rep(33)
  for _, c in ipairs {
    { "CMD_RESP 3", { mode = 3 } }, { "RAM_SLOT 170", { slot = 0xAA } },
    { "no RESUME_VALUE", { resume = "" } }, { "a shorter REBOOT_VALUE", { reboot = "REBOOT" } },
    { "a shorter RESTORE", { restore = "OLD" } }, { "the command page", { offset = 0xF9 } },
    { "the back channel", { offset = 0x100 + BACK - 1 } }, { "past the image", { offset = size - 7 } },
    { "OFFSET 65536", { offset = 0x10000 + AT } }, { "equal values", { reboot = "RESUME!!" } },
    { "RESUME_VALUE in the image", { resume = own } },
    { "REBOOT_VALUE in the image", { reboot = own } },
    { "33 bytes", { resume = long, reboot = long, restore = long } },
  } do
    expect(c[1], "BAD_REQUEST", TYPE.SUSPEND, request_with(c[2]))
  end
  local whole = request_with {}
  for _, n in ipairs { 16, 20, 32, #whole - 4 } do
    expect("the first " .. n .. " bytes", "BAD_REQUEST", TYPE.SUSPEND, whole:sub(1, n))
  end
  read_check("READ after them", 8, one, disk)

  local stock = assert(io.open(env("CBM_STOCK"), "rb"))
  local new = stock:read("a")
  stock:close()
  -- RESUME while One ROM serves another image, which is then this one again.
  local this = device.read(AT, size - AT)
  local function refused_resume()
    device.poke(AT, new:sub(AT + 1))
    local f = expect("RESUME with another image", "SUSPENDED", TYPE.RESUME)
    check(f.payload == "", "no payload")
    device.strays(AT, 8)
    expect("NOP", "NO_SESSION", TYPE.NOP)
    expect("WRITE", "NO_SESSION", TYPE.WRITE, range(8, one) .. disk[1])
    expect("LIST_DRIVES", "NO_SESSION", TYPE.LIST_DRIVES, "\0\0\0\0")
    expect("SUSPEND", "NO_SESSION", TYPE.SUSPEND, request_with {})
    expect("message type 6", "UNKNOWN_COMMAND", TYPE.FLUSH)
    expect("BYE", "OK", TYPE.BYE, ("\0"):rep(44))
    expect("HELLO", "SUSPENDED", TYPE.HELLO, "\1\0\0\0")
    wait(0.5)
    local n = device.strays()
    check(n == 0, "%d reads of the image but for the instruction location", n)
    device.poke(AT, this)
  end

  print("with the pipes")
  -- A payload can be longer than the fields the ROM knows.  This one is 264 bytes.
  local kept = request_with {} .. ("\xFF"):rep(264 - #whole)
  expect("SUSPEND with bytes after RESTORE", "OK", TYPE.SUSPEND, kept, { timeout = 1 })
  local f = request(TYPE.SUSPEND, kept, { seq = client.seq })
  check(f.status == STATUS.OK, "its retransmission")
  check_screen("Suspended")
  wait(3)
  check_lit("in suspend mode")
  expect("HELLO", "SUSPENDED", TYPE.HELLO, "\1\0\0\0")
  expect("NOP", "NO_SESSION", TYPE.NOP)
  expect("READ", "NO_SESSION", TYPE.READ, range(8, one))
  expect("WRITE", "NO_SESSION", TYPE.WRITE, range(8, one) .. disk[1])
  expect("SUSPEND", "NO_SESSION", TYPE.SUSPEND, kept)
  expect("BYE", "OK", TYPE.BYE, ("\0"):rep(44))
  expect("HELLO", "SUSPENDED", TYPE.HELLO, "\1\0\0\0")
  refused_resume()
  local sessions = device.stats.sessions
  expect("RESUME", "OK", TYPE.RESUME)
  resumed("RESUME", sessions)
  suspend(0)
  refused_resume()
  sessions = device.stats.sessions
  expect("REBOOT", "OK", TYPE.REBOOT)
  resumed("REBOOT", sessions)

  print("One ROM restarts while the ROM reads the pipes")
  suspend(0)
  wait(1)
  sessions = device.stats.sessions
  device.program(nil, 2)                -- the same image
  wait(5)
  check(device.stats.sessions == sessions and not device.in_session(),
        "it isn't put back in command-response mode")
  check(device.read(0x100, BACK) == ("\0"):rep(BACK), "nothing is written to the image")
  device.poke(AT, "RESUME!!")
  resumed("the resume instruction", sessions)

  print("with the instruction location")
  for mode = 1, 2 do
    suspend(mode)
    wait(3)
    check_lit("in suspend mode")
    check(not device.in_session(), "command-response mode has ended")
    if mode == 2 then
      check(device.read(0x100, BACK) == ("\0"):rep(BACK), "the back channel is put back")
    end
    device.strays(AT, 8)
    device.program(nil, 2)              -- the same image
    wait(3)
    local n = device.strays()
    check(n == 0, "%d reads of the image but for the instruction location", n)
    sessions = device.stats.sessions
    device.poke(AT, "RESUME!!")
    resumed("the resume instruction", sessions)
  end

  print("another image")
  local restore = new:sub(AT + 1, AT + 8)
  suspend(1, { restore = restore })
  device.program(new, 2)
  wait(0.5)
  press_restore()                       -- its NMI vector is in the image
  wait(2.5)
  sessions = device.stats.sessions
  device.poke(AT, "RESUME!!")
  wait(4)
  check(device.stats.sessions == sessions and device.read(AT, 8) == "RESUME!!",
        "it doesn't resume")
  device.poke(AT, "REBOOT!!")
  wait(1)
  check(device.read(AT, 8) == restore, "RESTORE is at the instruction location")
  -- The machine's own ROM, with the drives at the speed it can receive.  A VIC-20
  -- with less than 8K has its screen elsewhere.  Capitals are read as lower case.
  if not IS_C64 and (env("CBM_EXP") == "3k" or env("CBM_EXP") == "none") then SCREEN = 0x1E00 end
  local limit = now() + 10
  while not on_screen("ready.") and now() < limit do coroutine.yield() end
  check_screen("ready.")
  if cbm.layout() == "d64" then
    -- The machine's own kernal writes to its port a few microseconds after it reads
    -- it, which is too late for cbm.lua to keep it in step with the drive.  A 1540 can
    -- then read a line before MAME's VIC-20 changes it.
    for try = 1, 3 do
      manager.machine.natkeyboard:post('PRINTCHR$(147):LOAD"$",8\n')
      limit = now() + 20
      while not on_screen("loading") and not on_screen("not found") and now() < limit do
        coroutine.yield()
      end
      wait(10)
      manager.machine.natkeyboard:post('LIST\n')
      limit = now() + 10
      while not on_screen("blocks free") and now() < limit do coroutine.yield() end
      if on_screen("blocks free") then break end
      note("LOAD %d failed", try)
    end
    check_screen("664 blocks free")
  end
end

-- Finding and loading image 2.  Each case starts the machine again.
local function changed(image, at, to)
  return image:sub(1, at) .. string.char(to or image:byte(at + 1) ~ 1) .. image:sub(at + 2)
end
-- Packed code that copies 255 bytes from each of the offsets, less 1.  See
-- ../../6502/tools/pack.py.
local function packed_copies(offsets)
  local out, at, bits = {}, nil, 0
  local function bit(b)
    if bits == 0 then out[#out + 1], at, bits = 0, #out + 1, 8 end
    bits = bits - 1
    out[at] = out[at] | b << bits
  end
  local function number(n)
    local top = 1
    while top * 2 <= n do top = top * 2 end
    while top > 1 do top = top // 2 bit(0) bit(n // top % 2) end
    bit(1)
  end
  number(1) out[#out + 1] = 0           -- a byte
  for _, offset in ipairs(offsets) do
    bit(1) number((offset >> 8) + 1) out[#out + 1] = offset & 0xFF
    number(254)
  end
  return string.char(table.unpack(out))
end
local GROUP_READ, GROUP_MODIFY, LOAD_SLOT, SLOT_PEEK, SERVED_SLOT = 1, 2, 2, 7, 9
local HEADER, BUILD, CODE = 0x300, 0x308, 0x312

function runs.image2()
  local here, good = device.flash[1], device.flash[2]
  local combined = TARGET == "c64c"
  -- Image 2 is the first half of a combined image, and goes on in the other half.
  if combined then good = here end
  -- On a VIC-20 the packed code ends before the screens, which run in place and have no CRC.
  local length = #good:sub(1, IS_C64 and 0x2000 or label("screens_table") & 0x1FFF):gsub("\0+$", "")
  -- A VIC-20 has another file for the BASIC ROM's place.
  local basic = good
  if not IS_C64 then
    local f = assert(io.open((env("CBM_IMAGE2"):gsub("%.bin$", "_x1.bin")), "rb"))
    basic = f:read("a")
    f:close()
  end

  -- It is found, and the disk manager works.
  local function works(loads)
    connect()
    note("%.1f s after the machine started", now() - began)
    expect("NOP", "OK", TYPE.NOP)
    if loads then check(device.stats.loads == loads, "%d LOAD_SLOTs", device.stats.loads) end
  end
  -- It isn't, and the ROM says so and stops.
  local function stops(least)
    while device.stats.sessions == 0 and now() < began + 30 do coroutine.yield() end
    local opened = now()
    while not on_screen(NO_IMAGE2) and now() < began + 60 do coroutine.yield() end
    note("%.2f s after the RBCP session opened", now() - opened)
    check_screen(NO_IMAGE2)
    check_foot(false)
    wait(0.1)                           -- for a whole frame
    dump("no-second-image")
    check_lit("without image 2")
    check(device.stats.loads >= (least or 0), "%d LOAD_SLOTs", device.stats.loads)
    local commands = device.stats.commands
    wait(4)
    check(device.stats.commands == commands and on_screen(NO_IMAGE2), "it has stopped")
  end
  -- Returns what for the first n of a command, not counting the ones before it.
  local function fault(what, group, command, n, before)
    before = before or 0
    device.fault = function (g, c)
      if g ~= group or c ~= command then return end
      before = before - 1
      if before < 0 and n > 0 then n = n - 1 return what end
    end
  end
  -- The combined image contains it, so it is in what One ROM serves and in that slot.
  local function own(image)
    if not combined then return end
    device.poke(HEADER, image:sub(HEADER + 1, 0x2000))
    here = image
  end
  local none = good:sub(1, HEADER) .. ("\0"):rep(0x2000 - HEADER) .. good:sub(0x2001)
  local damaged = changed(good, CODE + 100)

  local list = {
    { "in its usual place", function () works(combined and 0 or 1) end },
    { "served from slot 6 of 9", function ()
      own(none)
      device.flash = { false, damaged, none, false, changed(good, BUILD), none, here, good, false }
      device.served = 6
      works(1)
    end },
    { "in slots other than the next", function ()
      own(none)
      device.flash = { good, here, none, good }
      device.served = 1
      stops(3)
    end },
    { "no slot after the one served", function ()
      own(none)
      device.flash = { good, here }
      device.served = 1
      stops(3)
    end },
    { "another kind of ROM in the next slot", function ()
      own(none)
      device.flash = { here, false, good }
      stops(3)
    end },
    { "one from another build", function ()
      own(changed(good, BUILD + 3))
      device.flash = { here, changed(good, BUILD), good }
      stops(3)
    end },
    { "one with a changed byte of code", function ()
      own(damaged)
      device.flash = { here, damaged }
      stops(3)
    end },
    { "one with a changed CRC", function ()
      own(changed(good, HEADER + 14))
      device.flash = { here, changed(good, HEADER + 14) }
      stops(3)
    end },
    { "any bytes in the code the first 11 times it is loaded", function ()
      own(none)
      device.flash = { here, good }
      device.fault = function (g, c)
        if g ~= GROUP_MODIFY or c ~= LOAD_SLOT then return end
        if device.stats.loads >= 11 then device.flash[2] = good return end
        local at, bytes = CODE + math.random(0, length - CODE - 1), {}
        for k = 1, math.random(1, 300) do bytes[k] = string.char(math.random(0, 255)) end
        device.flash[2] = (good:sub(1, at) .. table.concat(bytes) .. good:sub(at + #bytes + 1)):sub(1, #good)
      end
      works(12)
    end },
    { "copies from the ROM's first pages the first 11 times", function ()
      own(none)
      device.flash = { here, good }
      device.fault = function (g, c)
        if g ~= GROUP_MODIFY or c ~= LOAD_SLOT then return end
        local n = device.stats.loads
        if n >= 11 then device.flash[2] = good return end
        -- The code goes somewhere from $1400 to $29FF.  For each 64 bytes of that, a
        -- copy from the start of the image.
        local offsets = {}
        for k = 0, 7 do offsets[k + 1] = 0x1400 + (n * 8 + k) * 64 + k * 255 - BASE & 0xFFFF end
        local code = packed_copies(offsets)
        device.flash[2] = good:sub(1, CODE) .. code .. good:sub(CODE + #code + 1)
      end
      works(12)
    end },
    { "a wrong byte the first time it is read", function ()
      own(none)
      device.flash = { here, damaged }
      device.fault = function (g, c)
        if g == GROUP_MODIFY and c == LOAD_SLOT and device.stats.loads > 6 then device.flash[2] = good end
      end
      works()
    end },
    { "LOAD_SLOT refused at first", function ()
      own(none)
      device.flash = { here, good }
      fault("refuse", GROUP_MODIFY, LOAD_SLOT, 7)
      works()
    end },
    { "GET_SERVED_SLOT_INFO refused at first", function ()
      own(none)
      device.flash = { here, good }
      fault("refuse", GROUP_READ, SERVED_SLOT, 7)
      works()
    end },
    { "after SLOT_POKE, in the slot after the boot slot", function ()
      own(none)
      device.flash = { false, damaged, good, here, good, none }
      device.served, device.booted = 3, 3
      device.poked()
      works(1)
    end },
    { "after SLOT_POKE, in a slot before the boot slot", function ()
      own(none)
      device.flash = { false, good, none, here, changed(good, BUILD), damaged, false }
      device.served, device.booted = 3, 3
      device.poked()
      works()
    end },
    { "after SLOT_POKE, booted from the last slot", function ()
      own(none)
      device.flash = { good, none, here }
      device.served, device.booted = 2, 2
      device.poked()
      works(1)
    end },
    { "after SLOT_POKE, with the boot slot unknown", function ()
      own(none)
      device.flash = { good, none, here }
      device.served, device.booted = 2, 0xFF
      device.poked()
      works(1)
    end },
    { "after SLOT_POKE, and no image 2 in 16 slots", function ()
      own(none)
      device.flash = { here }
      for i = 2, 16 do device.flash[i] = none end
      device.poked()
      stops(48)
    end },
    { "after SLOT_POKE, and 15 slots with another kind of ROM", function ()
      own(none)
      device.flash = { here }
      for i = 2, 16 do device.flash[i] = false end
      device.poked()
      stops(48)
    end },
    { "RBCP 0.1.4, in the slot after the boot slot", function ()
      own(none)
      device.version = { 0, 1, 4 }
      device.flash = { none, here, good }
      device.booted = 1
      works(1)
    end },
    { "RBCP 0.1.4, started by a bootloader in slot 0", function ()
      own(none)
      device.version = { 0, 1, 4 }
      device.flash = { none, false, here, good }
      device.served = 2
      works()
    end },
    { "RBCP 0.1.4, and no image 2", function ()
      own(none)
      device.version = { 0, 1, 4 }
      device.flash = { here, none }
      stops(6)
    end },
    { "SLOT_PEEK refused in the code", function ()
      own(none)
      device.flash = { here, good }
      fault("refuse", GROUP_READ, SLOT_PEEK, 3, 5)
      works()
    end },
    { "SLOT_PEEK not received in the code", function ()
      own(none)
      device.flash = { here, good }
      fault("ignore", GROUP_READ, SLOT_PEEK, 5, 5)
      works()
    end },
    { "every seventh command not received", function ()
      own(none)
      device.flash = { here, good }
      local n = 0
      device.fault = function () n = n + 1 if n % 7 == 0 then return "ignore" end end
      works()
    end },
    { "commands not received while the session opens", function ()
      own(none)
      device.flash = { here, good }
      -- GET_PROTOCOL_VERSION, GET_PIPE_CAPABILITY and GET_PIPE_INFO, the first few times.
      local left = { [0x106] = 3, [0x400] = 5, [0x401] = 6 }
      device.fault = function (g, c)
        local k = g << 8 | c
        if left[k] and left[k] > 0 then left[k] = left[k] - 1 return "ignore" end
        if on_screen("Incompatible") then
          check(false, "the screen has \"Incompatible\"")
          device.fault = nil
        end
      end
      works()
    end },
    { "one RAM slot", function ()
      own(none)
      device.ram_slots = 1
      device.flash = { here, good }
      stops(0)
      check(device.stats.loads == 0, "it doesn't load")
    end },
    { "One ROM stops answering while it loads", function ()
      own(none)
      device.flash = { here, good }
      device.fault = function (g, c)
        if g == GROUP_READ and c == SLOT_PEEK and device.stats.loads == 1 then device.deaf = true end
      end
      while not on_screen("One ROM not found") and now() < began + 30 do coroutine.yield() end
      check_screen("One ROM not found")
      check_lit("without One ROM")
      device.fault, device.deaf = nil, false
      wait(0.1)
      local sessions = device.stats.sessions
      while device.stats.sessions == sessions and now() < began + 60 do coroutine.yield() end
      wait(3)
      works()
    end },
    { "One ROM with another version, and no image 2", function ()
      own(none)
      device.flash, device.version = { here }, { 0, 0, 9 }
      local text = IS_C64 and "Incompatible One ROM firmware" or "Incompatible firmware"
      while not on_screen(text) and now() < began + 30 do coroutine.yield() end
      check_screen(text)
      check_foot(false)
      wait(0.1)
      dump("incompatible")
      check_lit("with another version")
    end },
  }
  if not IS_C64 then
    list[#list + 1] = { "the image for the BASIC ROM's place, in a slot", function ()
      device.flash = { here, basic }
      stops()
    end }
    list[#list + 1] = { "the image for a slot, in the BASIC ROM's place", function ()
      device.flash = { here }
      device.basic = good
      stops()
    end }
  end
  if not combined and BASE ~= 0xA000 then
    list[#list + 1] = { "in the BASIC ROM's place", function ()
      device.flash = { here }
      device.basic = basic
      works(0)
    end }
    list[#list + 1] = { "a damaged one in the BASIC ROM's place, and a good one in a slot", function ()
      device.flash = { here, good }
      device.basic = changed(basic, CODE + 100)
      works()
    end }
  end
  local case = list[_G.CBM_GEN]
  print(case[1])
  case[2]()
  return _G.CBM_GEN < #list
end

local function poke(at, ...)
  for i, v in ipairs { ... } do mem:write_u8(at + i - 1, v) end
end

-- How long the display takes: the longest time from a routine's first instruction to the
-- read of its return address.
local function time_calls(...)
  local longest, inside = {}, {}
  local function returned(offset)
    local t = inside[offset & 0xFF]
    if t then
      local took = now() - t[2]
      if took > longest[t[1]] then longest[t[1]] = took end
      inside[offset & 0xFF] = nil
    end
  end
  time_stack = mem:install_read_tap(0x0100, 0x01FF, "time_stack", returned)
  for _, name in ipairs { ... } do
    longest[name] = 0
    local at = label(name)
    _G["time_" .. name] = mem:install_read_tap(at, at, name, function ()
      inside[cpu.state["SP"].value + 2 & 0xFF] = { name, now() }
    end)
  end
  return function ()
    for name, t in pairs(longest) do note("%s: at most %.2f ms", name, t * 1000) end
  end
end

-- Saves the screens with a drive's activity poked into the ROM's variables, as one
-- picture for each.
local ZP_COMMAND_AT = 0xB2              -- DM_AT_CMD in dm_defs.s
function runs.screens()
  if env("CBM_SLOW") then
    local at = label("slow_disk")
    slow_tap = mem:install_write_tap(at, at, "slow", function () return 1 end)
  end
  device.version = { 0, 1, 5 }
  while device.stats.sessions == 0 do coroutine.yield() end
  dump("starting")
  while not on_screen("Not connected") and now() < began + 30 do coroutine.yield() end
  wait(0.5)
  print_screen()
  dump("closed")
  local times = time_calls("display_idle", "display_activity", "display_link")
  hello()
  wait(0.5)
  print_screen()
  dump("home")
  local function busy()
    request(TYPE.NOP)
    poke(label("ACT_AT"), mem:read_u8(ZP_COMMAND_AT), mem:read_u8(ZP_COMMAND_AT + 1))    -- it is now
    local now_on, class, count = 18, 0, 357
    if env("CBM_DRIVE") == "1571" then now_on, class, count = 44, 1, 43 * 20 end
    if env("CBM_DRIVE") == "1581" then now_on, class, count = 35, 2, 34 * 40 end
    poke(label("act_now"), 1, 1, 1, 8, now_on)          -- to act_track
    poke(label("rate"), 4, 0)
    poke(label("sectors_read"), count & 0xFF, count >> 8, 0, 0, 0, 0)   -- and sectors_written
    poke(label("map_drive"), 8, TYPE.READ, class, now_on)       -- to map_track
    local bits = {}
    for i = 1, 20 do bits[i] = 0 end
    for t = 1, now_on do
      local s = t == now_on and 2 or t == 9 and 3 or 1
      bits[(t - 1) // 4 + 1] = bits[(t - 1) // 4 + 1] | s << (t - 1) % 4 * 2
    end
    poke(label("map_bits"), table.unpack(bits))
    poke(label("dm_failed"), 1)
    poke(label("map_next"), 0xF0, 0)                    -- all of it, and of the drives
    poke(label("dirty"), 0xFF, 0x1F)
  end
  busy()
  press_space()
  wait(0.6)
  dump("early")
  wait(0.4)
  print_screen()
  dump("drives")
  busy()                                -- it goes back to Idle after 2 s
  press_space()
  wait(0.7)
  print_screen()
  dump("about")
  poke(label("act_now"), 0, 0)
  poke(label("dirty"), 0x06)            -- the status lines
  press_space()
  wait(0.7)
  check_screen("Idle")
  dump("home-again")
  times()
end

-- The colour the screen has most of in a cell of the C64's bitmap or a VIC-20's screen.
local function colour_at(row, col)
  if IS_C64 then return mem:read_u8(0xCC00 + row * 40 + col) >> 4 end
  return mem:read_u8(0x9400 + row * 22 + col) & 7
end
local function value_on(row)
  return (screen_row(row):sub(IS_C64 and 21 or 16):gsub("^%s+", ""))
end
local function check_value(what, row, want)
  local got = value_on(row)
  check(got == want, "%s is %s%s", what, got, got == want and "" or ", not " .. want)
end
-- Where the map has one of the first few tracks, which is different for each kind of drive.
local function track_colour(t)
  if env("CBM_DRIVE") == "1571" or env("CBM_DRIVE") == "1581" then
    return colour_at(IS_C64 and 10 or 8, t + 2)
  end
  return colour_at(IS_C64 and 11 or 9, IS_C64 and t + 1 or t + 2)
end
local DONE, BAD, UNUSED = 5, IS_C64 and 10 or 2, IS_C64 and 11 or 6
local function check_track(t, colour, what)
  check(track_colour(t) == colour, "track %d is %s, colour %d", t, what, track_colour(t))
end

-- The screens while drives are used.
function runs.display()
  connect()
  local disk = cbm.random_disk("DI")
  cbm.save_disk(image"display", disk)
  insert(8, image"display")
  press_space()
  wait(3)
  local lines = IS_C64 and { 21, 22, 17 } or { 19, 20, 15 }
  check_screen(cbm.DOS:gsub("^COPYRIGHT ", ""))
  check_screen("Not detected")
  check_value("Read", lines[3], "0 KB")
  check_value("Errors", lines[3] + 2, "0")
  check(screen_row(lines[1]) == "Connected" and screen_row(lines[2]) == "Idle", "it is idle")

  print("reading")
  read_caps()
  local n = MAX_SECTORS < 21 and 1 or 21
  for t = 1, 3 do
    for s = 0, 20, n do read_check("READ", 8, { track = t, sector = s, count = n }, disk) end
  end
  wait(0.3)
  check(screen_row(lines[1]) == "Reading 8 track 3", "the status is %s", screen_row(lines[1]))
  check(screen_row(lines[2]) == "", "the second line is empty: %s", screen_row(lines[2]))
  dump("reading")
  wait(3)
  check(screen_row(lines[1]) == "Connected" and screen_row(lines[2]) == "Idle", "then idle")
  check_value("Read", lines[3], "0 KB")

  print("an error")
  request(TYPE.READ, range(8, { track = 5, sector = 0, count = 1 }))
  request(TYPE.READ, range(8, { track = 5, sector = cbm.layout() == "d81" and 41 or 22, count = 1 }))
  request(TYPE.READ, range(8, { track = 5, sector = 1, count = 1 }))
  request(TYPE.READ, range(8, { track = 6, sector = 0, count = 1 }))
  wait(3)
  check_value("Errors", lines[3] + 2, "1")
  check(colour_at(lines[3] + 2, IS_C64 and 20 or 16) == BAD, "Errors is red")
  dump("error")

  print("writing")
  expect("WRITE", "OK", TYPE.WRITE, range(8, { track = 7, sector = 0, count = n > 1 and 4 or 1 })
         .. cbm.random_sector():rep(n > 1 and 4 or 1))
  wait(3)
  check_value("Written", lines[3] + 1, "0 KB")

  print("a disconnection")
  expect("BYE", "OK", TYPE.BYE, ("\0"):rep(44))
  wait(1)
  check(screen_row(lines[1]) == "Not connected" and screen_row(lines[2]) == "", "it isn't connected")
  dump("bye")
  press_space()
  wait(1)
  check_screen("Versions:")
  check_screen("0.8.2")
  hello()
  wait(1)
  check(screen_row(lines[1]) == "Connected", "it is connected again")
end

-- Loads and removes a module between requests.  DM_MODULE has MODULE_WRITE and three of
-- MODULE_START: right, with a wrong CRC-32, and one that only removes modules.
function runs.room()
  STATUS.BAD_MODULE = 9
  local sent = {}
  for l in io.lines(env("DM_MODULE")) do sent[#sent + 1] = l:gsub("..", function (x) return string.char(tonumber(x, 16)) end) end
  connect()
  local disk = cbm.random_disk("RM")
  cbm.save_disk(image"room", disk)
  insert(8, image"room")
  local function caps(what)
    read_caps()
    note("RESULT %s: at most %d sectors in a request", what, MAX_SECTORS)
    return MAX_SECTORS
  end
  local function whole(t, most)
    for s = 0, cbm.sectors_in(t) - 1, most do
      read_check("READ track " .. t, 8, { track = t, sector = s, count = math.min(most, cbm.sectors_in(t) - s) }, disk)
    end
  end
  local first = caps("without a module")
  whole(3, first)
  expect("MODULE_WRITE", "OK", 0x12, sent[1])
  expect("MODULE_START", "OK", 0x13, sent[2])
  if first > 3 then                     -- before the client asks for MAX_DATA again
    local n = math.min(first, cbm.sectors_in(4))
    local f = request(TYPE.READ, range(8, { track = 4, sector = 0, count = n }))
    local r = { track = 4, sector = 0, count = n }
    check(f.status == STATUS.BAD_REQUEST or f.status == 0 and f.payload == disk_sectors(disk, r), "READ of %d is %s", n, client.status_name(f.status))
  end
  local less = caps("with it")
  check(less <= first, "it isn't more")
  whole(4, less)
  if less < 40 then
    expect("READ of one more", "BAD_REQUEST", TYPE.READ, range(8, { track = 4, sector = 0, count = less + 1 }))
    local r = { track = 5, sector = 0, count = math.min(less, cbm.sectors_in(5)) }
    local new = {}
    for i = 1, r.count do new[i] = cbm.random_sector() end
    expect("WRITE of as many as fit", "OK", TYPE.WRITE, range(8, r) .. table.concat(new))
    set_sectors(disk, r, table.concat(new))
    read_check("READ it back", 8, r, disk)
  end
  local f = expect("MODULE_LIST", "OK", 0x14, "\0\0\0\0")
  check(#f.payload == 56, "the module is still there")
  expect("MODULE_START with a wrong CRC-32", "BAD_MODULE", 0x13, sent[3])
  check(caps("after it is removed") == first, "it's as many as before")
  whole(6, first)
  expect("MODULE_WRITE", "OK", 0x12, sent[1])
  expect("MODULE_START", "OK", 0x13, sent[2])
  check(caps("with it again") == less, "it's as many as with it before")
  expect("MODULE_START without pages", "OK", 0x13, sent[4])
  check(caps("after that") == first, "it's as many as without a module")
  whole(7, first)
end

function load_helper()
  local info = expect("MODULE_INFO", "OK", 0x15, "").payload
  local function unhex(x) return (x:gsub("..", function (h) return string.char(tonumber(h, 16)) end)) end
  local start
  local t0 = now()
  for l in io.lines(env("DM_MODULE")) do
    local b = unhex(l:sub(3))
    if l:sub(1, 1) == "W" then
      if b:byte(1) < info:byte(5) then check(false, "slot %d is the ROM's", b:byte(1)) return false end
      local f = request(0x12, b:sub(1, 2) .. "\255\0\0\0\0\0" .. b:sub(3))
      if f.status ~= 0 then check(false, "MODULE_WRITE: %s", client.status_name(f.status)) return false end
    else start = info:sub(1, 4) .. "\0\0\0\0" .. b end
  end
  local f = expect("MODULE_START", "OK", 0x13, start)
  if f.status ~= 0 then return false end
  note("RESULT the module's transfer: %.2f s, %d commands missed", now() - t0, device.missed or 0)
  if env("CBM_OP") == "load" then return false end
  return true
end

local function watch()
  -- DM_WATCH has addresses in hex.  Each time one is executed its registers are printed, up to 60 lines
  local lines = 0
  _G.dm_watch = {}
  for at in (env("DM_WATCH") or ""):gmatch("%x+") do
    local a = tonumber(at, 16)
    _G.dm_watch[#_G.dm_watch + 1] = mem:install_read_tap(a, a, "watch" .. at, function ()
      if cpu.state["CURPC"].value == a and lines < 60 then
        lines = lines + 1
        note("%.6f at %04X A=%02X X=%02X Y=%02X P=%02X", now(), a, cpu.state["A"].value, cpu.state["X"].value, cpu.state["Y"].value, cpu.state["P"].value)
      end
    end)
  end
end

-- The drive helper, loaded as or-dm would load it.  CBM_OP is whole, or a number of tracks to read.
function runs.helper()
  STATUS.BAD_MODULE = 9
  connect()
  local head = assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local disk = cbm.random_disk("HP")
  cbm.save_disk(image"helper", disk)
  insert(8, image"helper")
  note("knocks before the helper: %d", head.knocks) ; head.knocks = 0
  if not load_helper() then return end
  read_caps()
  note("RESULT at most %d sectors in a request", MAX_SECTORS)
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  watch()
  insert(8)
  local function whole(what, first, last)
    local began, right, bad, longest, firstr, retries = now(), 0, 0, 0, nil, 0
    for t = first, last do
      local n = cbm.sectors_in(t)
      for s = 0, n - 1, MAX_SECTORS do
        local r = { track = t, sector = s, count = math.min(MAX_SECTORS, n - s) }
        local g = request(TYPE.READ, range(8, r))
        if g.status == 0 and g.payload == disk_sectors(disk, r) then right = right + r.count
        else
          bad = bad + 1
          if bad < 5 then
            note("track %d sector %d: %s %s", t, s, client.status_name(g.status), g.status == 0 and "wrong data" or g.status == STATUS.DRIVE_ERROR and client.failure(g).message or "")
          end
        end
        if not firstr then firstr = g.time else longest = math.max(longest, g.time) end
      end
    end
    note("RESULT %s: %d sectors right, %.1f s, the first request %.2f s, the longest other %.2f s", what, right, now() - began, firstr, longest)
    check(bad == 0, "%s: %d requests failed", what, bad)
  end
  local last = tonumber(env("CBM_OP") or "") or 35
  whole("tracks 1 to " .. last, 1, last)
  check(head.knocks == 0, "knocks: %d, the furthest track %.1f", head.knocks, 1 + (head.furthest or 0) / 2)
  head.knocks = 0
  expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  whole("track 18 after IDENTIFY", 18, 18)
  note("knocks after IDENTIFY: %d", head.knocks)
  eject(8)
  compare_file(image"helper", disk)
end

-- The drive or the computer stops while the drive helper loads or reads, and the next request works.
function runs.helper_stops()
  STATUS.BAD_MODULE = 9
  local head = assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local disk = cbm.random_disk("HS")
  cbm.save_disk(image"stops", disk)
  local function unhex(x) return (x:gsub("..", function (h) return string.char(tonumber(h, 16)) end)) end
  local function load_module()
    local info = expect("MODULE_INFO", "OK", 0x15, "").payload
    local start
    for l in io.lines(env("DM_MODULE")) do
      local b = unhex(l:sub(3))
      if l:sub(1, 1) == "W" then
        local f = request(0x12, b:sub(1, 2) .. "\255\0\0\0\0\0" .. b:sub(3))
        if f.status ~= 0 then check(false, "MODULE_WRITE: %s", client.status_name(f.status)) return end
      else start = info:sub(1, 4) .. "\0\0\0\0" .. b end
    end
    expect("MODULE_START", "OK", 0x13, start)
    read_caps()
  end
  local function some(t) return { track = t, sector = 0, count = math.min(MAX_SECTORS, cbm.sectors_in(t)) } end
  connect()
  load_module()
  for i, c in ipairs { { "the drive is switched off and on", "load", 1.5 }, { "the drive is switched off and on", "read", 0.3 },
                       { "the drive hangs", "read", 0.3 }, { "the computer is reset", "load", 2.5 }, { "the computer is reset", "read", 0.3 } } do
    local what, phase, after = c[1], c[2], c[3]
    print(what .. ", " .. phase)
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
    insert(8, i == 1 and image"stops" or nil)
    if phase == "read" then read_check("the load", 8, some(5), disk) end
    head.knocks = 0
    local computer, sessions, time = what:find("computer"), device.stats.sessions, now() + after
    local co = coroutine.create(function ()
      while now() < time do coroutine.yield() end
      if computer then reset_computer() elseif what:find("hangs") then cbm.halt_drive(8) else cbm.reset_drive(8) end
    end)
    during = function () if coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end end
    local r = some(20)
    local f = request(TYPE.READ, range(8, r), computer and { timeout = 3 } or nil)
    during = nil
    if not check(coroutine.status(co) == "dead", "it stopped before the request ended, %s after %.2f s",
                 f.status == -1 and "no response" or client.status_name(f.status), f.time) then return end
    note("RESULT %s, %s, %.1f s in: %s after %.2f s", what, phase, after, f.status == -1 and "no response" or client.status_name(f.status), f.time)
    if computer then
      check(f.status == -1, "no response")
      began = now()
      while device.stats.sessions == sessions and now() < began + 60 do coroutine.yield() end
      check(device.stats.sessions > sessions, "the ROM has started again, %.1f s", now() - began)
      began = now()
      local list = connect()
      check(#list.payload == 72, "LIST_DRIVES has the drive, %.2f s", list.time)
      load_module()
    else
      check(f.time < 40 and f.status ~= -1, "it ended within 40 s")
      if f.status == STATUS.OK then check(f.payload == disk_sectors(disk, r), "it is right") end
      if what:find("hangs") then cbm.reset_drive(8) end
      wait(3)
      expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
    end
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
    insert(8)
    read_check("READ track 3", 8, some(3), disk)
    read_check("READ track 20", 8, r, disk)
    check(head.knocks == 0, "knocks: %d", head.knocks)
  end
end

-- The computer is reset while the ROM sends a response, at a place that differs each time.  Then the ROM answers again.
function runs.reply_reset()
  connect()
  local disk = cbm.random_disk("RR")
  cbm.save_disk(image"reply", disk)
  insert(8, image"reply")
  read_caps()
  local r = { track = 1, sector = 0, count = math.min(MAX_SECTORS, 8) }
  local f = request(TYPE.READ, range(8, r))
  local all, bad = #f.raw, 0
  note("RESULT a response of %d bytes: %s", all, client.status_name(f.status))
  for i = 1, 24 do
    local sent, at, when = 0, math.random(1, all - 100), nil
    dm_sent = function () sent = sent + 1 end
    local co
    during = function ()
      if sent >= at and not when then when = sent ; co = coroutine.create(reset_computer) end
      if co and coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end
    end
    local sessions = device.stats.sessions
    local began = now()
    local g = request(TYPE.READ, range(8, r), { timeout = 12 })
    note("the READ ended after %.1f s", now() - began)
    wait(4)
    during, dm_sent = nil, nil
    local tries, h = 0
    repeat tries = tries + 1 ; h = request(TYPE.HELLO, "\1\0\0\0", { timeout = 1 }) until h.status == 0 or tries == 5
    check(when and h.status == 0, "reset after %s of %d bytes: %d sessions, HELLO %s at try %d", tostring(when), all, device.stats.sessions - sessions, h.status == -1 and "no response" or client.status_name(h.status), tries)
    if h.status ~= 0 then
      bad = bad + 1 ; print_screen()
      for _ = 1, 5 do note("PC %04X", cpu.state["PC"].value) ; wait(0.03) end
      for n, v in pairs(device.stats) do note("%s = %s", n, tostring(v)) end
      if bad == 2 then return end
      return
    end
  end
end

-- The computer stops while it sends a command to the drive, and starts again.  A drive's DOS keeps the bytes that it
-- had, and the ROM ends that command before it sends another.
function runs.unfinished()
  connect()
  local drive = cbm.drive_cpu(8)
  local space = drive.spaces["program"]
  for _, c in ipairs { { "UI", 1 }, { "I0", 1 }, { "M-R\0\3\1", 1 }, { "M-R\0\3\1", 2 }, { "M-R\0\3\1", 4 } } do
    local text, bytes = c[1], c[2]
    print(string.format("stopped after %d of %d bytes of %s", bytes, #text, text:sub(1, 3)))
    local stopped = false
    dm_command_tap = space:install_write_tap(0x0200 + bytes - 1, 0x0200 + bytes - 1, "command", function (_, data)
      if not stopped and data & 0xFF == text:byte(bytes) then stopped = true ; stop_computer() end
    end)
    local sessions = device.stats.sessions
    local co = coroutine.create(reset_computer)
    during = function () if stopped and coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end end
    local f = request(TYPE.DRIVE_COMMAND, client.drive_command(8, text), { timeout = 8 })
    during = nil
    dm_command_tap:remove()
    if not check(stopped and f.status == -1, "it stopped: %s, %s", tostring(stopped), client.status_name(f.status) or "no response") then return end
    began = now()
    while device.stats.sessions == sessions and now() < began + 60 do coroutine.yield() end
    check(#connect().payload == 72, "LIST_DRIVES has the drive")
    -- ERWORD in a 1541, which isn't 0 while its light flashes for an error
    check(space:read_u8(0x026C) == 0, "the drive's light doesn't flash")
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  end
end

-- The drive stops at a different place in each READ and WRITE, with the bus's lines as they are then.  Each request
-- ends in time, and the next one works once the drive has been switched off and on.  CBM_OP is helper for the drive code.
function runs.dead()
  STATUS.BAD_MODULE = 9
  connect()
  local disk = cbm.random_disk("DD")
  cbm.save_disk(image"dead", disk)
  insert(8, image"dead")
  if env("CBM_OP") == "helper" and not load_helper() then return end
  read_caps()
  local r = { track = 12, sector = 0, count = math.min(MAX_SECTORS, 4) }
  local data = cbm.random_sector():rep(r.count)
  local length, longest = {}, 0
  local cases = { { "READ" }, { "WRITE" } }     -- these only measure
  for op, time in (env("CBM_STOPS") or ""):gmatch("(%u+) ([%d.]+)") do
    for _ = 1, 2 do cases[#cases + 1] = { op, tonumber(time) } end
  end
  if #cases == 2 then
    for _ = 1, 24 do cases[#cases + 1] = { "READ" } ; cases[#cases + 1] = { "WRITE" } end
  end
  for n, case in ipairs(cases) do
    local op, i = case[1], case[2] and n or (n - 1) // 2
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
    insert(8)
    -- So that the drive code is in the drive in every second case, and is loaded in the others
    if i % 2 == 0 then expect("a READ", "OK", TYPE.READ, range(8, { track = 20, sector = 0, count = 1 })) end
    local time = n > 2 and now() + (case[2] or math.random() * length[op])
    local co = coroutine.create(function ()
      while now() < time do coroutine.yield() end
      cbm.halt_drive(8)
    end)
    during = time and function () if coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end end
    local began = now()
    local f = request(TYPE[op], range(8, r) .. (op == "WRITE" and data or ""), { timeout = 200 })
    during = nil
    if n <= 2 then
      check(f.status == STATUS.OK, "%s: %s, %.2f s", op, client.status_name(f.status), f.time)
      length[op] = f.time
    else
      local name = f.status == -1 and "no response" or client.status_name(f.status)
      check(f.status ~= -1 and f.time < 40, "%s, stopped after %.2f s: %s after %.2f s", op, time - began, name, f.time)
      longest = math.max(longest, f.time)
      if f.status == -1 then return end
      while coroutine.status(co) ~= "dead" do assert(coroutine.resume(co)) ; coroutine.yield() end
      cbm.reset_drive(8)
      wait(3)
      expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
    end
  end
  note("RESULT the longest request took %.2f s", longest)
end

-- A 1581 with its drive code.  CBM_OP is the part to run: bad, changed, protected, power, reset or rom.  A bad sector is made
-- in the status of the drive's disk controller.
function runs.helper_1581()
  STATUS.BAD_MODULE = 9
  connect()
  local only = env("CBM_OP")
  local function part(name) local yes = not only or only == "" or only == name ; if yes then print(name) end ; return yes end
  local drive = cbm.drive_cpu(8)
  local space = drive.spaces["program"]
  local disk, other = cbm.random_disk("S1"), cbm.random_disk("S2")
  cbm.save_disk(image"sides", disk)
  cbm.save_disk(image"other", other)
  insert(8, image"sides")

  -- The controller: $6000 the command and the status, $6001 the track from 0, $6002 the sector of 512 bytes from 1
  local command, faulty, faults_seen, writes = 0, nil, 0, 0
  _G.drive_taps = {
    space:install_write_tap(0x6000, 0x6000, "command", function (_, data)
      command = data & 0xF0
      if command & 0xE0 == 0xA0 then writes = writes + 1 end
    end),
    space:install_read_tap(0x6000, 0x6000, "status", function (_, data)
      if faulty and command & 0xE0 == 0x80 and data & 1 == 0 and space:read_u8(0x6001) == faulty.track - 1
         and space:read_u8(0x6002) == faulty.sector then
        faults_seen = faults_seen + 1
        return data | faulty.status
      end
    end) }

  -- Whether the drive has our program: what is in its RAM from $0700 is the same as after the first load
  local program
  local function in_ram()
    local t = {}
    for a = 0x0700, 0x07FF do t[#t + 1] = string.char(space:read_u8(a)) end
    return table.concat(t)
  end
  local function whole(t, s, n) return { track = t, sector = s or 0, count = n or math.min(MAX_SECTORS, 20) } end
  local function start(d)
    if not load_helper() then return false end
    read_caps()
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
    insert(8)
    read_check("READ with the drive code", 8, whole(20), d)
    if not program then program = in_ram() end
    return check(in_ram() == program, "the drive has it")
  end
  local function result(f)
    if f.status == -1 then return "no response" end
    local name = client.status_name(f.status)
    if f.status ~= STATUS.DRIVE_ERROR then return name end
    local e = client.failure(f)
    return string.format("%s, %s, DONE %s", name, e.message, tostring(e.done))
  end
  local function new_data(r) local t = {} ; for i = 1, r.count do t[i] = cbm.random_sector() end ; return table.concat(t) end
  local function write(r, timeout) local data = new_data(r) ; return request(TYPE.WRITE, range(8, r) .. data, { timeout = timeout or 90 }), data end

  -- Bad sectors, with the DOS and then with the drive code
  local kinds = { { "a wrong checksum", 0x08, "23" }, { "no such sector", 0x10, "20" } }
  local cases = { { 5, 3, 0, 20 }, { 5, 3, 4, 1 }, { 5, 3, 5, 1 }, { 5, 3, 20, 20 }, { 5, 3, 2, 5 }, { 5, 3, 6, 4 }, { 5, 10, 0, 20 }, { 5, 1, 0, 20 } }
  local function bad(what)
    for k, kind in ipairs(kinds) do
      for i, c in ipairs(cases) do
        local r = { track = c[1], sector = c[3], count = math.min(c[4], MAX_SECTORS) }
        faulty = { track = c[1], sector = c[2], status = kind[2] }
        faults_seen = 0
        local f = request(TYPE.READ, range(8, r), { timeout = 90 })
        -- The DOS reads the whole side, so its request fails at the first sector wherever the bad one is
        local first = math.max(r.sector, r.sector // 20 * 20 + c[2] * 2 - 2)
        local hit = r.sector % 20 < c[2] * 2 and r.sector % 20 + r.count > c[2] * 2 - 2
        if what == "the DOS" then first, hit = r.sector, true end
        local want = hit and string.format("DRIVE_ERROR, %s,READ ERROR,%02d,%02d, DONE %d", kind[3], r.track, first, first - r.sector) or "OK"
        local text = result(f)
        check(text == want and faults_seen > 0, "%s, %s, sectors %d to %d of track %d: %s, %.2f s", what, kind[1],
              r.sector, r.sector + r.count - 1, r.track, text, f.time)
        if f.status == 0 then check(f.payload == disk_sectors(disk, r), "it's right") end
        faulty = nil
        read_check("the next track", 8, whole(c[1] + 1), disk)
      end
    end
  end
  read_caps()
  -- The DOS writes the last side some time after the request.  UI, which IDENTIFY sends, throws away what it hasn't written
  if only == "unwritten" then
    local function command(text) return request(TYPE.DRIVE_COMMAND, client.drive_command(8, text), { timeout = 40 }) end
    for _, c in ipairs { { "nothing" }, { "the job", true } } do
      for i = 1, 4 do
        local r = whole(40 - i, 3, 5)
        local f, data = write(r)
        check(f.status == 0, "WRITE: %s, %.2f s", result(f), f.time)
        local now0 = now()
        if c[2] then
          command("M-W\9\0\1\xA2")
          local s = client.reply(command("M-R\9\0\1")):byte(1) or 255
          check(s < 2, "the job's result %d, %.2f s", s, now() - now0)
        end
        if i % 2 == 0 then wait(0.15 * i) end
        if i == 3 then cbm.reset_drive(8) ; wait(3) end
        expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
        expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
        f = request(TYPE.READ, range(8, r), { timeout = 40 })
        -- Without the job a reset loses it, and how often LIST_DRIVES does depends on the time
        check(f.status == 0 and (f.payload == data or not c[2]), "%s before %s: what was written is %s", c[1], i == 3 and "the drive is reset" or "LIST_DRIVES and IDENTIFY",
              f.payload == data and "there" or f.payload == disk_sectors(disk, r) and "lost" or "damaged")
        set_sectors(disk, r, f.payload)
      end
    end
    return
  end
  if part("bad") then bad("the DOS") end
  local own = env("CBM_STEP") == "dos"          -- the drive's own DOS, to compare
  if not own and not start(disk) then return end
  if not only or only == "bad" then bad("the drive code") ; check(in_ram() == program, "the drive still has the drive code") end

  if part("changed") then
    for _, op in ipairs { "READ", "WRITE" } do
      cbm.images[8]:unload() ; wait(1)
      cbm.images[8]:load(DISKS .. "/" .. image"other") ; wait(1)
      local r = whole(5)
      for _ = 1, 2 do
        local f = op == "READ" and request(TYPE.READ, range(8, r)) or write(r)
        check(f.status == 0x13, "%s of another disk: %s, %.2f s", op, result(f), f.time)
      end
      insert(8)
      read_check("READ after I0", 8, r, other)
      eject(8)
      compare_file(image"other", other)
      cbm.images[8]:load(DISKS .. "/" .. image"sides") ; wait(1) ; insert(8)
      -- In the middle of a request
      -- Not while the DOS's own job writes: the 1581's ROM can stop if the disk goes out then
      for i = 1, op == "READ" and 8 or 6 do
        -- The last side has no next one that the drive reads ahead once the request has ended
        local r, done = op == "READ" and i > 4 and whole(80, 20) or whole(30 + i), false
        -- MAME crashes if the disk goes at some moments, and 0.30 s is one
        local after = 0.15 * i + 0.04
        local at, back = now() + after, nil
        during = function ()
          if not done and now() >= at then done = true ; cbm.images[8]:unload() ; back = now() + 0.5 end
          if back and now() >= back then back = nil ; cbm.images[8]:load(DISKS .. "/" .. image"other") end
        end
        local f, data
        if op == "READ" then f = request(TYPE.READ, range(8, r)) else f, data = write(r) end
        if f.status == STATUS.DRIVE_TIMEOUT then
          local function hex(a, n) local t = {} ; for k = 0, n - 1 do t[#t + 1] = string.format("%02X", space:read_u8(a + k)) end ; return table.concat(t, " ") end
          note("the drive is at %04X, stack %02X: %s", drive.state["PC"].value, drive.state["SP"].value, hex(0x100 + (drive.state["SP"].value & 0xFF) + 1, 14))
          note("lines %s, controller %s, port %s, jobs %s, $25 %s", hex(0x4001, 1), hex(0x6000, 3), hex(0x4000, 1), hex(0x02, 9), hex(0x25, 1))
          if env("CBM_STEP") == "one" or own then return end
        end
        check(f.status == 0x13 or f.status == 0 and (op == "WRITE" or f.payload == disk_sectors(disk, r)), "%s, changed after %.2f s: %s, %.2f s", op, after, result(f), f.time)
        if op == "WRITE" and f.status == 0 then set_sectors(disk, r, data) end
        while back or not done do coroutine.yield() end
        during = nil
        wait(1)
        if f.status == 0 then
          f = request(TYPE.READ, range(8, whole(3)))
          check(f.status == 0x13, "the next READ: %s", result(f))
        end
        insert(8)
        read_check("the other disk", 8, r, other)
        cbm.images[8]:unload() ; wait(1)
        compare_file(image"other", other)
        cbm.images[8]:load(DISKS .. "/" .. image"sides") ; wait(1) ; insert(8)
        if op == "WRITE" and f.status ~= 0x13 or op == "READ" then read_check("the first disk", 8, r, disk)
        else                                -- the side that was being written can have either
          f = request(TYPE.READ, range(8, r))
          note("the side that was being written: %s, %s", result(f), f.payload == disk_sectors(disk, r) and "as it was" or data and f.payload == data and "as it was sent" or "damaged")
          f, data = write(r) ; check(f.status == 0, "WRITE it again: %s", result(f)) ; set_sectors(disk, r, data)
        end
      end
    end
  end

  if part("protected") then
    eject(8)
    cbm.save_disk(image"protected", other)
    os.execute("chmod 444 '" .. DISKS .. "/" .. image"protected" .. "'")
    insert(8, image"protected")
    writes = 0
    for _, r in ipairs { whole(5), whole(40, 0, 1), whole(80, 39, 1) } do
      local f = write(r)
      check(f.status == 0x14 and writes == 0, "WRITE: %s, %d writes of the controller, %.2f s", result(f), writes, f.time)
      read_check("READ it", 8, r, other)
    end
    eject(8)
    compare_file(image"protected", other)
    insert(8, image"sides")
    local r = whole(5) ; local f, data = write(r)
    check(f.status == 0, "WRITE to the first disk: %s", result(f)) ; set_sectors(disk, r, data)
  end

  -- The drive is switched off and on before a request and in it
  local function again(what, d) check(#expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0").payload == 72, "it has the drive") ; expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0") ; insert(8) ; read_check(what, 8, whole(3), d) end
  if part("power") then
    for _, op in ipairs { "READ", "WRITE" } do
      reset_drive(8)
      local r = whole(6)
      local f = op == "READ" and request(TYPE.READ, range(8, r)) or write(r)
      check(f.status ~= -1 and f.status ~= 0 and f.time < 40, "%s after off and on: %s, %.2f s", op, result(f), f.time)
      again("READ after it", disk)
      read_check("READ the track", 8, r, disk)
      check(in_ram() == program, "the drive has the drive code again")
      for i = 1, 10 do
        r = whole(50 + i)
        local switched, at = false, now() + 0.2 * i - 0.1
        during = function ()
          if not switched and now() >= at then
            switched = true
            local co = coroutine.create(function () cbm.reset_drive(8) end)
            during = function () if coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end end
          end
        end
        local data
        if op == "READ" then f = request(TYPE.READ, range(8, r)) else f, data = write(r) end
        for _ = 1, 110 do coroutine.yield() end
        during = nil
        check(f.status ~= -1 and f.time < 40 and (f.status ~= 0 or op == "WRITE" or f.payload == disk_sectors(disk, r)),
              "%s, off and on after %.1f s%s: %s, %.2f s", op, 0.2 * i - 0.1, switched and "" or ", it had ended", result(f), f.time)
        wait(3)
        again("READ after it", disk)
        f = request(TYPE.READ, range(8, r))
        local as = f.payload == disk_sectors(disk, r) and "as it was" or f.payload == data and "as it was sent" or "damaged"
        check(as == "as it was" or op == "WRITE", "the track is %s", as)
        if op == "WRITE" then f, data = write(r) ; check(f.status == 0, "WRITE it again: %s", result(f)) ; set_sectors(disk, r, data) end
      end
    end
    eject(8) ; compare_file(image"sides", disk) ; insert(8, image"sides")
  end

  -- The computer is reset in a request, and starts again with the drive as it was
  if part("reset") then
    for _, op in ipairs { "READ", "WRITE", "load" } do
      for i = 1, 8 do
        local r = whole(60 + i)
        if op == "load" then reset_drive(8) ; again("READ with the DOS", disk) ; load_helper() ; expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0") end
        local sessions, at, co = device.stats.sessions, now() + (op == "load" and 0.35 or 0.22) * i - 0.1, nil
        during = function ()
          if not co and now() >= at then co = coroutine.create(reset_computer) end
          if co and coroutine.status(co) ~= "dead" then assert(coroutine.resume(co)) end
        end
        local f, data
        if op == "WRITE" then f, data = write(r, 10) else f = request(TYPE.READ, range(8, r), { timeout = 10 }) end
        while not co or coroutine.status(co) ~= "dead" do coroutine.yield() end
        during = nil
        local began = now()
        while device.stats.sessions == sessions and now() < began + 60 do coroutine.yield() end
        -- A request while the ROM starts, until it answers.  The time is T_RESP
        local first = request(TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 10 })
        for k = 1, 20 do
          if first.status ~= -1 then break end
          if k == 4 or k == 12 then
            local s = {} ; for a = 0, 9 do s[#s + 1] = string.format("%02X", space:read_u8(0x100 + (drive.state["SP"].value + 1 + a & 0xFF))) end
            note("no answer for %.0f s: the drive is at %04X, stack %s, lines %02X", now() - began, drive.state["PC"].value, table.concat(s, " "), space:read_u8(0x4001))
          end
          first = request(TYPE.LIST_DRIVES, "\0\0\0\0", { timeout = 10 })
        end
        check(now() - began < 20 and #connect().payload == 72, "%s, reset after %.2f s: LIST_DRIVES has the drive, %.1f s", op, at - began, now() - began)
        if not start(disk) then return end
        f = request(TYPE.READ, range(8, r))
        local as = f.payload == disk_sectors(disk, r) and "as it was" or f.payload == data and "as it was sent" or "damaged"
        check(as == "as it was" or op == "WRITE" and as ~= "damaged", "the track is %s", as)
        if as == "as it was sent" then set_sectors(disk, r, data) end
      end
    end
    eject(8) ; compare_file(image"sides", disk) ; insert(8, image"sides")
  end

  -- A drive with another ROM, by its first two bytes and by a byte that the loader's sum has
  if part("rom") then
    local region
    for tag, r in pairs(manager.machine.memory.regions) do if tag:find("iec8") and r.size == 0x8000 then region = r end end
    if not check(region, "the drive's ROM") then return end
    for i, c in ipairs { { "another number", 0x0001 }, { "another sum", 0x4BAD } } do
      local was = region:read_u8(c[2])
      reset_drive(8)
      -- The number is what the ROM has.  The DOS runs the code that the sum is of, so only the loader, at $0500, reads another byte
      if i == 1 then region:write_u8(c[2], was ~ 0x20)
      else
        drive_sum = space:install_read_tap(c[2] + 0x8000, c[2] + 0x8000, "sum", function (_, data)
          if drive.state["PC"].value >> 8 == 5 then return data ~ 0x20 end
        end)
      end
      for a = 0x0700, 0x07FF do space:write_u8(a, 0) end
      expect("LIST_DRIVES", "OK", TYPE.LIST_DRIVES, "\0\0\0\0")
      local f = expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
      insert(8)
      for _, r in ipairs { whole(10), whole(10, 20), whole(11, 3, 5) } do
        f = request(TYPE.READ, range(8, r), { timeout = 200 })
        check(f.status == 0 and f.payload == disk_sectors(disk, r), "%s, READ: %s, %.2f s", c[1], result(f), f.time)
      end
      check(in_ram() ~= program, "%s: the drive doesn't have the drive code", c[1])
      local r = whole(12, 4, 5)
      local data ; f, data = write(r, 200)
      -- IDENTIFY has told the ROM that changes of this drive's disk are detected, so its own code never writes to it
      check(f.status == (i == 1 and 0 or 0x13), "%s, WRITE: %s, %.2f s", c[1], result(f), f.time)
      if f.status == 0 then set_sectors(disk, r, data) end
      read_check("READ it back", 8, r, disk)
      region:write_u8(c[2], was)
      if drive_sum then drive_sum:remove() end
    end
    reset_drive(8) ; again("READ with the right ROM", disk)
    eject(8) ; compare_file(image"sides", disk)
  end
end

-- Space pressed and released while a READ runs.  The screen changes once after it.  CBM_OP is helper for the drive code.
function runs.space()
  STATUS.BAD_MODULE = 9
  connect()
  local disk = cbm.random_disk("SP")
  cbm.save_disk(image"space", disk)
  insert(8, image"space")
  if env("CBM_OP") == "helper" and not load_helper() then return end
  read_caps()
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  read_check("the first READ", 8, { track = 5, sector = 0, count = 1 }, disk)
  wait(1)
  press_space()                         -- and now none is held
  wait(2)
  for i, after in ipairs { 0.05, 0.15, 0.25 } do
    local which = mem:read_u8(SCR_WHICH)
    local time, down, up = now() + after, nil, nil
    during = function ()
      if not down and now() >= time then down = now() ; space_key:set_value(1) end
      if down and not up and now() >= down + 0.1 then up = now() ; space_key:clear_value() end
    end
    read_check("READ", 8, { track = 10 + i, sector = 0, count = math.min(MAX_SECTORS, cbm.sectors_in(10 + i)) }, disk)
    during = nil
    check(up ~= nil, "Space was pressed and released before the response")
    if not up then space_key:clear_value() end
    wait(2)
    check(mem:read_u8(SCR_WHICH) == (which + 1) % 3, "the screen was %d and is %d", which, mem:read_u8(SCR_WHICH))
  end
end

-- What the DOS does after the helper has used the drive.  The helper detects a changed disk, so the DOS doesn't write to
-- the drive while it's loaded.  After it's removed and IDENTIFY, the DOS writes, and it has lost its buffer.
function runs.helper_dos()
  STATUS.BAD_MODULE = 9
  connect()
  local head = assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local disk = cbm.random_disk("HP")
  cbm.save_g64("helper.g64", disk, "HP", { [5] = { [3] = 23 } })
  insert(8, "helper.g64")
  note("knocks before the helper: %d", head.knocks) ; head.knocks = 0
  if not load_helper() then return end
  read_caps()
  local function read(what, t, s, n)
    local r = { track = t, sector = s, count = n or 3 }
    local f = expect(what, "OK", TYPE.READ, range(8, r))
    check(f.payload == disk_sectors(disk, r), "%s: the data", what)
  end
  local function no_write(what, t, s)
    local r = { track = t, sector = s, count = 1 }
    local f = request(TYPE.WRITE, range(8, r) .. cbm.random_sector())
    check(f.status == 0x13, "%s: %s, MEDIA_CHANGED", what, client.status_name(f.status))
    read(what .. ", read again", t, s, 1)
  end
  local function remove()
    local info = expect("MODULE_INFO", "OK", 0x15, "").payload
    expect("MODULE_START without pages", "OK", 0x13, info:sub(1, 4) .. "\0\255" .. ("\0"):rep(50))
    expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  end
  local function write(what, t, s)
    local r, data = { track = t, sector = s, count = 1 }, cbm.random_sector()
    expect(what, "OK", TYPE.WRITE, range(8, r) .. data)
    set_sectors(disk, r, data)
    read(what .. ", read again", t, s, 1)
  end
  read("READ by the DOS, before IDENTIFY", 10, 0)
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  read("READ by the helper", 11, 0)
  write("WRITE with the helper loaded", 12, 4)
  expect_failure("READ by the helper of a bad sector", "DRIVE_ERROR", "23", TYPE.READ, range(8, { track = 5, sector = 2, count = 3 }))
  write("WRITE after the error", 13, 4)
  read("READ by the DOS after the error", 13, 7, 1)
  expect_failure("the bad sector again", "DRIVE_ERROR", "23", TYPE.READ, range(8, { track = 5, sector = 2, count = 3 }))
  remove()
  write("WRITE by the DOS, the helper removed", 14, 4)
  read("READ by the DOS, the helper removed", 11, 0)
  check(head.knocks == 0, "knocks: %d", head.knocks)
end

-- The drive helper writes a whole disk, reads it back, and the DOS's own view of it is what MAME saves.  CBM_OP is whole, or a number of tracks
function runs.helper_write(g64)
  STATUS.BAD_MODULE = 9
  connect()
  local head = assert(loadfile(HERE .. "/head.lua"))(cbm.drive_cpu(8))
  local disk, new = cbm.random_disk("HW"), cbm.random_disk("HW")
  local name = g64 and "hwrite.g64" or image"hwrite"
  if g64 then cbm.save_g64(name, disk, "HW", {}) cbm.save_g64("before.g64", disk, "HW", {}) cbm.save_disk("new.d64", new) else cbm.save_disk(name, disk) end
  insert(8, name)
  head.knocks = 0
  if not load_helper() then return end
  read_caps()
  watch()
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  local last = g64 and 10 or tonumber(env("CBM_OP") or "") or 35
  local function whole(what, type)
    local began, bad, first, longest = now(), 0, nil, 0
    for t = 1, last do
      local n = cbm.sectors_in(t)
      for s = 0, n - 1, MAX_SECTORS do
        local r = { track = t, sector = s, count = math.min(MAX_SECTORS, n - s) }
        local data = disk_sectors(new, r)
        local g = request(type, type == TYPE.WRITE and range(8, r) .. data or range(8, r))
        if type == TYPE.WRITE and g.status == 0 then set_sectors(disk, r, data) end
        if g.status ~= 0 or type == TYPE.READ and g.payload ~= data then
          bad = bad + 1
          note("FAILED %s track %d sector %d: %s %s", what, t, s, client.status_name(g.status), g.status == 0 and "wrong data" or g.status == STATUS.DRIVE_ERROR and client.failure(g).message or "")
        end
        if not first then first = g.time else longest = math.max(longest, g.time) end
      end
    end
    note("RESULT %s, %d tracks, %d sectors in a request: %.1f s, the first request %.2f s, the longest other %.2f s", what, last, MAX_SECTORS, now() - began, first, longest)
    check(bad == 0, "%s: %d requests failed", what, bad)
  end
  local stored, tap = {}, nil
  if g64 then
    tap = cbm.drive_cpu(8).spaces["program"]:install_write_tap(0x1C01, 0x1C01, "h1", function (_, v) stored[#stored + 1] = string.char(v) end)
  end
  whole("written", TYPE.WRITE)
  if tap then tap:remove() cbm.save_disk("stored.bin", stored) end
  whole("read back", TYPE.READ)
  check(head.knocks == 0, "knocks: %d", head.knocks)
  eject(8)
  if not g64 then compare_file(name, disk) end
end

function runs.helper_g64() return runs.helper_write(true) end

-- helper_write's disk and data on tracks 1 to 10, written by the ROM through the DOS with no module.
function runs.dos_write(g64)
  connect()
  local disk, new = cbm.random_disk("HW"), cbm.random_disk("HW")
  local name = g64 and "dwrite.g64" or image"dwrite"
  if g64 then cbm.save_g64(name, disk, "HW", {}) cbm.save_disk("new.d64", new) else cbm.save_disk(name, disk) end
  insert(8, name)
  read_caps()
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  local function pass(what, type, per)
    local bad = 0
    for t = 1, 10 do
      local n = cbm.sectors_in(t)
      for s = 0, n - 1, per do
        local r = { track = t, sector = s, count = math.min(per, n - s) }
        local data = disk_sectors(new, r)
        local g = request(type, type == TYPE.WRITE and range(8, r) .. data or range(8, r))
        if type == TYPE.WRITE and g.status == 0 then set_sectors(disk, r, data) end
        if g.status ~= 0 or type == TYPE.READ and g.payload ~= data then
          bad = bad + 1
          note("FAILED %s track %d sector %d: %s %s", what, t, s, client.status_name(g.status), g.status == 0 and "wrong data" or g.status == STATUS.DRIVE_ERROR and client.failure(g).message or "")
        end
      end
    end
    note("RESULT %s through the DOS, tracks 1 to 10: %d requests failed", what, bad)
    check(bad == 0, "%s: %d requests failed", what, bad)
  end
  local stored = {}
  local tap = g64 and cbm.drive_cpu(8).spaces["program"]:install_write_tap(0x1C01, 0x1C01, "h1", function (_, v) stored[#stored + 1] = string.char(v) end)
  local jobs, verifies = {}, 0
  local jtap = g64 and cbm.drive_cpu(8).spaces["program"]:install_write_tap(0x0000, 0x0005, "h1j", function (at, v)
    if v > 1 and v < 0x80 then jobs[v] = (jobs[v] or 0) + 1 end
  end)
  pass("written", TYPE.WRITE, MAX_SECTORS)
  if jtap then jtap:remove() for v, n in pairs(jobs) do note("RESULT drive job ended with code %02X: %d times", v, n) end end
  if tap then tap:remove() cbm.save_disk("stored.bin", stored) end
  pass("read back", TYPE.READ, 1)
  eject(8)
  if not g64 then compare_file(name, disk) end
end

function runs.dos_g64() return runs.dos_write(true) end

-- Writes beside whole disks: the ROM's own code after the helper, a protected disk and a changed one.
function runs.helper_write2()
  STATUS.BAD_MODULE = 9
  connect()
  local disk = cbm.random_disk("H2")
  cbm.save_disk(image"hw2", disk)
  insert(8, image"hw2")
  if not load_helper() then return end
  read_caps()
  watch()
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  local function write(what, t, s, n)
    local r, data = { track = t, sector = s, count = n or 1 }, ""
    for _ = 1, r.count do data = data .. cbm.random_sector() end
    local f = request(TYPE.WRITE, range(8, r) .. data)
    check(f.status == 0, "%s: %s", what, client.status_name(f.status))
    if f.status == 0 then set_sectors(disk, r, data) end
    f = request(TYPE.READ, range(8, r))
    check(f.status == 0 and f.payload == disk_sectors(disk, r), "%s, read back: %s", what, client.status_name(f.status))
  end
  write("WRITE", 12, 4)
  write("WRITE on track 35", 35, 16)
  write("WRITE on track 1", 1, 0, 2)
  local seed, mask = 0x01020304, 0xFFFFFFFF
  local r = { track = 20, sector = 2, count = 3 }
  local f = request(TYPE.WRITE_TEST, client.test_request(8, r, seed, mask))
  note("RESULT WRITE_TEST_PATTERN with the helper loaded: %s", client.status_name(f.status))
  local wrote = f.status == 0
  f = request(TYPE.VERIFY_TEST, client.test_request(8, r, seed, mask))
  note("RESULT VERIFY_TEST_PATTERN with the helper loaded: %s", client.status_name(f.status))
  write("WRITE after the test patterns", 21, 3)
  f = request(TYPE.READ, range(8, r))
  if wrote then
    if f.status == 0 then set_sectors(disk, r, f.payload) end
  else check(f.payload == disk_sectors(disk, r), "the test pattern's sectors haven't changed") end
  eject(8)
  compare_file(image"hw2", disk)
  print("a disk that is changed")
  local dmem = cbm.drive_cpu(8).spaces["program"]
  local function sensor(w) note("%s: $1C00 %02X, CHANGED %02X, SENSOR %02X, HAVE %02X", w, dmem:read_u8(0x1C00), dmem:read_u8(0x1C), dmem:read_u8(0x1E), dmem:read_u8(0x0E)) end
  sensor("out")
  local other = cbm.random_disk("OT")
  cbm.save_disk(image"hw3", other)
  wait(1)
  sensor("out for 1 s")
  cbm.images[8]:load(DISKS .. "/" .. image"hw3")
  sensor("in")
  wait(2)
  sensor("in for 2 s")
  f = request(TYPE.WRITE, range(8, { track = 12, sector = 4, count = 1 }) .. cbm.random_sector())
  sensor("after the write")
  check(f.status == 0x13, "WRITE to another disk: %s", client.status_name(f.status))
  eject(8)
  compare_file(image"hw3", other)
  print("a write-protected disk")
  cbm.save_disk(image"hwp", other)
  os.execute("chmod 444 '" .. DISKS .. "/" .. image"hwp" .. "'")
  insert(8, image"hwp")
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  insert(8)
  f = request(TYPE.WRITE, range(8, { track = 12, sector = 4, count = 1 }) .. cbm.random_sector())
  check(f.status == 0x14, "WRITE to a protected disk: %s", client.status_name(f.status))
  eject(8)
  compare_file(image"hwp", other)
end

-- Loads test-slot/slot_calls.s into slot 2 and has it call each of the ROM's routines from there.  VIC-20 with 8K.
function runs.slot()
  connect()
  local disk = cbm.random_disk("SC")
  cbm.save_disk(image"slot", disk)
  insert(8, image"slot")
  read_caps()
  local info = expect("MODULE_INFO", "OK", 0x15, "").payload
  local t0, first = now(), true
  for l in io.lines(env("DM_MODULE")) do
    local b = l:sub(3):gsub("..", function (h) return string.char(tonumber(h, 16)) end)
    if l:sub(1, 1) == "W" then
      expect("MODULE_WRITE", "OK", 0x12, b:sub(1, 2) .. "\255" .. (first and "\1" or "\0") .. "\0\0\0\0" .. b:sub(3))
      first = false
    else expect("MODULE_START", "OK", 0x13, info:sub(1, 4) .. b:sub(1, 1) .. "\0\0\0" .. b) end
  end
  note("RESULT loaded in %.2f s", now() - t0)
  for round = 1, 2 do
    local f = expect("the module's request", "OK", 0x7E, "")
    local p = f.payload
    if not check(#p == 19 * 4 + 40, "%d bytes", #p) then return end
    local names = { "POLL", "CLOCK", "PART", "BEGIN", "AT", "PUT", "BLOCK", "FIND", "IDENTIFY", "DRIVE_COMMAND", "TRANSFER", "SECTOR_RESULT",
                    "LISTEN", "SEND", "SEND the last", "UNLISTEN", "TALK", "RECEIVE", "UNTALK" }
    local never = { CLOCK = true, BEGIN = true, AT = true, PUT = true, BLOCK = true }
    for i, name in ipairs(names) do
      local c, a, x, mark = p:byte(i * 4 - 3, i * 4)
      check(mark == 0x5A and (never[name] or c == (name == "SECTOR_RESULT" and 1 or 0)), "%s from the slot: carry %d, A %02X, X %02X", name, c, a, x)
    end
    check(p:sub(77, 92) == disk_sectors(disk, { track = 5, sector = 3, count = 1 }):sub(1, 16), "sector 3 is right")
    check(p:sub(93, 108) == disk_sectors(disk, { track = 5, sector = 4, count = 1 }):sub(1, 16), "sector 4 is right")
    check(p:sub(109, 111) == "00,", "the reply to I0 is %q", p:sub(109, 112))
    check(p:sub(113, 116) == "PART", "PART copied its page")
  end
  expect("NOP", "OK", TYPE.NOP)
  check(device.active() == 0, "image 1 is served")
  wait(1)
  print(screen_row(0))
end

-- The requests for modules without a module, and WRITE_SET, on drive 8.
function runs.modules()
  connect()
  read_caps()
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
  f = expect("MODULE_LIST from place 7", "OK", 0x14, "\7\0\0\0")
  check(#f.payload == 12, "no modules")
  expect("MODULE_LIST without FIRST", "BAD_REQUEST", 0x14, "")
  for s = 0, slot - 1 do
    expect("MODULE_WRITE to slot " .. s .. ", which is the ROM's", "BAD_REQUEST", 0x12, string.char(s, 4, 255, 0, 0, 0, 0, 0) .. ("x"):rep(256))
  end
  expect("NOP after them", "OK", TYPE.NOP)
  expect("MODULE_START of another build", "UNSUPPORTED", 0x13, ("\0"):rep(56))

  local disk = cbm.random_disk("WS")
  cbm.save_disk(image"set", disk)
  insert(8, image"set")
  local one = { track = 9, sector = 2, count = 1 }
  f = expect("READ with TRIES 1", "OK", TYPE.READ, range(8, { track = 9, sector = 2, count = 1, option = 1 }))
  check(f.payload == disk_sectors(disk, one), "it matches the disk")
  if MAX_SECTORS >= 4 then
    local r, a, b = { track = 9, sector = 3, count = 9 }, cbm.random_sector(), cbm.random_sector()
    expect("WRITE_SET of sectors 4 and 11", "OK", 0x16, range(8, r) .. a .. b .. "\2\1\0\0")
    set_sectors(disk, { track = 9, sector = 4, count = 1 }, a)
    set_sectors(disk, { track = 9, sector = 11, count = 1 }, b)
    expect("an empty set", "BAD_REQUEST", 0x16, range(8, r) .. a .. "\0\0\0\0")
    expect("a set with a sector too few", "BAD_REQUEST", 0x16, range(8, r) .. a .. "\2\1\0\0")
    read_check("READ it back", 8, { track = 9, sector = 0, count = math.min(MAX_SECTORS, 21) }, disk)
  end
  eject(8)
  compare_file(image"set", disk)
end

-- A set's request: the range from the first sector to the last, and its bits.
local function set_request(track, set, data, bits)
  local n = 0
  for _, s in ipairs(set) do n = n | 1 << (s - set[1]) end
  return range(8, { track = track, sector = set[1], count = set[#set] - set[1] + 1 }) .. (data or "") .. (bits or string.pack("<I4", n))
end

-- READ_SET and WRITE_SET, by the helper or by the ROM.
local function sets(disk, tracks)
  local function data_of(t, set)
    local d = ""
    for _, s in ipairs(set) do d = d .. disk_sectors(disk, { track = t, sector = s, count = 1 }) end
    return d
  end
  local lost = 0
  for _, t in ipairs(tracks) do
    for _, set in ipairs { { 0, 5, 10 }, { 2, 3, 16 }, { 7 }, { 1, 15 } } do
      local f = expect(("READ_SET of track %d %s"):format(t, table.concat(set, ",")), "OK", 0x17, set_request(t, set))
      check(f.payload == data_of(t, set), "it matches the disk")
    end
    local set, data = { 1, 6, 11 }, cbm.random_sector() .. cbm.random_sector() .. cbm.random_sector()
    local f = request(0x16, set_request(t, set, data))
    note("RESULT WRITE_SET of three on track %d: %s", t, client.status_name(f.status))
    if f.status == 0 then
      for i, s in ipairs(set) do set_sectors(disk, { track = t, sector = s, count = 1 }, data:sub(i * 256 - 255, i * 256)) end
      f = expect("READ_SET of them", "OK", 0x17, set_request(t, set))
      check(f.payload == data, "they are what was written")
      f = expect("READ of the first and the one before", "OK", TYPE.READ, range(8, { track = t, sector = 0, count = 2 }))
      check(f.payload == data_of(t, { 0, 1 }), "it matches the disk")
    else lost = lost + 1 end
  end
  check(lost < #tracks, "%d of %d WRITE_SETs failed", lost, #tracks)
  local t, one = tracks[1], cbm.random_sector()
  expect("READ_SET, empty", "BAD_REQUEST", 0x17, set_request(t, { 1, 6 }, nil, "\0\0\0\0"))
  expect("READ_SET with data", "BAD_REQUEST", 0x17, set_request(t, { 1 }, one))
  expect("READ_SET without a set", "BAD_REQUEST", 0x17, range(8, { track = t, sector = 1, count = 3 }))
  expect("WRITE_SET with a sector too few", "BAD_REQUEST", 0x16, set_request(t, { 1, 6 }, one))
  if MAX_SECTORS == 3 then expect("READ_SET of four", "BAD_REQUEST", 0x17, set_request(t, { 1, 4, 7, 10 })) end
  expect("NOP after them", "OK", TYPE.NOP)
end

-- Sets with the helper loaded.
function runs.helper_set()
  STATUS.BAD_MODULE = 9
  connect()
  local disk = cbm.random_disk("HS")
  cbm.save_disk(image"hset", disk)
  insert(8, image"hset")
  if not load_helper() then return end
  read_caps()
  note("RESULT at most %d sectors in a request", MAX_SECTORS)
  expect("IDENTIFY", "OK", TYPE.IDENTIFY, "\8\0\0\0")
  watch()
  insert(8)
  sets(disk, { 5, 12, 20, 27, 33 })
end

-- Sets without a module.
function runs.set()
  connect()
  read_caps()
  local disk = cbm.random_disk("NS")
  cbm.save_disk(image"nset", disk)
  insert(8, image"nset")
  sets(disk, { 5, 33 })
end

-- The screens when something is missing.  There is no drive.
function runs.states()
  local lines = IS_C64 and { 21, 22, 17 } or { 19, 20, 15 }
  device.deaf = true
  while not on_screen("One ROM not found") and now() < 30 do coroutine.yield() end
  wait(0.2)
  check_foot(false)
  dump("not-found")
  device.deaf = false
  connect()
  press_space()
  press_space()
  wait(1)
  print("One ROM stops answering")
  device.deaf = true
  wait(2)
  check_screen("The device stopped")
  dump("lost")
  device.restart()
  device.deaf = false
  wait(12)
  check(screen_row(lines[1]) ~= "" and not on_screen("The device stopped"), "then %s", screen_row(lines[1]))
  check(tonumber(value_on(IS_C64 and 17 or 15)) > 0, "RBCP resets is %s", value_on(IS_C64 and 17 or 15))
  press_space()
  wait(1)
  check_screen("onerom.org/u/dm")
end

-- Image 2 in a slot, on a VIC-20, which switches to it for each call.  There is no drive.
function runs.switch()
  connect()
  local GROUP, SWITCH_SLOT = 0x02, 0x01
  check(device.active() == 0 and device.stats.switches > 0, "%d switches, and image 1 is served", device.stats.switches)

  print("one SWITCH_SLOT in five isn't received")
  local n = 0
  device.fault = function (g, c)
    if g == GROUP and c == SWITCH_SLOT then n = n + 1 if n % 5 == 0 then return "ignore" end end
  end
  for _, heading in ipairs { "Floppy disk map:", "Versions:", "Disk Manager" } do
    press_space()
    wait(3)
    check_screen(heading)
  end
  device.fault = nil
  wait(2)
  expect("GET_CAPABILITIES", "OK", TYPE.GET_CAPS)
  check(n > 20, "%d SWITCH_SLOTs", n)

  print("One ROM restarts and doesn't have image 2")
  device.restart()
  wait(6)
  hello()
  for _, heading in ipairs { "Floppy disk map:", "Versions:" } do
    press_space()
    wait(2)
    check_screen(heading)
  end

  -- Only the processor's reset, so this One ROM is the same one.
  print("a reset while image 2 is served")
  space_key:set_value(1)
  local limit = now() + 5
  while device.active() == 0 and now() < limit do coroutine.yield() end
  space_key:clear_value()
  check(device.active() == 1, "image 2 is served")
  local sessions = device.stats.sessions
  for i = 0x0200, 0x1FFF do mem:write_u8(i, 0) end
  cpu.state["PC"].value = mem:read_u16(0xFFFC)
  limit = now() + 20
  while (device.stats.sessions == sessions or not on_screen("Not connected")) and now() < limit do coroutine.yield() end
  limit = now() + 1                     -- a call to image 2 takes a millisecond or more
  while device.active() == 1 and now() < limit do coroutine.yield() end
  check(device.active() == 0, "image 1 is served")
  check_screen("Not connected")
  hello()
end

-- Snapshots of the screen, for CBM_SNAP.
function runs.screen()
  local function snap(what)
    print(what)
    print_screen()
    manager.machine.video:snapshot()
  end
  while device.stats.sessions == 0 do coroutine.yield() end
  wait(3)
  snap("not connected")
  connect()
  cbm.save_disk(image"screen", cbm.random_disk("SC"))
  insert(8, image"screen")
  wait(3)
  snap("connected")
  if not IS_C64 then                    -- a C64's screen is off
    device.receive(client.frame(TYPE.READ, 0x5555,
                   range(8, { track = 18, sector = 1, count = 1 })))
    wait(0.3)
    snap("reading")
    client.response(5)
  end
  expect("track 36", "DRIVE_ERROR", TYPE.READ,
         range(8, { track = 36, sector = 0, count = 1 }))
  wait(3)
  snap("an error")
end

-- A whole disk each way.
function runs.speed()
  connect()
  read_caps()
  local disk = cbm.random_disk("SP")
  cbm.save_disk(image"speed", disk)
  insert(8, image"speed")
  local op = env("CBM_OP")
  -- With one sector in a request the client sets the order.  The step is for
  -- a track of 21 sectors.
  local list, sectors, new = {}, 0, op == "write" and cbm.random_disk("SQ") or disk
  local after = {}
  for i, v in pairs(disk) do after[i] = v end
  for t = 1, cbm.tracks(), env("CBM_STEP") == "short" and 17 or 3 do
    local n = cbm.sectors_in(t)
    sectors = sectors + n
    if n <= MAX_SECTORS or cbm.layout() == "d81" then
      for s = 0, n - 1, MAX_SECTORS do list[#list + 1] = { track = t, sector = s, count = math.min(MAX_SECTORS, n - s) } end
    else
      local done, at = {}, 0
      for _ = 1, n do
        while done[at] do at = (at + 1) % n end
        done[at] = true
        list[#list + 1] = { track = t, sector = at, count = 1 }
        at = (at + 6) % n
      end
    end
  end
  request(TYPE.READ, range(8, { track = 1, sector = 0, count = 1 }))
  local start, bad = now(), 0
  for _, r in ipairs(list) do
    local data = disk_sectors(new, r)
    local f = op == "write" and request(TYPE.WRITE, range(8, r) .. data)
              or request(TYPE.READ, range(8, r))
    if f.status ~= 0 or op == "read" and f.payload ~= data then bad = bad + 1 end
    if op == "write" then set_sectors(after, r, data) end
  end
  note("RESULT %s %s: %.1f ms a sector, at most %d in a request, %d sectors, %d requests", cbm.layout(), op, (now() - start) * 1000 / sectors, MAX_SECTORS, sectors, #list)
  check(bad == 0, "%d requests failed", bad)
  if op == "write" then
    eject(8)
    compare_file(image"speed", after)
  end
end

-- ---------------------------------------------------------------------------

local again                             -- set to reset the machine and run again
client.thread = coroutine.create(function ()
  print("START " .. TARGET .. " " .. (env("CBM_EXP") or "") .. " " .. RUN)
  again = runs[RUN]()
end)

local ended = false
dm_frame = emu.add_machine_frame_notifier(function ()
  if ended then return end
  client.step()
  if during then during() end
  if client.finished then
    ended = true
    if client.failed then failures = failures + 1 end
    if again and not client.failed then
      _G.CBM_CHECKS, _G.CBM_FAILURES = checks, failures
      manager.machine:soft_reset()
      return
    end
    if not IS_C64 then note("the stack: %d bytes", stack_depth()) end
    if failures == 0 then
      print(string.format("PASS %d checks", checks))
    else
      print_screen()
      print(string.format("FAIL %d of %d checks", failures, checks))
    end
    manager.machine:exit()
  end
end)
