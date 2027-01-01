-- a2_rom.lua — puts a fake One ROM with the disk manager's images in an Apple II in MAME
--
-- For a2_test.lua and a2_link.lua.  run.sh sets the environment.  Called with the function that gets
-- each byte the ROM sends.  Returns the fake One ROM and a table about the machine.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local sent = ...

local function env(name)
  local v = os.getenv(name)
  if v ~= "" then return v end
end

local BASE = tonumber(env("A2_ROM_BASE"))
local mem = manager.machine.devices[":maincpu"].spaces["program"]

-- A II has eight 2KB images, a IIe two 8KB ones, and the other machines one of 16KB.  AT is the
-- instruction location, and HEADER where the header is in an image after the first.
local II, WHOLE = BASE == 0xF800, BASE == 0xC000
local MACHINE = env("A2_MACHINE")
local IIC = MACHINE:find("^apple2c") ~= nil
local AT, HEADER, IMAGES = II and 0x0110 or WHOLE and 0x2300 or 0x0300, II and 0 or 0x0300, {}
if WHOLE then IMAGES[1] = env("A2_IMAGES") .. ".bin" end
for n = 1, II and 8 or WHOLE and 0 or 2 do IMAGES[n] = env("A2_IMAGES") .. n .. ".bin" end

-- A IIe's bank-switched RAM, or a language card's, is in place of the ROMs while it is on.
local ram_on = false
if not II or env("A2_LANGUAGE_CARD") then
  local function switch(offset) ram_on = offset & 3 == 0 or offset & 3 == 3 end
  a2_ram_tap = mem:install_read_tap(0xC080, 0xC08F, "a2_ram", switch)
  a2_ram_write_tap = mem:install_write_tap(0xC080, 0xC08F, "a2_ram_write", switch)
end

-- Whether $C100 to $CFFF is the machine's ROM or the cards'.  A IIc has only its ROM there.
local internal, slot_3 = false, false
if WHOLE and not IIC then
  a2_slot_tap = mem:install_write_tap(0xC006, 0xC00B, "a2_slots", function (offset)
    if offset < 0xC008 then internal = offset == 0xC007 end
    if offset > 0xC009 then slot_3 = offset == 0xC00B end
  end)
end

-- A IIc Plus has RAM and switches of its own at two pages in the second half of its ROM's addresses.
local in_second = false
if MACHINE == "apple2cp" then
  local function change() in_second = not in_second end
  a2_half_tap = mem:install_read_tap(0xC020, 0xC02F, "a2_half", change)
  a2_half_write_tap = mem:install_write_tap(0xC020, 0xC02F, "a2_half_write", change)
end
local selected = function (offset)
  if offset >= 0xD000 then return not ram_on end
  if in_second and (offset >> 8 == 0xCC or offset >> 8 == 0xCE) then return false end
  return IIC or internal or offset >> 8 == 0xC3 and not slot_3
end

-- A 32KB socket has two halves.  A14 selects one, and any access to $C020 to $C02F changes it.  run.sh puts the
-- image in the first half of MAME's ROM file, and the opposite of every byte in the second.  So the byte that MAME
-- reads identifies the half.
local second_half, halves, half = 0, nil, nil
local serves_16                                 -- whether One ROM serves a 16KB image now, and not the machine's own
if env("A2_HALVES") then
  local f = assert(io.open(IMAGES[1], "rb"))
  local image = f:read("a")
  f:close()
  halves = function () return second_half end
  half = function (offset, value)
    local second = value ~= image:byte(offset - BASE + 1)
    if second and serves_16() then second_half = second_half + 1 end
    return second
  end
end
-- One ROM's second slot has the machine's own ROM, if there is a file of it.
if WHOLE and env("A2_APPLE_ROM") then IMAGES[2] = env("A2_APPLE_ROM") end

-- Reads of Apple's own ROMs, which are below One ROM's.
local apple_reads = 0
if not WHOLE then
  a2_apple_tap = mem:install_read_tap(0xD000, BASE - 1, "a2_apple", function ()
    if not ram_on then apple_reads = apple_reads + 1 end
  end)
end

local device = assert(loadfile(env("A2_ONE_ROM")))(mem, {
  selected = selected, half = half, base = BASE, upper = BASE + 0x2000, whole = WHOLE, first = WHOLE and 0x0100 or 0,
  size = II and 0x0800 or WHOLE and 0x4000 or 0x2000, page = II and 6 or WHOLE and 0x20 or 0,
  unused = II and 0x0110 or WHOLE and 0x2300 or 0x0300, flash = IMAGES,
  sent = sent,
})
serves_16 = function () return device.image_size() == 0x4000 end

-- The disk drives' images, from 1, and the 3.5 inch drives'.  A2_SONY is the first of those in MAME's numbers, 1 for a
-- card in a slot before the Disk II's and 3 for a IIc Plus.
local drives, sony, first = {}, {}, tonumber(env("A2_SONY") or "")
for _, image in pairs(manager.machine.images) do
  local n = tonumber(image.brief_instance_name:match("^flop(%d)$") or "")
  if n and first and n >= first and n < first + 2 then sony[n - first + 1] = image
  elseif n then drives[first == 1 and n - 2 or n] = image end
end

return device, {
  mem = mem, II = II, WHOLE = WHOLE, AT = AT, HEADER = HEADER, drives = drives, sony = sony,
  ram_on = function () return ram_on end,
  -- Reads of the second half of a 32KB socket while One ROM serves ours, or nil if it has only one
  second_half = halves,
  -- Reads of Apple's own ROMs since the last call
  apple_reads = function () local n = apple_reads apple_reads = 0 return n end,
}
