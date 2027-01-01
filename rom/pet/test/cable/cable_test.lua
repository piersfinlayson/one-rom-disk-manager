-- cable_test.lua — runs the PET's cable test in MAME, and makes some of what it reads back wrong
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

if _G.PET_RUNNING then print("FAIL the machine was reset") manager.machine:exit() return end
_G.PET_RUNNING = true

local cpu
for tag, d in pairs(manager.machine.devices) do
  if tag:match("^:[^:]+$") and d.shortname == "m6502" then cpu = d end
end
local mem = cpu.spaces["program"]
local function now() return manager.machine.time:as_double() end
local at = {}
for l in io.lines(os.getenv("PET_LABELS")) do
  local a, name = l:match("^al (%x+) %.(.+)$")
  if a then at[name] = tonumber(a, 16) end
end

local text = {}
local device = assert(loadfile(os.getenv("PET_ONE_ROM")))(mem, {
  base = 0xF000, size = 0x1000, sent = function (b) text[#text + 1] = string.char(b) end, flash = { os.getenv("PET_IMAGE1") },
})
device.program(device.flash[1], 0)

-- One bit of one byte in 3000 that it reads back, from 30 s to 60 s, and 3 bits of one in 9000.
local bytes, bits, changed = 0, 0, 0
pet_got = mem:install_write_tap(at.got, at.got + 255, "got", function (_, data)
  bytes = bytes + 1
  if now() < 30 or now() > 60 or bytes % 3000 ~= 0 then return end
  local x = bytes % 9000 == 0 and 0x92 or 1 << (bytes // 3000 % 8)
  changed, bits = changed + 1, bits + (x == 0x92 and 3 or 1)
  return data ~ x
end)

local done
pet_frame = emu.add_machine_frame_notifier(function ()
  if done or now() < 85 then return end
  done = true
  print("START cable")
  local out, last = table.concat(text), nil
  for l in out:gmatch("([^\n]*)\n") do print("  |" .. l) last = l:match("^BYTES.*") or last end
  local blocks, wrong = (last or ""):match("^BYTES (%d+) EACH WAY, WRONG BITS (%d+)$")
  local _, lines = out:gsub("WRONG BYTE", "")
  local ok = tonumber(wrong) == bits and lines == math.min(changed, 20) and not out:find("ERROR") and tonumber(blocks) > 40000
  print(string.format("%s %d bytes changed by %d bits.  It has %s bits in %s bytes, and %d lines", ok and "PASS" or "FAIL", changed, bits, tostring(wrong), tostring(blocks), lines))
  manager.machine:exit()
end)
