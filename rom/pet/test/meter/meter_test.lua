-- meter_test.lua — runs the PET reliability meter in MAME, and loses some of its commands
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

if _G.PET_RUNNING then print("FAIL the machine was reset") manager.machine:exit() return end
_G.PET_RUNNING = true

local SOCKET = tonumber(os.getenv("PET_SOCKET"))
local cpu
for tag, d in pairs(manager.machine.devices) do
  if tag:match("^:[^:]+$") and d.shortname == "m6502" then cpu = d end
end
local mem = cpu.spaces["program"]
local function now() return manager.machine.time:as_double() end

local device = assert(loadfile(os.getenv("PET_ONE_ROM")))(mem, {
  base = SOCKET, size = 0x1000, sent = function () end, flash = { os.getenv("PET_IMAGE1") },
})
device.program(device.flash[1], 0)

-- One command in 1000 isn't received, once the meter has started.  None is lost in the last 5
-- seconds, so the meter has counted them all by the end, apart from PIPE_WRITE.  That sends its
-- report, and isn't one of the commands it counts.
local counted, lost, kinds = 0, 0, {}
device.fault = function (g, c)
  if g ~= 0 and not (g == 1 and c == 3) and now() > 8 then
    counted = counted + 1
    if counted % 1000 == 0 and now() < 55 then
      local kind = string.format("%02X %02X", g, c)
      lost, kinds[kind] = lost + 1, (kinds[kind] or 0) + 1
      return "ignore"
    end
  end
end

local wide = manager.machine.system.name:find("80") and 80 or 40
local function rows()
  local t = {}
  for r = 0, 24 do
    local s = {}
    for i = 0, 39 do
      local v = mem:read_u8(0x8000 + r * wide + i) & 0x7F
      s[#s + 1] = v < 32 and string.char(v + 96) or string.char(v)
    end
    t[r] = table.concat(s):gsub("%s+$", "")
  end
  return t
end

local stage = 0
pet_frame = emu.add_machine_frame_notifier(function ()
  if stage == 0 and now() > 3 then
    stage = 1
    if SOCKET ~= 0xF000 then                     -- in the kernal's socket it has started
      local line = string.format("SYS%d\r", SOCKET)       -- in BASIC 2's and 4's keyboard buffer
      for i = 1, #line do mem:write_u8(0x026E + i, line:byte(i)) end
      mem:write_u8(0x9E, #line)
    end
  elseif stage == 1 and now() > 60 then
    stage = 2
    print("START meter " .. manager.machine.system.name)
    for r, s in pairs(rows()) do if s ~= "" then print(string.format("  %2d |%s", r, s)) end end
    print(string.format("        %d commands after 8 s, %d not received", counted, lost))
    for k, n in pairs(kinds) do print(string.format("        %s: %d", k, n)) end
    print("DONE")
    manager.machine:exit()
  end
end)
