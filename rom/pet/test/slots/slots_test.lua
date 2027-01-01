-- slots_test.lua — runs the PET's RAM slot test in MAME, with a fault in One ROM that it has to report
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

if _G.PET_RUNNING then print("FAIL the machine was reset") manager.machine:exit() return end
_G.PET_RUNNING = true

local cpu
for tag, d in pairs(manager.machine.devices) do
  if tag:match("^:[^:]+$") and d.shortname == "m6502" then cpu = d end
end
local function now() return manager.machine.time:as_double() end

local text = {}
local device = assert(loadfile(os.getenv("PET_ONE_ROM")))(cpu.spaces["program"], {
  base = 0xF000, size = 0x1000, sent = function (b) text[#text + 1] = string.char(b) end, flash = { os.getenv("PET_IMAGE1") },
})
device.program(device.flash[1], 0)
device.ram_slots = 64

-- Each case: what happens to one command, and what the test has to say.
local POKE, SWITCH = 0x00, 0x01
local good = { "RAM SLOTS 64", "POKES 12300, WRONG 0, SENT AGAIN 0", "SWITCHES 100000, FAILED 0" }
local cases = {
  none = { good },
  wrong = { { good[1], "POKES 12300, WRONG 1, SENT AGAIN 0", good[3] }, POKE, 5000, function (a) a[1] = a[1] ~ 0x10 end },
  address = { { good[1], "POKES 12300, WRONG 2, SENT AGAIN 0", good[3] }, POKE, 9000, function (a) a[2] = a[2] ~ 0x02 end },
  lost = { { good[1], "POKES 12300, WRONG 0, SENT AGAIN 1", good[3] }, POKE, 7000, function () return "ignore" end },
  switch = { { good[1], good[2], "SWITCHES 100000, FAILED 1" }, SWITCH, 50001, function () return "ignore" end },
  refused = { { good[1], good[2], "SWITCHES 100000, FAILED 1" }, SWITCH, 20002, function () return "refuse" end },
  few = { { "RAM SLOTS 6", good[2], good[3] } },
}
local name = os.getenv("PET_FAULT")
local case = assert(cases[name], "PET_FAULT is " .. tostring(name))
if name == "few" then device.ram_slots = 6 end
local counts, done_it = { [POKE] = 0, [SWITCH] = 0 }, not case[2]
device.fault = function (g, c, a)
  if g ~= 0x02 or not counts[c] then return end
  counts[c] = counts[c] + 1
  if c == case[2] and counts[c] == case[3] then done_it = true return case[4](a) end
end

local ended
pet_frame = emu.add_machine_frame_notifier(function ()
  if ended then return end
  local out = table.concat(text)
  local last = out:find("SWITCHES 100000[^\n]*\n") or out:find("ERROR[^\n]*\n")
  if not last and now() < 280 then return end
  ended = true
  print("START slots " .. name)
  for l in out:gmatch("([^\n]*)\n") do print("  |" .. l) end
  local ok = done_it
  for _, l in ipairs(case[1]) do if not ("\n" .. out):find("\n" .. l .. "\n", 1, true) then ok = false print("  has no line " .. l) end end
  print(string.format("%s %s: %d pokes, %d switches, %.0f s of the PET", ok and "PASS" or "FAIL", name, counts[POKE], counts[SWITCH], now()))
  manager.machine:exit()
end)
