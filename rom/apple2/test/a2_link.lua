-- a2_link.lua — joins an Apple II disk manager ROM in MAME to files, for run_client.py to relay to
-- and from the client
--
-- As ../../cbm-8bit/test/dm_link.lua.  The files are in A2_LINK:
--
--   to_rom       Bytes from the client, appended by the relay.
--   to_rom.read  How many of them the ROM has read, written here.
--   from_rom     Bytes from the ROM, appended here.
--   stop         Ends the run when it appears.
--   blank.mfi    The disk in S6D2, not formatted, if A2_BLANK is set.
--   stops        How often each head has been driven against its stop.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

if _G.A2_RAN then return end
_G.A2_RAN = true

local LINK = os.getenv("A2_LINK")
local pending = {}
local device, machine = assert(loadfile(os.getenv("A2_TEST") .. "/a2_rom.lua"))(
  function (b) pending[#pending + 1] = string.char(b) end)
if os.getenv("A2_BLANK") then machine.drives[2]:create(LINK .. "/blank.mfi") end

-- Where each head is, in half tracks, from the switches of the controller's four phases.  A head that is
-- driven against its stop makes one more knock for each turn of the phases, so knocks less than 0.7 s
-- apart are one.  MAME's heads start on track 0.
local mem = machine.mem
local drive, on = 1, { false, false, false, false }
local heads = { { at = 0, stops = 0, last = -9 }, { at = 0, stops = 0, last = -9 } }
local function now() return manager.machine.time:as_double() end
local function switch(offset)
  local s = offset & 0x0F
  if s == 0x0A or s == 0x0B then drive = s - 9 return end
  if s > 7 then return end
  on[(s >> 1) + 1] = s & 1 == 1
  local h = heads[drive]
  for _, d in ipairs { -1, 1 } do
    if on[(h.at + d) % 4 + 1] and not on[h.at % 4 + 1] then
      h.at = h.at + d
      if h.at < 0 then
        h.at = 0
        if now() - h.last > 0.7 then h.stops = h.stops + 1 end
        h.last = now()
      end
      return
    end
  end
end
a2_phase_read = mem:install_read_tap(0xC0E0, 0xC0EB, "a2_phase_read", switch)
a2_phase_write = mem:install_write_tap(0xC0E0, 0xC0EB, "a2_phase_write", switch)

local out = assert(io.open(LINK .. "/from_rom", "ab"))
local inp = assert(io.open(LINK .. "/to_rom", "rb"))
local taken, reported, stops = 0, 0, 0

local function put(name, text)
  local f = assert(io.open(LINK .. "/" .. name .. ".tmp", "w"))
  f:write(text)
  f:close()
  os.rename(LINK .. "/" .. name .. ".tmp", LINK .. "/" .. name)
end

local function poll()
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
  local read = taken - device.waiting()
  if read ~= reported then
    reported = read
    put("to_rom.read", tostring(read))
  end
  local n = heads[1].stops + heads[2].stops
  if n ~= stops then
    stops = n
    put("stops", tostring(n))
  end
end

local polls, stop_at = 0, nil
a2_link = emu.register_periodic(poll)
a2_link_frame = emu.add_machine_frame_notifier(function ()
  poll()
  polls = polls + 1
  if polls == stop_at then manager.machine:exit() end
  if polls % 50 == 0 then
    local f = io.open(LINK .. "/stop", "rb")
    if f then
      f:close()
      stop_at = stop_at or polls + 150        -- the motor turns itself off, and MAME saves the disks
    end
  end
end)
print("LINKED")
io.stdout:flush()
