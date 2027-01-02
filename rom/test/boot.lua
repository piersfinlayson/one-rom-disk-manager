-- boot.lua — runs a test's Lua script in MAME, and ends MAME if the script has an error
--
-- MAME runs on after an error in a script, so a test that can't end MAME would run until
-- -seconds_to_run.  TEST_LUA is the script.  An error while it loads, or in a function it
-- calls each frame, is printed on a line that starts with FAIL.
--
-- Copyright (C) 2026 Piers Finlayson <piers@piers.rocks>

local function guard(f)
  return function (...)
    local r = table.pack(pcall(f, ...))
    if r[1] then return table.unpack(r, 2, r.n) end
    print("FAIL " .. tostring(r[2]))
    io.stdout:flush()
    manager.machine:exit()
  end
end

-- MAME runs this again when the machine is reset.
if not _G.TEST_GUARDED then
  _G.TEST_GUARDED = true
  for _, name in ipairs { "add_machine_frame_notifier", "register_periodic" } do
    local add = emu[name]
    emu[name] = function (f) return add(guard(f)) end
  end
end

guard(function () assert(loadfile(os.getenv("TEST_LUA")))() end)()
