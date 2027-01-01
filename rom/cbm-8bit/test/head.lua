-- head.lua — counts how often a 1541's head is driven against its stop
--
-- The head moves a half track for each step of its motor, whose phase is bits 0 and 1 of
-- port B on the drive's second VIA.  MAME starts it at track 1, and a step outwards from
-- there is against the stop.  Steps less than 0.7 s apart are one knock.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

-- Its argument is the drive's processor.  Returns a table with knocks, and at and furthest
-- in half tracks from track 1.

local head = { knocks = 0, at = 0, furthest = 0 }
local phase, last = nil, -1

head.tap = (...).spaces["program"]:install_write_tap(0x1C00, 0x1C00, "head",
  function (_, data)
    local step = phase and (data - phase) & 3 or 0
    phase = data & 3
    if step == 1 then
      head.at = head.at + 1
      head.furthest = math.max(head.furthest, head.at)
    elseif step == 3 and head.at > 0 then
      head.at = head.at - 1
    elseif step == 3 then
      local now = manager.machine.time:as_double()
      if last < 0 or now - last > 0.7 then head.knocks = head.knocks + 1 end
      last = now
    end
  end)
return head
