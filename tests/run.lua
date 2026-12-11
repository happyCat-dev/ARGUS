-- ARGUS test suite.
--
-- Runs on a desktop Lua 5.2+ interpreter, outside Minecraft:
--   lua tests/run.lua        (from the repo root)
--
-- Everything below the renderers is pure Lua, so the sensor parsing, the rate
-- maths and the formatting can all be verified without an OpenComputers
-- machine. The LSC fixture is a real capture from a live GTNH 2.8.3 game,
-- taken with tools/sensordump.lua — § colour codes, "x10^" standard form,
-- instantaneous EU IN/OUT reading 0 on a busy capacitor, and all.

package.path = "./?.lua;./?/init.lua;" .. package.path

-- OpenComputers does NOT expose component methods as plain Lua functions.
-- machine.lua builds each one as
--     proxy[method] = setmetatable({address=..., name=...}, componentCallback)
-- with __call supplying the invocation and __tostring returning the docstring.
--
-- Fixtures must model that exactly. They previously used plain functions, and
-- that gap hid a real bug: the code tested type(x) == "function" and so treated
-- every method on every real component as absent — a healthy LSC looked like it
-- exposed nothing at all, and no buffer was ever detected in game.
local componentCallback = {
    __call = function(self, ...) return self.__fn(...) end,
    __tostring = function() return "function" end,
}

local function method(fn)
    return setmetatable({__fn = fn}, componentCallback)
end

-- Stub the OpenComputers API for modules that reach for it.
local fakeComponents = {} -- address -> proxy
local fakeTypes = {}      -- address -> component type

package.preload["component"] = function()
    return {
        -- The real component.list() returns a table that is ALSO callable as an
        -- iterator, and is keyed by full address. Both properties matter: code
        -- indexes it (component.list()[address]) and loops over it.
        list = function(filter, exact)
            local out = {}
            for address, componentType in pairs(fakeTypes) do
                local match = not filter
                    or (exact and componentType == filter)
                    or (not exact and componentType:find(filter, 1, true) ~= nil)
                if match then out[address] = componentType end
            end
            local key
            return setmetatable(out, {__call = function()
                local address, componentType = next(out, key)
                key = address
                return address, componentType
            end})
        end,
        get = function(address) return fakeComponents[address] and address or nil end,
        proxy = function(address) return fakeComponents[address] end,
        isAvailable = function() return false end,
    }
end

local clock = 0
package.preload["computer"] = function()
    return {
        uptime = function() return clock end,
        -- The default network key is derived from this, so it has to look like a
        -- real UUID.
        address = function() return "3a2f1c9e-0000-4000-8000-000000000042" end,
    }
end

package.preload["filesystem"] = function()
    return {
        exists = function() return false end,
        makeDirectory = function() return true end,
        remove = function() return true end,
        rename = function() return true end,
        path = function(p) return p:match("^(.*)/[^/]*$") or "/" end,
    }
end
-- A real round trip, not a stub. The distributed protocol serializes readings
-- onto the wire and back, so a fake that cannot actually restore a table would
-- test nothing. Models OpenOS's serialization: a Lua table literal, loaded back.
package.preload["serialization"] = function()
    local function encode(value)
        local kind = type(value)
        if kind == "table" then
            local parts = {}
            for key, item in pairs(value) do
                local encodedKey
                if type(key) == "string" and key:match("^[%a_][%w_]*$") then
                    encodedKey = key
                else
                    encodedKey = "[" .. encode(key) .. "]"
                end
                table.insert(parts, encodedKey .. "=" .. encode(item))
            end
            return "{" .. table.concat(parts, ",") .. "}"
        elseif kind == "string" then
            return string.format("%q", value)
        elseif kind == "number" or kind == "boolean" or kind == "nil" then
            return tostring(value)
        end
        -- Functions and userdata cannot cross the wire; OC raises here too.
        error("cannot serialize " .. kind)
    end

    return {
        serialize = function(value) return encode(value) end,
        unserialize = function(text)
            local chunk = load("return " .. tostring(text))
            if not chunk then return nil end
            local ok, result = pcall(chunk)
            if not ok then return nil end
            return result
        end,
    }
end

-- widgets.prompt blocks on event.pull; nothing here exercises it interactively.
package.preload["event"] = function()
    return {pull = function() return nil end, listen = function() end}
end

-- Records every object created on it, so the AR panel can be inspected without
-- a pair of glasses. Mirrors the OpenGlasses API surface ARGUS actually uses.
local function fakeGlasses()
    local glasses = {objects = {}, nextId = 0}
    local function newObject(kind)
        glasses.nextId = glasses.nextId + 1
        local id = glasses.nextId
        local object = {kind = kind, id = id, vertices = {}, scale = 1, alpha = 1}
        object.setColor = function(r, g, b) object.color = {r, g, b} end
        object.setAlpha = function(a) object.alpha = a end
        object.setVertex = function(i, x, y) object.vertices[i] = {x, y} end
        object.setText = function(s) object.text = s end
        object.setPosition = function(x, y) object.position = {x, y} end
        object.getPosition = function() return object.position[1], object.position[2] end
        object.setScale = function(s) object.scale = s end
        object.getScale = function() return object.scale end
        object.getID = function() return id end
        glasses.objects[id] = object
        return object
    end
    -- The glasses proxy is a component proxy, so its own methods are callable
    -- tables like any other. (The widget objects it returns are plain value
    -- tables, which is why NIDAS and ARGUS call them with `.`.)
    glasses.addQuad = method(function() return newObject("quad") end)
    glasses.addTextLabel = method(function() return newObject("text") end)
    glasses.removeObject = method(function(id) glasses.objects[id] = nil end)
    glasses.removeAll = method(function() glasses.objects = {} end)
    glasses.getBindPlayers = method(function() return "Tester" end)
    return glasses
end

local function countObjects(glasses)
    local n = 0
    for _ in pairs(glasses.objects) do n = n + 1 end
    return n
end

-- Tiny harness ---------------------------------------------------------------

local passed, failed = 0, 0

local function check(name, ok, detail)
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and ("\n        " .. detail) or ""))
    end
end

local function eq(name, actual, expected)
    check(name, actual == expected,
        "expected: " .. tostring(expected) .. "\n        actual:   " .. tostring(actual))
end

-- Compare floats with a relative tolerance.
local function near(name, actual, expected, tolerance)
    tolerance = tolerance or 1e-6
    local ok = type(actual) == "number"
        and math.abs(actual - expected) <= tolerance * math.max(1, math.abs(expected))
    check(name, ok, "expected ~" .. tostring(expected) .. ", got " .. tostring(actual))
end

-- Fixtures -------------------------------------------------------------------

-- A real GTNH 2.8.3 LSC, captured from a live game with tools/sensordump.lua.
-- This replaced a fixture reconstructed from the Java sources, and the real
-- thing differs in ways that mattered:
--
--   * "2.64x10^11" — NOT "2.64E11". A check for an `E` exponent does not see
--     this at all and scrapes it into the nonsense 2641011.
--   * EU IN / EU OUT (8, 9) are INSTANTANEOUS and usually 0: the capacitor
--     moves power in bursts, so a poll almost always lands in a gap. Reading
--     them as "is anything flowing" reports a busy LSC as idle.
--   * the Avg lines carry no EU/t suffix, but are rates all the same — a
--     1-hour figure below the 5-minute one is impossible for totals.
--
-- This capacitor is quiet at this instant while averaging 77M EU/t in and 86M
-- out over five minutes, which is exactly the case that misread as IDLE.
local function lscSensor(overrides)
    local lines = {
        "§eOperational Data:§r",
        "EU Stored: §a263,870,238,034§r EU",
        "EU Stored: §a2.64x10^11§r EU",
        "Used Capacity: §e81.44%§r",
        "Total Capacity: §e324,000,000,000§r EU",
        "Total Capacity: §e3.24x10^11§r EU",
        "Passive Loss: §c1,875§r EU/t",
        "EU IN: §a0§r EU/t",
        "EU OUT: §c0§r EU/t",
        "Avg EU IN: §a0§r (last 5 seconds)",
        "Avg EU OUT: §c0§r (last 5 seconds)",
        "Avg EU IN: §a77,311,372§r (last 5 minutes)",
        "Avg EU OUT: §c85,899,343§r (last 5 minutes)",
        "Avg EU IN: §a77,430,574§r (last 1 hour)",
        "Avg EU OUT: §c78,263,846§r (last 1 hour)",
        "Time to Empty: §e81.44 days§r",
        "Maintenance Status: §aWorking perfectly§r",
        "Wireless mode: §cdisabled§r",
        "UHV Capacitors detected: §e0§r",
        "UEV Capacitors detected: §e0§r",
        "UIV Capacitors detected: §e0§r",
        "UMV Capacitors detected: §e0§r",
        "Total wireless EU: §a0§r EU",
        "Total wireless EU: §a0§r EU",
    }
    for index, value in pairs(overrides or {}) do lines[index] = value end
    return lines
end

-- The same capacitor with power actually moving and wireless mode on.
local function activeSensor(overrides)
    local lines = lscSensor({
        [8] = "EU IN: §a32,768§r EU/t",
        [10] = "Avg EU IN: §a32,768§r (last 5 seconds)",
        [11] = "Avg EU OUT: §c1,000§r (last 5 seconds)",
        [18] = "Wireless mode: §aenabled§r",
        [23] = "Total wireless EU: §a9,876,543,210§r EU",
        [24] = "Total wireless EU: §a9.876x10^9§r EU",
    })
    for index, value in pairs(overrides or {}) do lines[index] = value end
    return lines
end

local function proxy(lines, extra)
    local p = {
        address = "fixture",
        type = "gt_machine",
        getSensorInformation = method(function() return lines end),
    }
    for key, value in pairs(extra or {}) do
        p[key] = (type(value) == "function") and method(value) or value
    end
    return p
end

-- parser ---------------------------------------------------------------------

local parser = require("lib.utils.parser")

eq("splitNumber groups thousands", parser.splitNumber(1234567), "1,234,567")
eq("splitNumber keeps small numbers intact", parser.splitNumber(42), "42")
eq("splitNumber handles zero", parser.splitNumber(0), "0")
eq("splitNumber handles negatives", parser.splitNumber(-1234567), "-1,234,567")
-- Formatting from a string is what keeps >2^53 EU exact.
eq("splitNumber formats exact decimal strings",
    parser.splitNumber("9223372036854775807"), "9,223,372,036,854,775,807")

eq("metricNumber leaves sub-thousand alone", parser.metricNumber(999), "999")
eq("metricNumber promotes at exactly 1000", parser.metricNumber(1000), "1.0k")
-- NIDAS used `> 1000` here and rendered 1000.0k instead of 1.0M.
eq("metricNumber rolls over to the next unit", parser.metricNumber(1000000), "1.0M")
eq("metricNumber handles negatives", parser.metricNumber(-2500000), "-2.5M")

eq("getInteger strips separators and units", parser.getInteger("EU IN: 32,768EU/t"), 32768)
eq("getInteger keeps the sign", parser.getInteger("Net: -1,500 EU/t"), -1500)
eq("stripColors removes section codes", parser.stripColors("§aWorking perfectly§r"), "Working perfectly")

-- util.callable ----------------------------------------------------------------
--
-- The single most load-bearing assumption in the whole data layer: what an
-- OpenComputers component method actually *is*.

local util = require("core.util")

check("callable accepts a plain function", util.callable(function() end))
-- The real shape: a table whose metatable supplies __call.
check("callable accepts an OC-style method table", util.callable(method(function() end)))
check("callable rejects a plain table", not util.callable({}))
check("callable rejects a table with a metatable but no __call",
    not util.callable(setmetatable({}, {__index = {}})))
check("callable rejects a string", not util.callable("getEUStored"))
check("callable rejects nil", not util.callable(nil))

-- util.call must invoke through __call and survive a method that raises.
local invoked = proxy(nil, {getEUStored = function() return 4242 end})
eq("util.call invokes an OC-style method", util.call(invoked, "getEUStored"), 4242)
eq("util.call returns nil for an absent method", util.call(invoked, "nopeNotHere"), nil)

local exploding = proxy(nil, {boom = function() error("machine unplugged") end})
eq("util.call swallows a raising method", util.call(exploding, "boom"), nil)

-- sensor ---------------------------------------------------------------------

local sensor = require("core.sensor")

local value, exact = sensor.amount("EU Stored: §a1,234,567,890§r EU")
eq("amount parses a separator-formatted value", value, 1234567890)
eq("amount returns exact digits", exact, "1234567890")

value, exact = sensor.amount("EU Stored: §a1.234E9§r EU")
near("amount parses scientific notation", value, 1.234e9)
eq("amount has no exact form for scientific input", exact, nil)

-- The parenthesised qualifier carries digits that a naive digits-only scrape
-- would splice into the number.
value = sensor.amount("Avg EU IN: §a28,000§r (last 5 minutes)")
eq("amount ignores parenthesised qualifiers", value, 28000)

eq("amount strips EU/t units", sensor.amount("Passive Loss: §c1,328§r EU/t"), 1328)
eq("amount reads negatives", sensor.amount("Net: -1,500 EU/t"), -1500)
eq("amount returns nil when there is no number", sensor.amount("Maintenance Status: Working perfectly"), nil)

local lines = require("core.sensor").lines(proxy(lscSensor()))
eq("lines strips colour codes", lines[17], "Maintenance Status: Working perfectly")

-- Both an exact and a scientific line exist; the exact one must win.
value, exact = sensor.bestValue(lines, "^%s*EU Stored")
eq("bestValue prefers the exact variant", exact, "263870238034")

-- lsc ------------------------------------------------------------------------

local lsc = require("core.sources.lsc")
local states = require("core.states")

check("lsc detects a capacitor", lsc.detect(nil, lines) > 0)

-- Values below are the real capacitor's, straight from the dump.
local reading = lsc.read(proxy(lscSensor()), lines)
eq("lsc reads stored", reading.stored, 263870238034)
eq("lsc reads stored exactly", reading.storedText, "263870238034")
eq("lsc reads capacity", reading.capacity, 324000000000)
eq("lsc reads passive loss", reading.passiveLoss, 1875)
eq("lsc reads no problems", reading.problems, 0)

-- The five-minute averages, not the instantaneous lines, are what say this
-- capacitor is busy: 77.3M EU/t in against 85.9M out.
eq("lsc reports 5-minute input separately", reading.avg5mIn, 77311372)
eq("lsc reports 5-minute output separately", reading.avg5mOut, 85899343)
eq("lsc reports 1-hour input separately", reading.avg1hIn, 77430574)
eq("lsc reports 1-hour output separately", reading.avg1hOut, 78263846)
eq("lsc nets the 5-minute average", reading.avg5m, 77311372 - 85899343)
eq("lsc nets the 1-hour average", reading.avg1h, 77430574 - 78263846)

-- This capacitor has wireless mode off, so no wireless view hangs off it.
eq("wireless off is reported as disabled", reading.wireless.enabled, false)

-- "2.64x10^11", not "2.64E11". A check for an `E` exponent does not see this
-- and the digit scrape turns it into 2641011 — which would have won had it come
-- first. The separator-formatted line must be the one that counts.
local scientific = sensor.amount("EU Stored: §a2.64x10^11§r EU")
near("standard form with x10^ is parsed", scientific, 2.64e11, 1e-3)
eq("and yields no exact digits", select(2, sensor.amount("EU Stored: §a2.64x10^11§r EU")), nil)

-- Throughput, in order of preference -------------------------------------------
--
-- The plain EU IN line is INSTANTANEOUS. A capacitor moves power in bursts, so
-- a poll almost always lands in a gap: the live dump had EU IN and EU OUT at 0
-- while the five-minute averages sat at 77M and 86M EU/t, and the buffer was
-- reported IDLE. The short rolling average is the honest "now".

local activeLines = require("core.sensor").lines(proxy(activeSensor()))
reading = lsc.read(proxy(activeSensor()), activeLines)
eq("the 5-second average is preferred for EU IN", reading.euIn, 32768)
eq("the 5-second average is preferred for EU OUT", reading.euOut, 1000)
eq("flowing power reads as online", reading.state, states.ONLINE)
check("lsc reports wireless mode", reading.wireless ~= nil and reading.wireless.enabled == true)
eq("lsc reads the wireless balance", reading.wireless.stored, 9876543210)

-- The getters are last, and on a real LSC they are useless: the dump showed
-- getEUInputAverage() and getEUOutputAverage() at 0 on a working capacitor.
-- They must never mask the sensor — note zero is TRUE in Lua, so an `or` chain
-- on the VALUE (rather than on nil) short-circuits and never reads the sensor.
reading = lsc.read(proxy(activeSensor(), {
    getEUInputAverage = function() return 0 end,
    getEUOutputAverage = function() return 0 end,
}), activeLines)
eq("a zero getter does not mask the sensor's input", reading.euIn, 32768)
eq("and the buffer is not reported idle", reading.state, states.ONLINE)

-- They still serve when the sensor says nothing at all.
local noRates = activeSensor()
for _, index in ipairs({11, 10, 9, 8}) do table.remove(noRates, index) end
local noRateLines = require("core.sensor").lines(proxy(noRates))
reading = lsc.read(proxy(noRates, {
    getEUInputAverage = function() return 12345 end,
}), noRateLines)
eq("the getter is used when the sensor lacks the lines", reading.euIn, 12345)

-- Maintenance and disabled states.
local brokenLines = require("core.sensor").lines(
    proxy(lscSensor({[17] = "Maintenance Status: §cHas Problems§r"})))
reading = lsc.read(proxy(lscSensor({[17] = "Maintenance Status: §cHas Problems§r"})), brokenLines)
eq("lsc flags maintenance", reading.state, states.PROBLEM)
check("lsc counts at least one problem", reading.problems >= 1)

reading = lsc.read(proxy(lscSensor(), {isWorkAllowed = function() return false end}), lines)
eq("lsc reports disabled", reading.state, states.OFF)

-- A wireless-disabled LSC must not advertise a wireless view.
local offLines = require("core.sensor").lines(
    proxy(lscSensor({[18] = "Wireless mode: §cdisabled§r"})))
reading = lsc.read(proxy(lscSensor({[18] = "Wireless mode: §cdisabled§r"})), offLines)
eq("wireless off is reported as disabled", reading.wireless.enabled, false)

-- battery buffer --------------------------------------------------------------

local batteryBuffer = require("core.sources.batterybuffer")

local bufferLines = {
    "§9Battery Buffer§r",
    "Stored Items: §a1,234§r EU / §e5,678§r EU",
    "Average input: §a12§r EU/t",
    "Average output: §c34§r EU/t",
}
local strippedBuffer = require("core.sensor").lines(proxy(bufferLines))

eq("battery buffer detected by component type",
    batteryBuffer.detect(nil, strippedBuffer, "gt_batterybuffer"), 100)

-- "X EU / Y EU" on one line: scraping digits from the whole line would yield
-- 12345678. Both figures must be split apart first.
reading = batteryBuffer.read(proxy(bufferLines), strippedBuffer)
eq("battery buffer splits stored from capacity", reading.stored, 1234)
eq("battery buffer reads capacity", reading.capacity, 5678)
eq("battery buffer reads input", reading.euIn, 12)
eq("battery buffer reads output", reading.euOut, 34)

-- GTNH 2.9 wire format ---------------------------------------------------------
--
-- Reconstructed from MTELapotronicSuperCapacitor.getInfoData() at GT5U
-- 5.09.54.277: every line is "<lang key>\\<arg>\\<arg>", untranslated, because
-- Computronics passes IGregTechDeviceInformation.encode() output straight through.
-- NOT a live capture.
local K29 = "kekztech.infodata.lapotronic_super_capacitor."
local lsc29 = {
    "kekztech.infodata.operational_data",
    K29 .. "eu_stored\\\\18,446,744,073,709,551,616",
    K29 .. "eu_stored\\\\1.84x10^19",
    K29 .. "used_capacity\\\\81.44%",
    K29 .. "total_capacity\\\\36,893,488,147,419,103,232",
    K29 .. "total_capacity\\\\3.68x10^19",
    K29 .. "passive_loss\\\\1,875",
    K29 .. "eu_in\\\\0",
    K29 .. "eu_out\\\\0",
    K29 .. "avg_eu_in.sec\\\\32,768\\\\5",
    K29 .. "avg_eu_out.sec\\\\1,000\\\\5",
    K29 .. "avg_eu_in.min5\\\\77,311,372",
    K29 .. "avg_eu_out.min5\\\\85,899,343",
    K29 .. "avg_eu_in.hour1\\\\77,430,574",
    K29 .. "avg_eu_out.hour1\\\\78,263,846",
    K29 .. "time_to.empty\\\\81.44 days",
    "kekztech.infodata.multi.maintenance_status.ok",
    K29 .. "wireless_mode.enabled",
    K29 .. "capacitors\\\\§cUHV§r\\\\4",
    K29 .. "capacitors\\\\§cUEV§r\\\\0",
    K29 .. "capacitors\\\\§cUIV§r\\\\0",
    K29 .. "capacitors\\\\§cUMV§r\\\\0",
    K29 .. "wireless_eu\\\\§c9,876,543,210",
    K29 .. "wireless_eu\\\\§c9.876x10^9",
}
local lines29 = sensor.lines(proxy(lsc29))
eq("2.9: a keyed line decodes to the 2.8 text", lines29[2], "EU Stored: 18,446,744,073,709,551,616 EU")
eq("2.9: several arguments fill in order", lines29[10], "Avg EU IN: 32,768 (last 5 seconds)")
eq("2.9: a bare key decodes", lines29[18], "Wireless mode: enabled")
eq("2.9: an unknown key stays readable", sensor.decode("some.new.key\\\\42"), "some.new.key 42")
eq("2.8 text passes through decode untouched", sensor.decode("EU Stored: 1,234 EU"), "EU Stored: 1,234 EU")

eq("2.9: lsc is detected", lsc.detect(nil, lines29), 100)
reading = lsc.read(proxy(lsc29), lines29)
eq("2.9: lsc charge is exact past 2^63", reading.storedText, "18446744073709551616")
eq("2.9: lsc capacity is exact", reading.capacityText, "36893488147419103232")
eq("2.9: lsc input comes from the short average", reading.euIn, 32768)
eq("2.9: lsc output", reading.euOut, 1000)
eq("2.9: lsc passive loss", reading.passiveLoss, 1875)
eq("2.9: lsc 5-minute input", reading.avg5mIn, 77311372)
eq("2.9: lsc 1-hour output", reading.avg1hOut, 78263846)
eq("2.9: lsc is online", reading.state, states.ONLINE)
eq("2.9: wireless balance", reading.wireless.storedText, "9876543210")

lsc29[17] = "kekztech.infodata.multi.maintenance_status.bad"
eq("2.9: lsc flags maintenance",
    lsc.read(proxy(lsc29), sensor.lines(proxy(lsc29))).state, states.PROBLEM)

local buffer29 = {
    "§9Battery Buffer§r",
    "GT5U.infodata.battery_buffer.stored_items\\\\§a1,234§r\\\\§e5,678§r",
    "GT5U.infodata.battery_buffer.average_input\\\\12",
    "GT5U.infodata.battery_buffer.average_output\\\\34",
}
reading = batteryBuffer.read(proxy(buffer29), sensor.lines(proxy(buffer29)))
eq("2.9: battery buffer splits stored from capacity", reading.stored, 1234)
eq("2.9: battery buffer reads capacity", reading.capacity, 5678)
eq("2.9: battery buffer reads output", reading.euOut, 34)

-- 2.9 formats through gtnhlib: exponential past 1e12, decimal comma in some locales.
eq("2.9: exponent with a decimal comma", sensor.amount("EU IN: 1,89e12 EU/t"), 1.89e12)
eq("exponent with a decimal point still parses", sensor.amount("EU IN: 1.23e12 EU/t"), 1.23e12)

-- 2.9's OpenComputers adds its own LSC driver, which may name the component.
fakeComponents["lsc29"] = proxy(lsc29)
fakeTypes["lsc29"] = "lsc"
eq("2.9: a component named 'lsc' is read as an LSC",
    require("core.sources").read({address = "lsc29"}).kind, "lsc")
fakeComponents["lsc29"], fakeTypes["lsc29"] = nil, nil

-- setup.lua: GTNH version choice ----------------------------------------------
--
-- Runs the real installer against stubs and reports which ref it tried to
-- download first. Every fetch "fails", so it stops at mirror selection.
local function installerRef(commandLine, typed)
    local firstUrl
    package.loaded["shell"] = {
        parse = function(...)
            local args, options = {}, {}
            for _, word in ipairs({...}) do
                local key, value = word:match("^%-%-([^=]+)=?(.*)$")
                if key then options[key] = (value ~= "") and value or true
                else args[#args + 1] = word end
            end
            return args, options
        end,
        execute = function(command)
            firstUrl = firstUrl or command
            return false
        end,
    }
    local component = require("component")
    local saved = {component.isAvailable, print, io.write, io.read, io.stderr}
    component.isAvailable = function() return true end
    print, io.write, io.stderr = function() end, function() end, {write = function() end}
    io.read = function() return typed end
    local words = {}
    for word in commandLine:gmatch("%S+") do words[#words + 1] = word end
    local ok, err = pcall(assert(loadfile("setup.lua")), table.unpack(words))
    component.isAvailable, print, io.write, io.read, io.stderr = table.unpack(saved)
    package.loaded["shell"] = nil
    if not ok then return "error: " .. tostring(err) end
    return firstUrl and firstUrl:match("@([^/]+)/") or nil
end

eq("setup: answering 1 installs the 2.8 line", installerRef("", "1"), "v2.5.5")
eq("setup: answering 2 installs the 2.9 line", installerRef("", "2"), "v" .. dofile("version.lua"))
eq("setup: Enter defaults to 2.9", installerRef("", ""), "v" .. dofile("version.lua"))
eq("setup: typing the game version works too", installerRef("", "2.8.4"), "v2.5.5")
eq("setup: --gtnh=2.8 skips the question", installerRef("--gtnh=2.8", nil), "v2.5.5")
eq("setup: an explicit ref wins and asks nothing", installerRef("--yes v2.7.0", "1"), "v2.7.0")
eq("setup: a bad --gtnh downloads nothing", installerRef("--gtnh=3.0", nil), nil)
eq("setup: the 2.9 line is the version in this tree",
    installerRef("--gtnh=2.9", nil), "v" .. dofile("version.lua"))

-- A Dual Interface is named "fluid_interface" on GTNH 2.9 (live `components` dump).
fakeTypes["dual-interface"] = "fluid_interface"
eq("2.9: a Dual Interface is found as an ME component",
    require("core.craft").discover()[1].kind, "fluid_interface")
fakeTypes["dual-interface"] = nil

-- ring -----------------------------------------------------------------------

local ring = require("core.ring")

local r = ring.new(3)
r:push(1, 10) r:push(2, 20)
eq("ring counts samples", r.count, 2)
local t, v = r:oldest()
eq("ring oldest time", t, 1) eq("ring oldest value", v, 10)

r:push(3, 30) r:push(4, 40) -- wraps, dropping (1, 10)
eq("ring caps at capacity", r.count, 3)
t, v = r:oldest()
eq("ring drops the oldest on wrap", t, 2)
t, v = r:newest()
eq("ring newest survives wrap", v, 40)

t, v = r:since(4, 1) -- window covers t >= 3
eq("ring:since finds the first sample in the window", t, 3)
t, v = r:since(4, 100) -- window predates all samples
eq("ring:since degrades to the oldest sample", t, 2)

-- metrics ---------------------------------------------------------------------

local metrics = require("core.metrics")

local tracker = metrics.new()
-- Charge climbing by 20,000 EU/s = 1,000 EU/t.
for i = 0, 40 do metrics.update(tracker, i * 20000, i * 1.0) end
near("rate is measured in EU per tick", metrics.rate(tracker, 40, 5), 1000, 1e-6)

tracker = metrics.new()
metrics.update(tracker, 5000, 0)
eq("rate needs two samples", metrics.rate(tracker, 0, 5), nil)

-- Graph resolution ------------------------------------------------------------
--
-- The window divided by the column count is the sample step. That is what makes
-- "one point per second" a thing you can ask for: pick a 120-second window.

eq("a 2-minute window plots one point per second", metrics.intervalFor(120), 1)
eq("a 10-minute window plots one point per 5s", metrics.intervalFor(600), 5)
eq("an hour plots one point per 30s", metrics.intervalFor(3600), 30)
-- Nothing new exists to record faster than the poll rate.
eq("the step is floored at the poll rate", metrics.intervalFor(5), 0.25)

-- A 1-second step must actually yield one sample per second.
tracker = metrics.new(metrics.intervalFor(120))
for i = 0, 20 do metrics.update(tracker, i * 1000, i * 1.0) end
eq("a 1s step keeps one sample per second", metrics.series(tracker).count, 21)

-- ...and a 5-second step must not.
tracker = metrics.new(metrics.intervalFor(600))
for i = 0, 20 do metrics.update(tracker, i * 1000, i * 1.0) end
eq("a 5s step keeps one sample per five seconds", metrics.series(tracker).count, 5)

-- Changing the window must drop the old samples: they sit at the old spacing,
-- so plotting them under a new X axis would draw a lie.
tracker = metrics.new(metrics.intervalFor(600))
for i = 0, 40 do metrics.update(tracker, i * 1000, i * 1.0) end
check("samples accumulate before the change", metrics.series(tracker).count > 0)
metrics.setGraphInterval(tracker, metrics.intervalFor(120))
eq("changing the window clears the graph", metrics.series(tracker).count, 0)
eq("changing the window records the new step", tracker.graphInterval, 1)

-- Setting the same interval must not throw history away.
metrics.update(tracker, 1000, 100)
metrics.setGraphInterval(tracker, metrics.intervalFor(120))
eq("re-setting the same window keeps the graph", metrics.series(tracker).count, 1)

-- The graph ring is capped, so a long window costs no more memory than a short.
tracker = metrics.new(0.25)
for i = 0, 400 do metrics.update(tracker, i, i * 0.25) end
check("the graph ring stays bounded", metrics.series(tracker).count <= metrics.GRAPH_COLUMNS)

local seconds, direction = metrics.projection(0, 1000000, 100)
eq("projection direction is full when charging", direction, "full")
near("projection time to full", seconds, 500) -- 1e6 EU / (100 EU/t * 20 t/s)

seconds, direction = metrics.projection(400000, 1000000, -100)
eq("projection direction is empty when draining", direction, "empty")
near("projection time to empty", seconds, 200)

eq("projection is nil at a standstill", (metrics.projection(500, 1000, 0)), nil)
eq("projection is nil when already full", (metrics.projection(1000, 1000, 5)), nil)

-- format ----------------------------------------------------------------------

local format = require("ui.format")

eq("format.exact groups digits", format.exact(1234567), "1,234,567 EU")
-- The whole point of the exact string: this value is unrepresentable as a double.
eq("format.exact uses the exact string past 2^53",
    format.exact(9.2233720368548e18, "9223372036854775807"),
    "9,223,372,036,854,775,807 EU")
-- Without an exact string, grouped digits would imply precision we lack.
check("format.exact avoids fake precision past 2^53",
    format.exact(9.2233720368548e18, nil):find("e") ~= nil)

eq("format.rate signs positive rates", format.rate(1200000), "+1.2M EU/t")
eq("format.rate signs negative rates", format.rate(-1200000), "-1.2M EU/t")
eq("format.rate handles unknown", format.rate(nil), "--")

eq("format.percent rounds to one decimal", format.percent(0.6243), "62.4%")
eq("format.percent clamps a full buffer", format.percent(0.99999), "100%")
-- A nearly-empty buffer rounding to "0.0%" hides that it is still draining.
check("format.percent keeps detail near empty", format.percent(0.00005) ~= "0.0%")

-- monitor ---------------------------------------------------------------------

local monitorLib = require("core.monitor")

fakeComponents["lsc-address"] = proxy(activeSensor())
fakeTypes["lsc-address"] = "gt_machine"
local config = {buffers = {{address = "lsc-address", name = "Main LSC", kind = "lsc", enabled = true}}}
local monitor = monitorLib.new(config)

clock = 0
monitor:update()

local view = monitor:get("lsc-address")
check("monitor builds a view for the buffer", view ~= nil)
near("monitor computes the fill fraction", view.percent, 263870238034 / 324000000000)
eq("monitor names the view from config", view.name, "Main LSC")

-- Wireless is not a component; it must surface as its own view off the LSC.
local wirelessView = monitor:get("lsc-address:wireless")
check("monitor exposes a wireless view", wirelessView ~= nil)
eq("wireless view has no capacity", wirelessView.capacity, 0)
eq("wireless view has no percentage", wirelessView.percent, nil)
eq("wireless view reads the balance", wirelessView.stored, 9876543210)

local aggregate = monitor:get(monitorLib.AGGREGATE_ID)
check("monitor builds an aggregate", aggregate ~= nil)
-- The aggregate must sum only real buffers; counting the wireless view too
-- would double-count energy that is not in the capacitor.
eq("aggregate sums real buffers only", aggregate.stored, 263870238034)

-- Energy moved over a window -----------------------------------------------------
--
-- The question is "how much did I use in the last hour", not "what was the
-- average rate". A rate in EU/t over N seconds is rate * N * 20 ticks.

eq("a rate becomes energy over a window", metrics.energyOver(100, 60), 100 * 60 * 20)
eq("an unknown rate stays unknown", metrics.energyOver(nil, 60), nil)

-- Rounding noise ------------------------------------------------------------------
--
-- Past 2^53 a double's neighbours are ULP apart, so differencing `stored` on a
-- nearly-full LSC carries real error. Below that there is nothing to allow for.
-- This is what stops the IDLE→ONLINE upgrade firing on rounding alone.

eq("an ordinary charge has no rounding noise", metrics.noiseFloor(1e9, 2), 0)
eq("a charge just under 2^53 has none either", metrics.noiseFloor(2 ^ 53 - 1, 2), 0)
check("a nearly-full LSC has a real noise floor", metrics.noiseFloor(9.2e18, 2) > 0)
-- ~2048 EU of ULP, doubled for two samples, over 2s = 40 ticks.
near("the floor follows the ULP", metrics.noiseFloor(9.2e18, 2),
    (2 * (9.2e18 * 2 ^ -52)) / 40, 0.01)
check("a longer window lowers the floor",
    metrics.noiseFloor(9.2e18, 10) < metrics.noiseFloor(9.2e18, 2))

-- 28,000 EU/t in over 5 minutes = 28000 * 300 * 20.
-- The real capacitor's figures: 77.3M EU/t in over five minutes is 463.9G EU.
eq("5-minute received is the input average over the window",
    view.total5m.received, 77311372 * 300 * 20)
eq("5-minute sent is the output average over the window",
    view.total5m.sent, 85899343 * 300 * 20)
eq("5-minute net is the difference over the window",
    view.total5m.net, (77311372 - 85899343) * 300 * 20)
eq("1-hour received spans the hour", view.total1h.received, 77430574 * 3600 * 20)
eq("1-hour net spans the hour", view.total1h.net, (77430574 - 78263846) * 3600 * 20)

-- With no measured history yet, the net falls back to GregTech's counters and
-- the three columns agree.
eq("5-minute net falls back to received minus sent",
    view.total5m.net, view.total5m.received - view.total5m.sent)
eq("1-hour net falls back to received minus sent",
    view.total1h.net, view.total1h.received - view.total1h.sent)

-- But once the charge has been watched, the charge wins. EU IN/OUT only count
-- what crossed a hatch: an LSC draining to a wireless network reported no flow
-- at all while shedding hundreds of millions of EU, and net read as the passive
-- loss. The gap between the counters and the charge is information, not an error.
local drained = monitorLib.new({buffers = {}, screen = {graphWindow = 600}})

-- What a wireless LSC looks like: the counters report nothing moving, only the
-- passive loss, while the charge falls by 700M a second.
local function drainingReading(stored)
    return {
        name = "Wireless LSC", kind = "lsc", state = states.IDLE,
        stored = stored, capacity = 1e18,
        euIn = 0, euOut = 0, passiveLoss = 1900, problems = 0,
    }
end

local drainedView
for i = 0, 10 do
    drainedView = drained:buildView("wireless-lsc", drainingReading(1e15 - i * 700e6), 3000 + i)
end

-- Reading the counters, this would be -1900 EU/t. The charge says otherwise.
check("a drain the counters miss still shows in the rate", (drainedView.net or 0) < -1e6)
eq("and the buffer is not reported idle", drainedView.state, states.ONLINE)

-- A capacitor doing nothing but leaking must stay IDLE. Passive loss is
-- subtracted before judging activity, because every LSC leaks forever —
-- comparing the raw rate against zero would call them all ONLINE always.
--
-- Leaking exactly its passive loss: 1900 EU/t is 38,000 EU a second.
local still
for i = 0, 10 do
    still = drained:buildView("still-lsc", drainingReading(1e15 - i * 38000), 4000 + i)
end
eq("a capacitor that only leaks stays idle", still.state, states.IDLE)
near("and its rate is the passive loss", still.net, -1900, 0.01)

-- But something holding the charge steady against that leak is feeding it, and
-- that is activity — an input of exactly the passive loss.
local held
for i = 0, 10 do
    held = drained:buildView("held-lsc", drainingReading(1e15), 5000 + i)
end
eq("a charge held against its own leak is online", held.state, states.ONLINE)

-- The wireless network reports no throughput, so its totals are unknown rather
-- than a confident zero.
eq("a wireless view has no received total", wirelessView.total5m.received, nil)
-- ...but its net still comes from watching the balance move.
check("a wireless view still has a measured rate", wirelessView.net ~= nil)

eq("resolve falls back to the aggregate for an unknown id",
    monitor:resolve("nope").id, monitorLib.AGGREGATE_ID)
eq("resolve returns the aggregate for nil", monitor:resolve(nil).id, monitorLib.AGGREGATE_ID)

-- A missing component must not raise.
config.buffers[1].address = "gone"
local ok, err = pcall(function() monitor:update() end)
check("monitor survives a missing component", ok, tostring(err))
eq("missing component yields a MISSING state", monitor:get("gone").state, states.MISSING)

-- AR panel ---------------------------------------------------------------------

local configuration = require("config")
local arPanel = require("ar.panel")

local theme = configuration.defaults().theme
local settings = configuration.glassesDefaults()
local glasses = fakeGlasses()

local arView = {
    name = "Main LSC", kind = "lsc", state = states.ONLINE,
    stored = 500, capacity = 1000, percent = 0.5,
    net = 1200000, euIn = 10, euOut = 5, passiveLoss = 0, problems = 0,
}

local viewport = {640, 360}
local arInstance = arPanel.new(glasses, settings, theme, viewport)
check("ar panel creates objects", countObjects(glasses) > 0)
local createdCount = countObjects(glasses)

arInstance:update(arView)
-- Updating must MUTATE the existing objects. Recreating them each frame is the
-- classic AR leak: the glasses have no frame boundary and would accumulate
-- objects until they choke.
eq("ar update does not create new objects", countObjects(glasses), createdCount)

eq("ar panel shows the percentage", arInstance.dynamic.percent.text, "50.0%")
eq("ar panel uppercases the name", arInstance.dynamic.name.text, "MAIN LSC")
check("ar panel shows the rate", arInstance.dynamic.rate.text:find("1.2M") ~= nil)

-- The bar is a quad laid out TL, BL, BR, TR; a 50% fill moves vertices 3 and 4
-- to the midpoint and leaves 1 and 2 pinned at the left edge.
local bar = arInstance.dynamic.bar
-- The first frame adopts the reading outright: easing up from zero on the very
-- first draw would look like a loading animation, not a level.
near("ar bar fills to the midpoint", bar.vertices[3][1], arInstance.barX + arInstance.barWidth * 0.5)
eq("ar bar left edge stays put", bar.vertices[1][1], arInstance.barX)

-- After that it glides. A single frame must NOT reach the new target — that
-- snapping is exactly what made the bar look like it was jumping around.
arView.percent = 1.0
arInstance:update(arView)
check("ar bar eases instead of jumping",
    bar.vertices[3][1] < arInstance.barX + arInstance.barWidth)
check("ar bar still moves toward the target",
    bar.vertices[3][1] > arInstance.barX + arInstance.barWidth * 0.5)

for _ = 1, 40 do arInstance:update(arView) end
near("ar bar settles exactly on the target", bar.vertices[3][1],
    arInstance.barX + arInstance.barWidth)
-- The cap would otherwise hang off the end of the track.
eq("the leading cap hides at full", arInstance.dynamic.head.alpha, 0)

-- An empty buffer must read as empty. A minimum bar width left a permanent
-- sliver at 0% that looked like a rendering artefact.
arView.percent = 0
for _ = 1, 60 do arInstance:update(arView) end
eq("ar bar disappears at zero", bar.alpha, 0)

arView.percent = 0.5
for _ = 1, 60 do arInstance:update(arView) end
eq("ar bar comes back above zero", bar.alpha, 1)
check("the leading cap shows mid-bar", arInstance.dynamic.head.alpha > 0)

-- A wireless view has no capacity, so the panel must not divide by it.
local ok2 = pcall(function()
    arInstance:update({name = "Wireless", kind = "wireless", state = states.ONLINE,
        stored = 1e9, capacity = 0, percent = nil, net = 0})
end)
check("ar panel survives a capacity-less view", ok2)

arInstance:remove()
eq("ar panel removes every object", countObjects(glasses), 0)

-- AR anchoring -----------------------------------------------------------------
--
-- The card must be movable: anchored bottom-left it lands on top of Minecraft's
-- chat, which is what the default of top-left avoids.

eq("default anchor keeps clear of the chat", configuration.glassesDefaults().anchor, "top-left")

-- Glasses space for the default 2560x1440 at GUI scale 3.
local resolution = require("lib.utils.screen").size({2560, 1440}, 3)
local cardWidth = 190

local ax, ay = arPanel.anchorPosition("top-left", resolution, cardWidth)
near("top-left sits at the left margin", ax, 4)
near("top-left sits at the top margin", ay, 4)

local bx, by = arPanel.anchorPosition("bottom-right", resolution, cardWidth)
near("bottom-right is inset from the right edge", bx, resolution[1] - cardWidth - 4)
check("bottom-right stays on screen", bx + cardWidth <= resolution[1])
check("bottom-right sits below top-left", by > ay)

local cx = arPanel.anchorPosition("top-center", resolution, cardWidth)
near("top-center is horizontally centred", cx, (resolution[1] - cardWidth) / 2)

-- Every declared anchor must resolve, and none may push the card off screen.
for _, anchor in ipairs(arPanel.ANCHORS) do
    local px, py = arPanel.anchorPosition(anchor, resolution, cardWidth)
    check("anchor " .. anchor .. " stays within the viewport",
        px >= 0 and py >= 0 and px + cardWidth <= resolution[1] and py <= resolution[2])
end

-- "manual" anchors at the origin, which is what turns the offsets into exact
-- coordinates instead of a nudge from a corner.
local mx, my = arPanel.anchorPosition("manual", resolution, cardWidth)
eq("manual anchors at the origin (x)", mx, 0)
eq("manual anchors at the origin (y)", my, 0)

local placed = configuration.glassesDefaults()
placed.anchor = "manual"
placed.offsetX, placed.offsetY = 300, 120
local placedPanel = arPanel.new(fakeGlasses(), placed, theme, resolution)
eq("manual position is used verbatim (x)", placedPanel.x, 300)
eq("manual position is used verbatim (y)", placedPanel.y, 120)

-- An unknown anchor (hand-edited config) must not crash or return nil.
local fx, fy = arPanel.anchorPosition("nonsense", resolution, cardWidth)
check("unknown anchor falls back rather than failing", type(fx) == "number" and type(fy) == "number")

-- The nudge offsets apply on top of the anchor.
local anchored = fakeGlasses()
local nudged = configuration.glassesDefaults()
nudged.anchor = "top-left"
nudged.offsetX, nudged.offsetY = 12, 20
local nudgedPanel = arPanel.new(anchored, nudged, theme, resolution)
near("offsetX shifts the card right", nudgedPanel.x, 4 + 12)
near("offsetY shifts the card down", nudgedPanel.y, 4 + 20)

-- AR manager -------------------------------------------------------------------

local arHud = require("ar")

fakeComponents["glasses-1"] = fakeGlasses()
fakeTypes["glasses-1"] = "glasses"

local hudConfig = configuration.defaults()
hudConfig.buffers = {}
local hud = arHud.new(hudConfig)

-- Rebuild the monitor with two views so cycling has something to rotate through.
config.buffers[1].address = "lsc-address"
clock = 100
monitor:update()

local glassesSettings = configuration.glassesFor(hudConfig, "glasses-1")
glassesSettings.cycle = true
glassesSettings.cycleInterval = 5

hud:update(monitor)
check("hud builds a panel for the glasses", hud.panels["glasses-1"] ~= nil)
local firstIndex = hud.panels["glasses-1"].cycleIndex

-- Before the interval elapses the source must stay put.
hud:update(monitor)
eq("hud does not cycle early", hud.panels["glasses-1"].cycleIndex, firstIndex)

clock = clock + 10
hud:update(monitor)
check("hud cycles after the interval", hud.panels["glasses-1"].cycleIndex ~= firstIndex)

-- Toggling a geometry setting must rebuild rather than leave stale objects.
glassesSettings.compact = true
hud:update(monitor)
check("hud rebuilds when geometry changes", hud.panels["glasses-1"] ~= nil)

glassesSettings.enabled = false
hud:update(monitor)
eq("hud drops the panel when disabled", hud.panels["glasses-1"], nil)

-- AR input ---------------------------------------------------------------------
--
-- OCGlasses has no clickable widget type, so the card's ‹ › buttons are plain
-- rectangles plus hit boxes tested against the hud_click signal.

glassesSettings.enabled = true
glassesSettings.cycle = false
glassesSettings.compact = false
glassesSettings.anchor = "top-left"
glassesSettings.source = nil -- the aggregate
hud:update(monitor)

local card = hud.panels["glasses-1"].instance
eq("‹ maps to prev", card:hitTest(card.x + 8, card.y + 5), "prev")
eq("› maps to next", card:hitTest(card.x + 20, card.y + 5), "next")
eq("the name toggles cycling", card:hitTest(card.x + 40, card.y + 5), "cycle")
eq("a click beside the card misses", card:hitTest(card.x - 50, card.y + 5), nil)
eq("a click below the card misses", card:hitTest(card.x + 8, card.y + 100), nil)

-- Clicking › walks to the next source. From the aggregate (last in the list)
-- it wraps to the first.
local handled = hud:handleSignal(monitor, "hud_click", "Tester", card.x + 20, card.y + 5, 0)
check("hud_click on a button is handled", handled)
eq("› switches the pinned source", glassesSettings.source, "lsc-address")

hud:handleSignal(monitor, "hud_click", "Tester", card.x + 8, card.y + 5, 0)
eq("‹ walks back to the aggregate", glassesSettings.source, nil)

eq("a click that misses the card is not handled",
    hud:handleSignal(monitor, "hud_click", "Tester", 9999, 9999, 0), false)

-- OCGlasses documents these signals as (user, ...), but some OpenComputers
-- component signals lead with the address. Both shapes must work.
hud:handleSignal(monitor, "hud_click",
    "b6ec6652-c56a-4128-a851-4b10b77d2c18", "Tester", card.x + 20, card.y + 5, 0)
eq("a signal carrying a leading address still resolves", glassesSettings.source, "lsc-address")

-- Hotkeys in the free-cursor overlay.
glassesSettings.source = nil
hud:handleSignal(monitor, "hud_keyboard", "Tester", 49, 2) -- '1'
eq("digit 1 selects the first source", glassesSettings.source, "lsc-address")

glassesSettings.cycle = false
hud:handleSignal(monitor, "hud_keyboard", "Tester", 99, 46) -- 'c'
check("c toggles cycling", glassesSettings.cycle)

-- Arrow keys report character 0, so the key code has to be honoured too.
glassesSettings.source = nil
hud:handleSignal(monitor, "hud_keyboard", "Tester", 0, 205) -- right arrow
eq("the right arrow steps the source", glassesSettings.source, "lsc-address")
check("stepping the source leaves cycling off", not glassesSettings.cycle)

-- glasses_on reports the player's real ScaledResolution. Adopting it is what
-- makes the hit boxes line up with where hud_click says the cursor was.
glassesSettings.anchor = "top-right"
hud:handleSignal(monitor, "glasses_on", "Tester", 640, 360)
check("glasses_on records the viewport", hud.viewport["glasses-1"] ~= nil)
eq("viewport width is taken from the signal", hud.viewport["glasses-1"].width, 640)

hud:update(monitor)
local resized = hud.panels["glasses-1"].instance
near("the card is laid out in the reported viewport", resized.x, 640 - 190 - 4)

-- With autoResolution off, the manual GUI-scale settings win again.
glassesSettings.autoResolution = false
glassesSettings.resX, glassesSettings.resY, glassesSettings.scale = 1920, 1080, 2
hud:update(monitor)
near("manual resolution overrides the reported one",
    hud.panels["glasses-1"].instance.x, 1920 / 2 - 190 - 4)

-- Machine names ------------------------------------------------------------------
--
-- getName() can answer with an unlocalized key instead of a name: a live LSC
-- returns "multimachine.supercapacitor". Showing that verbatim is worse than
-- showing what the adapter already knows the machine is.

local sources = require("core.sources")

fakeComponents["keyed-lsc"] = proxy(activeSensor(), {
    getName = function() return "multimachine.supercapacitor" end,
})
fakeTypes["keyed-lsc"] = "gt_machine"

local keyed = sources.read({address = "keyed-lsc", kind = "lsc"})
eq("an unlocalized key is replaced with the adapter's label",
    keyed.name, "Lapotronic Supercapacitor")

-- A real name must survive untouched.
fakeComponents["named-machine"] = proxy(activeSensor(), {
    getName = function() return "Lapotronic Super Capacitor" end,
})
fakeTypes["named-machine"] = "gt_machine"
eq("a real name is kept",
    sources.read({address = "named-machine", kind = "lsc"}).name,
    "Lapotronic Super Capacitor")

-- And a name the user typed always wins.
eq("a custom name outranks both",
    sources.read({address = "keyed-lsc", kind = "lsc", name = "Main bank"}).name,
    "Main bank")

-- Custom names -----------------------------------------------------------------
--
-- A name the user typed must outrank the machine's own everywhere, and must
-- survive a rescan — otherwise "Rescan components" would quietly undo it.

local named = {buffers = {{address = "a1", name = "Main bank", kind = "lsc", enabled = true}}}
configuration.syncBuffers(named, {{address = "a1", name = "Lapotronic Super Capacitor", kind = "lsc"}})
eq("a rescan keeps the custom name", named.buffers[1].name, "Main bank")
eq("a rescan records the machine's own name separately",
    named.buffers[1].detectedName, "Lapotronic Super Capacitor")
eq("a rescan does not duplicate the entry", #named.buffers, 1)

-- A newly discovered buffer adopts the machine's name until renamed.
configuration.syncBuffers(named, {{address = "a2", name = "Battery Buffer", kind = "batterybuffer"}})
eq("a new buffer is added", #named.buffers, 2)
eq("a new buffer takes the machine's name", named.buffers[2].name, "Battery Buffer")

-- The custom name is what reaches the renderers.
fakeComponents["named-lsc"] = proxy(activeSensor())
fakeTypes["named-lsc"] = "gt_machine"
local namedMonitor = monitorLib.new({
    buffers = {{address = "named-lsc", name = "Reactor bank", kind = "lsc", enabled = true}},
})
clock = 500
namedMonitor:update()
eq("the custom name reaches the view", namedMonitor:get("named-lsc").name, "Reactor bank")
-- Including the wireless view hanging off it.
eq("the custom name reaches the wireless view",
    namedMonitor:get("named-lsc:wireless").name, "Reactor bank · Wireless")

-- Distributed mode --------------------------------------------------------------
--
-- Component networks cannot be bridged (a Relay passes messages and explicitly
-- does not expose components), so a remote base sends finished NUMBERS. These
-- tests drive the wire protocol end to end with a fake modem.

local netTransport = require("net")
local netServer = require("net.server")
local netClient = require("net.client")

-- A modem records what it sent and reports which port was opened. The tunnel
-- variant models a Linked Card: send() takes no address because there is
-- exactly one peer.
local function fakeCard(kind)
    local card = {kind = kind, sent = {}, opened = {}}
    card.open = method(function(port) card.opened[port] = true return true end)
    card.close = method(function(port) card.opened[port] = nil return true end)
    if kind == "tunnel" then
        card.send = method(function(...) table.insert(card.sent, {...}) return true end)
    else
        card.broadcast = method(function(...) table.insert(card.sent, {...}) return true end)
        card.send = method(function(...) table.insert(card.sent, {...}) return true end)
    end
    return card
end

local serverModem = fakeCard("modem")
fakeComponents["server-modem"] = serverModem
fakeTypes["server-modem"] = "modem"

local netConfig = {
    network = {role = "server", port = 4242, pollInterval = 2, timeout = 15, name = "Main"},
    screen = {graphWindow = 600},
    buffers = {},
}

local transport = netTransport.new(netConfig)
local netMonitor = monitorLib.new(netConfig)
local srv = netServer.new(netConfig, transport)

clock = 1000
netMonitor:update()
srv:update(netMonitor)

check("the server opens its port", serverModem.opened[4242] == true)
check("the server broadcasts a poll", #serverModem.sent > 0)
eq("the poll goes out on the configured port", serverModem.sent[1][1], 4242)
eq("the poll is tagged with the protocol", serverModem.sent[1][2], netTransport.PROTOCOL)
-- Every message carries the network key, right behind the protocol tag.
eq("the poll carries the network key", serverModem.sent[1][3], transport:key())
eq("the poll names the command", serverModem.sent[1][4], "poll")

-- The server must not re-poll before its interval elapses.
local afterFirst = #serverModem.sent
srv:update(netMonitor)
eq("the server does not re-poll early", #serverModem.sent, afterFirst)
clock = clock + 5
srv:update(netMonitor)
check("the server polls again after the interval", #serverModem.sent > afterFirst)

-- A client answers with its buffers ---------------------------------------------

local clientModem = fakeCard("modem")
local clientComponents = {["client-modem"] = clientModem}
local clientConfig = {
    network = {role = "client", port = 4242, name = "Mining outpost"},
    screen = {graphWindow = 600},
    buffers = {{address = "lsc-address", name = "Outpost LSC", kind = "lsc", enabled = true}},
}

-- Point the shared component stub at the client's card for this stretch.
fakeComponents["client-modem"] = clientModem
fakeTypes["client-modem"] = "modem"
fakeComponents["server-modem"] = nil
fakeTypes["server-modem"] = nil

local clientTransport = netTransport.new(clientConfig)
local clientMonitor = monitorLib.new(clientConfig)
local cli = netClient.new(clientConfig, clientTransport)

clock = 1100
clientMonitor:update()

local payload = cli:payload(clientMonitor)
eq("the client reports its node name", payload.name, "Mining outpost")
check("the client reports its buffers", #payload.buffers > 0)

-- The tracker holds hundreds of samples; it must never reach the wire.
for _, buffer in ipairs(payload.buffers) do
    eq("no tracker is serialized for " .. tostring(buffer.name), buffer.tracker, nil)
end

-- The aggregate is the server's job across every base; forwarding it would
-- double-count.
for _, buffer in ipairs(payload.buffers) do
    check("the aggregate is not forwarded", buffer.id ~= monitorLib.AGGREGATE_ID)
end

-- The exact decimal string must survive the wire: an LSC past 2^53 cannot be
-- represented as a double, so losing the string would silently round the figure.
local lscBuffer
for _, buffer in ipairs(payload.buffers) do
    if buffer.id == "lsc-address" then lscBuffer = buffer end
end
check("the LSC is in the payload", lscBuffer ~= nil)
eq("the exact stored string is carried over the wire", lscBuffer.storedText, "263870238034")
eq("the custom name is carried over the wire", lscBuffer.name, "Outpost LSC")

-- A poll gets answered.
cli:onMessage(clientMonitor, "client-modem", "server-address", 4242, "poll")
check("the client answers a poll", #clientModem.sent > 0)
local answer = clientModem.sent[#clientModem.sent]
eq("the answer goes to the caller", answer[1], "server-address")
eq("the answer is tagged with the protocol", answer[3], netTransport.PROTOCOL)
eq("the answer carries the network key", answer[4], clientTransport:key())
eq("the answer names the command", answer[5], "status")

-- A client ignores commands meant for nobody in particular.
local before = #clientModem.sent
eq("the client ignores an unknown command",
    cli:onMessage(clientMonitor, "client-modem", "server-address", 4242, "nonsense"), false)
eq("nothing was sent for an unknown command", #clientModem.sent, before)

-- The server folds the answer in ------------------------------------------------

local encoded = require("serialization").serialize(payload)

clock = 2000
srv:onMessage(netMonitor, "server-modem", "outpost-address", 4242, 120, "status", encoded)
netMonitor:update()

eq("the server lists one client", #srv:list(), 1)
eq("the client is named", srv:list()[1].name, "Mining outpost")
eq("the client's distance is recorded", srv:list()[1].distance, 120)

-- Namespaced by node so two bases running the same machine cannot collide.
local remoteId = "net:" .. ("outpost-address"):sub(1, 8) .. ":lsc-address"
local remoteView = netMonitor:get(remoteId)
check("a remote buffer becomes a view", remoteView ~= nil)
eq("the remote view is marked remote", remoteView.remote, true)
-- Prefixed with the node, or two bases with the same machine are indistinguishable.
check("the remote view carries the node name", remoteView.name:find("Mining outpost", 1, true) ~= nil)

-- "All buffers" that quietly meant "this network only" would be worse than useless.
local netAggregate = netMonitor:get(monitorLib.AGGREGATE_ID)
check("remote buffers reach the aggregate", netAggregate.stored > 0)

-- Watchdog: wireless has no link-down signal, so silence is the only symptom.
clock = 2000 + 60
srv:update(netMonitor)
netMonitor:update()
check("a silent client is marked offline", srv:list()[1].offline == true)
eq("a stale remote buffer reads as MISSING", netMonitor:get(remoteId).state, states.MISSING)
-- Its last-known numbers must not be counted as live.
local staleAggregate = netMonitor:get(monitorLib.AGGREGATE_ID)
eq("an offline base leaves the aggregate", staleAggregate.stored, 0)

-- A fresh answer brings it back.
clock = 2100
srv:onMessage(netMonitor, "server-modem", "outpost-address", 4242, 120, "status", encoded)
netMonitor:update()
eq("a client that answers again is online", srv:list()[1].offline, false)
check("its buffers return to the aggregate", netMonitor:get(monitorLib.AGGREGATE_ID).stored > 0)

srv:forget("outpost-address")
srv:publish(netMonitor)
netMonitor:update()
eq("forgetting a client drops it", #srv:list(), 0)
eq("its buffers go with it", netMonitor:get(remoteId), nil)

-- Garbage on the port must not take the server down.
local survived = pcall(function()
    srv:onMessage(netMonitor, "server-modem", "junk", 4242, 0, "status", "not serialized lua {{{")
end)
check("malformed payloads are survivable", survived)
eq("garbage adds no client", #srv:list(), 0)

-- Roles are inert unless selected -----------------------------------------------

netConfig.network.role = "client"
local quietSent = #serverModem.sent
srv:update(netMonitor)
eq("a server does nothing while the role is client", #serverModem.sent, quietSent)

clientConfig.network.role = "server"
local quietClient = #clientModem.sent
eq("a client does not answer while the role is server",
    cli:onMessage(clientMonitor, "client-modem", "server-address", 4242, "poll"), false)
eq("and sends nothing", #clientModem.sent, quietClient)

-- Isolation between players -----------------------------------------------------
--
-- The scenario this exists for: a shared server where a neighbour also runs
-- ARGUS. modem.broadcast reaches EVERY modem in range that opened the port, and
-- the default port is the same for everyone — so without a key their server
-- would poll our clients and our buffers would land on their screen. Both ways.

clientConfig.network.role = "client"

local mine = netTransport.new({network = {key = "MINE1234"}})
local theirs = netTransport.new({network = {key = "THEM5678"}})

check("a message from my own network is accepted",
    mine:accepts(netTransport.PROTOCOL, "MINE1234"))
check("a neighbour's ARGUS is rejected",
    not mine:accepts(netTransport.PROTOCOL, "THEM5678"))
check("another program on the same port is rejected",
    not mine:accepts("someoneelse", "MINE1234"))
check("a message with no key at all is rejected",
    not mine:accepts(netTransport.PROTOCOL, nil))

-- Two computers must not share a key by default, or the whole thing is moot the
-- moment two players install it without touching the setting.
eq("the default key comes from this computer's address",
    netTransport.new({network = {}}):key(),
    (require("computer").address():gsub("%-", ""):sub(1, 8):upper()))
check("a configured key wins over the default", mine:key() == "MINE1234")

-- End to end: a neighbour's poll must not extract our buffers.
local neighbourConfig = {network = {role = "client", port = 4242, key = "MINE1234"}}
local neighbourTransport = netTransport.new(neighbourConfig)
check("a neighbour's key does not match ours",
    not neighbourTransport:accepts(netTransport.PROTOCOL, "THEM5678"))

-- And their status report must not be folded into our monitor.
local intruderConfig = {
    network = {role = "server", port = 4242, timeout = 15, key = "MINE1234"},
    screen = {graphWindow = 600}, buffers = {},
}
local intruderTransport = netTransport.new(intruderConfig)
local guarded = netServer.new(intruderConfig, intruderTransport)
local guardedMonitor = monitorLib.new(intruderConfig)
-- The routing layer is what enforces this, so prove the guard it relies on.
check("a foreign status is filtered before it reaches the server",
    not intruderTransport:accepts(netTransport.PROTOCOL, "THEM5678"))
guardedMonitor:update()
eq("no foreign clients appear", #guarded:list(), 0)

-- A Linked Card carries the same protocol --------------------------------------

fakeComponents["client-modem"] = nil
fakeTypes["client-modem"] = nil
local link = fakeCard("tunnel")
fakeComponents["link-card"] = link
fakeTypes["link-card"] = "tunnel"

clientConfig.network.role = "client"
local tunnelTransport = netTransport.new(clientConfig)
local tunnelClient = netClient.new(clientConfig, tunnelTransport)
tunnelClient:onMessage(clientMonitor, "link-card", "server-address", 0, "poll")

check("a tunnel answers a poll", #link.sent > 0)
-- send() on a Linked Card takes no address: it has exactly one peer.
eq("the tunnel reply carries no address", link.sent[1][1], netTransport.PROTOCOL)
eq("the tunnel reply carries the network key", link.sent[1][2], tunnelTransport:key())
eq("the tunnel reply names the command", link.sent[1][3], "status")

-- Module cache purge -------------------------------------------------------------
--
-- init.lua drops our own modules from package.loaded on startup, because OpenOS
-- keeps one require cache for the whole boot session. A namespace missing from
-- that list is invisible until an update touches it, and then it surfaces as a
-- method that plainly exists in the file being nil — which is exactly what
-- happened when `net` was added and the list was not.
--
-- Same shape as the manifest check below: compare the declared list against
-- what actually loads, rather than trusting that someone remembered.

local function fileContents(path)
    local handle = io.open(path, "r")
    if not handle then return nil end
    local body = handle:read("*a")
    handle:close()
    return body
end

local initSource = fileContents("init.lua")
check("init.lua is readable", initSource ~= nil)

if initSource then
    local block = initSource:match("local OWN_MODULES = {(.-)}")
    check("init.lua declares a purge list", block ~= nil)

    local patterns = {}
    for pattern in (block or ""):gmatch('"([^"]+)"') do
        table.insert(patterns, pattern)
    end
    check("the purge list has entries", #patterns > 0)

    local function purged(name)
        for _, pattern in ipairs(patterns) do
            if name:match(pattern) then return true end
        end
        return false
    end

    for name in pairs(package.loaded) do
        if name:match("^lib%.") or name:match("^core") or name:match("^ui%.")
            or name == "ar" or name:match("^ar%.") or name == "net"
            or name:match("^net%.") or name == "config" or name == "version" then
            check("init.lua purges " .. name, purged(name),
                "add a pattern covering '" .. name .. "' to OWN_MODULES in init.lua")
        end
    end

    -- The regression itself: net is the namespace that was missed.
    check("net is purged", purged("net"))
    check("net.server is purged", purged("net.server"))

    -- And the list must not be so broad it evicts OpenOS's own libraries, which
    -- would be a far worse bug than the one it prevents.
    for _, stdlib in ipairs({"component", "computer", "filesystem", "event",
                             "serialization", "term", "shell", "string", "table"}) do
        check("the purge list spares " .. stdlib, not purged(stdlib))
    end
end

-- craft ------------------------------------------------------------------------
--
-- The AE2 crafting API is a GTNH addition (NetworkControl.scala in the 1.11.20-GTNH
-- fork); upstream OpenComputers has nothing like it. These fixtures reproduce its
-- exact shapes: getCpus() hands back {name, storage, coprocessors, busy, cpu},
-- the item lists come from convert(), which returns null for a stack it cannot
-- describe — and a null lands in Lua as a HOLE in the array.
--
-- Stalls and ordering are the parts worth testing hardest, because neither is
-- read from the API: AE2 exposes no isStalled() and no job order, so both are
-- derived here and a mistake would be a confidently wrong number in the HUD.

local craftLib = require("core.craft")

local function aeItem(name, label, size)
    return {name = name, label = label, size = size, damage = 0, isCraftable = false}
end

-- One CPU. `spec` is mutated between polls to simulate a job progressing.
local function fakeCpu(spec)
    local cpu = {}
    cpu.isActive = method(function() return spec.busy end)
    cpu.isBusy = method(function() return spec.busy end)
    cpu.activeItems = method(function() return spec.active or {} end)
    cpu.pendingItems = method(function() return spec.pending or {} end)
    cpu.storedItems = method(function() return spec.stored or {} end)
    cpu.finalOutput = method(function()
        if spec.output then return spec.output end
        -- The real driver returns (null, reason). "No crafting monitor" is the
        -- one that means "add a block", not "nothing is running".
        return nil, spec.outputError or "Nothing is crafted"
    end)
    return cpu
end

-- A whole me_controller proxy. Built directly rather than through proxy() above,
-- which is a GregTech sensor fixture: an ME controller has no sensor text, and
-- getCpus is the only method that matters here.
local function fakeController(specs)
    local controller = {address = "me-fixture", type = "me_controller"}
    controller.getCpus = method(function()
        local out = {}
        for i, spec in ipairs(specs) do
            out[i] = {
                name = spec.name,
                storage = spec.storage or 1024,
                coprocessors = spec.coprocessors or 0,
                busy = spec.busy,
                cpu = fakeCpu(spec),
            }
        end
        return out
    end)
    return controller
end

do
    local busySpec = {
        name = "Assembly",
        busy = true,
        output = {name = "gt:ingot", label = "Titanium Ingot", size = 64},
        active = {aeItem("gt:rutile", "Rutile", 12), aeItem("gt:dust", "Magnesium Dust", 30)},
        -- A hole, exactly as convert() returning null produces. ipairs() would
        -- stop at index 1 here and silently under-report the pending work.
        pending = {[1] = aeItem("gt:ticl4", "Titanium Tetrachloride", 4),
                   [3] = aeItem("gt:salt", "Salt", 9)},
        stored = {aeItem("gt:coke", "Coke", 5)},
    }
    local idleSpec = {name = "Small", busy = false}

    fakeComponents["me-1"] = fakeController({busySpec, idleSpec})
    fakeTypes["me-1"] = "me_controller"

    local craftConfig = {craft = {stallSeconds = 120, emptyStallSeconds = 15}}
    local craftMonitor = craftLib.new(craftConfig)

    clock = 5000
    craftMonitor:update()

    local summary = craftMonitor:summary()
    eq("craft counts every CPU", summary.total, 2)
    eq("craft counts only busy CPUs as busy", summary.busy, 1)
    eq("craft reports no stall on the first poll", summary.stalled, 0)

    -- The driver indexes CPUs from 0 and the Cpu value keeps that index, so the
    -- ids must match what a script calling getCpus() directly would see.
    local job = craftMonitor:get("me-1#0")
    check("craft ids the first CPU as #0", job ~= nil)
    eq("craft reads the CPU name", job.cpuName, "Assembly")
    eq("craft reads the ordered item", job.output and job.output.label, "Titanium Ingot")
    eq("craft reads the ordered amount", job.output and job.output.size, 64)

    -- Sorted by size descending: pairs() has no order, so an unsorted list would
    -- reshuffle between polls and make the HUD row flicker.
    eq("craft sorts active items by size", job.active[1].label, "Magnesium Dust")
    eq("craft surfaces the largest active stack as `now`", job.now.label, "Magnesium Dust")

    eq("craft skips holes in the item list", #job.pending, 2)
    eq("craft surfaces the largest pending stack as `next`", job.next.label, "Salt")

    eq("craft reads stored intermediates", #job.stored, 1)
    eq("craft marks a working CPU as CRAFTING", job.state, craftLib.CRAFTING)

    local idle = craftMonitor:get("me-1#1")
    eq("craft marks a free CPU as IDLE", idle.state, craftLib.IDLE)
    -- An idle CPU is not read at all: four calls per CPU is the cost this saves
    -- on a network where most sit free.
    eq("craft does not read items off an idle CPU", #idle.active, 0)

    -- Stall: nothing changes -------------------------------------------------
    clock = 5000 + 119
    craftMonitor:update()
    eq("craft holds off on a stall below the threshold",
        craftMonitor:get("me-1#0").state, craftLib.CRAFTING)

    clock = 5000 + 121
    craftMonitor:update()
    job = craftMonitor:get("me-1#0")
    eq("craft flags a frozen job as STALLED", job.state, craftLib.STALLED)
    eq("craft says why it stalled", job.stallReason, "no progress")
    check("craft reports how long it has been frozen", (job.stalledFor or 0) >= 121)
    eq("craft counts the stall in the summary", craftMonitor:summary().stalled, 1)

    -- Progress clears the stall.
    busySpec.active = {aeItem("gt:rutile", "Rutile", 6)}
    clock = 5000 + 130
    craftMonitor:update()
    eq("craft clears the stall once a reading changes",
        craftMonitor:get("me-1#0").state, craftLib.CRAFTING)

    -- Stall: nothing dispatched ----------------------------------------------
    -- Busy with work pending but no machine running any of it. This is the
    -- strong signal, so it fires on the short threshold, not the long one.
    busySpec.active = {}
    busySpec.pending = {aeItem("gt:ticl4", "Titanium Tetrachloride", 4)}
    clock = 6000
    craftMonitor:update()
    eq("craft does not call an empty machine list a stall immediately",
        craftMonitor:get("me-1#0").state, craftLib.CRAFTING)

    clock = 6000 + 16
    craftMonitor:update()
    job = craftMonitor:get("me-1#0")
    eq("craft stalls fast when nothing is dispatched", job.state, craftLib.STALLED)
    eq("craft distinguishes a stuck job from a slow one", job.stallReason,
        "nothing dispatched to any machine")
    eq("craft still names what should have run next", job.next.label,
        "Titanium Tetrachloride")

    -- busy() ordering ---------------------------------------------------------
    idleSpec.busy = true
    idleSpec.active = {aeItem("gt:plate", "Steel Plate", 2)}
    clock = 6000 + 17
    craftMonitor:update()
    local busyJobs = craftMonitor:busy()
    eq("craft lists every busy CPU", #busyJobs, 2)
    -- The card has room for a few rows; the stalled job is the one worth them.
    eq("craft puts the stalled job first", busyJobs[1].id, "me-1#0")

    -- A finished job must not leave its stall timer behind for the next one.
    busySpec.busy = false
    clock = 7000
    craftMonitor:update()
    eq("craft forgets a finished job", craftMonitor:get("me-1#0").state, craftLib.IDLE)
    busySpec.busy = true
    busySpec.active = {}
    busySpec.pending = {aeItem("gt:ticl4", "Titanium Tetrachloride", 4)}
    clock = 7001
    craftMonitor:update()
    eq("craft starts the next job's stall clock from zero",
        craftMonitor:get("me-1#0").state, craftLib.CRAFTING)

    fakeComponents["me-1"] = nil
    fakeTypes["me-1"] = nil
end

-- Unnamed CPUs are labelled from 1, matching how a player counts them, even
-- though the driver (and the opaque job id) index from 0.
do
    local controller = fakeController({
        {busy = true, active = {aeItem("gt:x", "X", 1)}},
        {busy = true, active = {aeItem("gt:y", "Y", 1)}},
    })
    fakeComponents["me-num"] = controller
    fakeTypes["me-num"] = "me_controller"

    local m = craftLib.new({craft = {}})
    clock = 20000
    m:update()
    eq("craft labels the first unnamed CPU as 1, not 0", m:get("me-num#0").cpuName, "CPU 1")
    eq("craft labels the second unnamed CPU as 2", m:get("me-num#1").cpuName, "CPU 2")
    -- The id stays 0-based, so a getCpus() script still lines up.
    check("craft keeps the job id 0-based", m:get("me-num#0") ~= nil)

    fakeComponents["me-num"] = nil
    fakeTypes["me-num"] = nil
end

-- The Crafting Monitor requirement.
--
-- finalOutput() is read off a TileCraftingMonitorTile inside the CPU cluster, so
-- a CPU assembled without one reports nothing and there is NO software fallback.
-- The UI leans on this error text to tell the player to add a block, rather than
-- showing "?" — so the text reaching it is worth a test.
do
    local spec = {
        name = "Bare",
        busy = true,
        outputError = "No crafting monitor",
        active = {aeItem("gt:rutile", "Rutile", 1)},
    }
    fakeComponents["me-2"] = fakeController({spec})
    fakeTypes["me-2"] = "me_controller"

    local craftMonitor = craftLib.new({craft = {}})
    clock = 8000
    craftMonitor:update()

    local job = craftMonitor:get("me-2#0")
    check("craft reports no output without a Crafting Monitor", job.output == nil)
    eq("craft keeps the driver's reason", job.outputError, "No crafting monitor")
    -- The job itself is still perfectly readable; only its final output is not.
    eq("craft still tracks a chain without a Crafting Monitor", job.now.label, "Rutile")

    fakeComponents["me-2"] = nil
    fakeTypes["me-2"] = nil
end

-- No ME network at all: the card and the page both key off this, and it must be
-- an ordinary state rather than an error that takes the app down.
do
    local craftMonitor = craftLib.new({craft = {}})
    craftMonitor:update()
    local summary = craftMonitor:summary()
    eq("craft reports no CPUs without an ME component", summary.total, 0)
    check("craft explains why it found nothing", summary.error ~= nil)
    eq("craft lists nothing to draw", #craftMonitor:list(), 0)
end

-- stock ------------------------------------------------------------------------
--
-- The per-buffer ME item/fluid watch. Same driver and same convert()-hole
-- hazard as craft, but a different set of getters: getItemInNetwork for a single
-- watched amount, getFluidsInNetwork for all fluids, getItemsInNetwork for the
-- picker's whole-network listing. The union-of-watched dedup, the hole-skipping
-- and the "absent reads as zero" rule are the parts worth pinning down.

local stockLib = require("core.stock")

local function aeStack(name, label, size, damage)
    return {name = name, label = label, size = size, damage = damage or 0}
end
local function aeFluid(name, label, amount)
    return {name = name, label = label, amount = amount}
end

-- An ME proxy exposing the stock getters. getItemInNetwork resolves against the
-- same item table, honouring name+damage, and returns nil for anything absent.
local function fakeMe(items, fluids)
    local ctrl = {address = "me-stock", type = "me_interface"}
    ctrl.getItemsInNetwork = method(function() return items end)
    ctrl.getFluidsInNetwork = method(function() return fluids end)
    ctrl.getItemInNetwork = method(function(name, damage)
        for _, it in pairs(items) do
            if type(it) == "table" and it.name == name and (it.damage or 0) == (damage or 0) then
                return it
            end
        end
        return nil
    end)
    return ctrl
end

do
    local items = {
        [1] = aeStack("gt:ingot.ti", "Titanium Ingot", 4096),
        -- A hole at [2], exactly as convert() returning null produces. pairs()
        -- must see the two stacks either side; ipairs() would stop at the gap.
        [3] = aeStack("gt:plate.steel", "Steel Plate", 2310),
        [4] = aeStack("gt:dust.small", "Small Pile", 5),
    }
    local fluids = {
        [1] = aeFluid("fluid.tin", "Molten Tin", 144000),
        [3] = aeFluid("fluid.water", "Water", 16000000),  -- hole at [2]
    }
    fakeComponents["me-stock"] = fakeMe(items, fluids)
    fakeTypes["me-stock"] = "me_interface"

    local config = {
        stock = {enabled = true},
        buffers = {
            {address = "lsc-a", name = "LSC A", stock = {enabled = true, watch = {
                {kind = "item", name = "gt:ingot.ti", damage = 0, label = "Titanium Ingot"},
                {kind = "item", name = "gt:missing", damage = 0, label = "Absent Thing"},
                {kind = "fluid", name = "fluid.tin", label = "Molten Tin"},
            }}},
            {address = "lsc-b", name = "LSC B", stock = {enabled = true, watch = {
                -- Shares Titanium with LSC A: the union must collapse it to one
                -- lookup, plus a unique item of its own.
                {kind = "item", name = "gt:ingot.ti", damage = 0, label = "Titanium Ingot"},
                {kind = "item", name = "gt:plate.steel", damage = 0, label = "Steel Plate"},
            }}},
        },
    }

    local mon = stockLib.new(config)
    clock = 100
    mon:update()

    eq("stock collapses an item watched beside two buffers to one lookup",
        #mon:watched(), 4)

    -- rowsFor keeps the buffer's own order, and reads live counts.
    local rows = mon:rowsFor(config.buffers[1])
    eq("stock draws one row per watched entry", #rows, 3)
    eq("stock reads a present item's count", rows[1].count, 4096)
    check("stock marks a present item present", rows[1].present)
    -- Absent is a reading, not an error: the row stays, at zero.
    eq("stock shows a missing item as zero", rows[2].count, 0)
    check("stock marks a missing item not present", not rows[2].present)
    eq("stock reads a fluid by amount", rows[3].count, 144000)
    eq("stock tags the fluid row as a fluid", rows[3].kind, "fluid")

    -- Keys ---------------------------------------------------------------------
    eq("stock keys an item stably", stockLib.key("item", "x", 2), stockLib.key("item", "x", 2))
    check("stock folds damage into an item's identity",
        stockLib.key("item", "x", 1) ~= stockLib.key("item", "x", 2))
    check("stock keeps a fluid distinct from an item of the same name",
        stockLib.key("fluid", "x") ~= stockLib.key("item", "x", 0))

    -- networkListing: the picker's whole-network view.
    local listing = mon:networkListing()
    eq("stock lists every described item, skipping holes", #listing.items, 3)
    eq("stock sorts the network biggest first", listing.items[1].label, "Titanium Ingot")
    eq("stock sorts the smallest stack last", listing.items[3].label, "Small Pile")
    eq("stock lists fluids too, holes skipped", #listing.fluids, 2)
    eq("stock sorts fluids by amount", listing.fluids[1].label, "Water")

    -- A buffer that turned its own list off drops out of the union entirely.
    config.buffers[2].stock.enabled = false
    eq("stock drops a buffer whose list is switched off", #mon:watched(), 3)
    config.buffers[2].stock.enabled = true

    -- The master switch gates everything.
    config.stock.enabled = false
    eq("stock watches nothing when the feature is off", #mon:watched(), 0)
    eq("stock draws no rows when the feature is off", #mon:rowsFor(config.buffers[1]), 0)
    config.stock.enabled = true

    -- A controller that answers crafting but not the network getters must be
    -- skipped, not picked blindly — it sorts first by address, so a naive pick
    -- would land on it and read nothing.
    fakeComponents["me-craftonly"] = fakeController({{name = "x", busy = false}})
    fakeTypes["me-craftonly"] = "me_controller"
    local mon2 = stockLib.new(config)
    mon2:update()
    eq("stock skips a controller without the network getters",
        mon2:rowsFor(config.buffers[1])[1].count, 4096)
    fakeComponents["me-craftonly"] = nil
    fakeTypes["me-craftonly"] = nil

    fakeComponents["me-stock"] = nil
    fakeTypes["me-stock"] = nil
end

-- No ME network: an ordinary empty state, not a crash.
do
    local config = {stock = {enabled = true}, buffers = {
        {address = "lsc-a", stock = {enabled = true, watch = {
            {kind = "item", name = "gt:x", damage = 0, label = "X"},
        }}},
    }}
    local mon = stockLib.new(config)
    mon:update()
    check("stock reports why it found no network", mon.error ~= nil)
    eq("stock shows a watched item as zero with no network",
        mon:rowsFor(config.buffers[1])[1].count, 0)
    local listing, err = mon:networkListing()
    check("stock returns no listing without a network", listing == nil)
    check("stock explains the missing listing", err ~= nil)
end

-- update -----------------------------------------------------------------------
--
-- The network and shell plumbing (check/apply) needs an Internet Card and the
-- OpenOS shell, so it is not desktop-testable — but the delivery-critical string
-- logic IS, and it is exactly the part DETAILS.md warns about: parse the version
-- out of a version.lua body, and pin an install to an immutable TAG rather than
-- a moving ref the CDN caches per file.

local updateLib = require("core.update")

eq("update parses a bare version.lua body",
    updateLib.parseVersion('return "2.5.0"'), "2.5.0")
-- The real file leads with a comment block; the parse must skip to the string.
eq("update parses a version.lua with comments",
    updateLib.parseVersion('-- bump me\nreturn "2.4.0"\n'), "2.4.0")
eq("update returns nil for a body with no version string",
    updateLib.parseVersion("return nothing"), nil)
eq("update returns nil for a non-string body", updateLib.parseVersion(nil), nil)

-- Pinning: a version becomes the tag setup.lua installs from; a SHA is already
-- immutable and must be left untouched.
eq("update tags a bare version", updateLib.tagFor("2.5.0"), "v2.5.0")
eq("update leaves an already-tagged version alone", updateLib.tagFor("v2.5.0"), "v2.5.0")
eq("update leaves a commit SHA as a ref", updateLib.tagFor("a1b2c3d"), "a1b2c3d")

-- current() is the running build, straight from version.lua.
eq("update reports the running version", updateLib.current(), require("version"))

-- SemVer comparison: the guard that stops the updater ever offering a version
-- that is not strictly newer. Its absence — a plain "differs?" check against a
-- stale, CDN-cached @latest — is what once downgraded an install to an OLD tag.
eq("update sees a newer patch", updateLib.compare("2.5.3", "2.5.2"), 1)
eq("update sees an older version as older", updateLib.compare("2.4.0", "2.5.2"), -1)
eq("update sees equal versions as equal", updateLib.compare("2.5.2", "2.5.2"), 0)
eq("update compares minor before patch", updateLib.compare("2.6.0", "2.5.9"), 1)
eq("update compares major first", updateLib.compare("3.0.0", "2.9.9"), 1)
eq("update ignores a leading v", updateLib.compare("v2.5.3", "2.5.2"), 1)
eq("update treats 2.5 and 2.5.0 as equal", updateLib.compare("2.5", "2.5.0"), 0)
-- The whole point: a stale @latest older than the running build is NOT an update.
check("update refuses to call an older latest an update",
    updateLib.compare("2.4.0", "2.5.2") <= 0)

-- AR crafting card -------------------------------------------------------------
--
-- The second card on the same glasses. Two things matter beyond layout: the
-- cards must stay independent (either can be worn alone), and objects must be
-- created once and mutated — OCGlasses has no frame boundary, so a card that
-- rebuilt per poll would leak objects into the glasses until they choke.

do
    local spec = {
        name = "Assembly",
        busy = true,
        output = {name = "gt:ingot", label = "Titanium Ingot", size = 64},
        active = {aeItem("gt:rutile", "Rutile", 12)},
        pending = {aeItem("gt:salt", "Salt", 9)},
        stored = {},
    }
    fakeComponents["me-3"] = fakeController({spec})
    fakeTypes["me-3"] = "me_controller"

    local craftMonitor = craftLib.new({craft = {}})
    clock = 9000
    craftMonitor:update()

    local cardConfig = configuration.defaults()
    cardConfig.buffers = {}
    local cardHud = arHud.new(cardConfig)

    local settings = configuration.glassesFor(cardConfig, "glasses-1")
    settings.enabled = false          -- energy card off, to prove independence
    settings.craft.enabled = true
    settings.craft.anchor = "top-left"
    settings.craft.rows = 3

    cardHud:update(monitor, craftMonitor)
    check("hud builds the crafting card", cardHud.craftPanels["glasses-1"] ~= nil)
    eq("the crafting card does not need the energy card", cardHud.panels["glasses-1"], nil)

    local glasses = fakeComponents["glasses-1"]
    local objectCount = countObjects(glasses)
    cardHud:update(monitor, craftMonitor)
    cardHud:update(monitor, craftMonitor)
    eq("the crafting card mutates its objects instead of leaking new ones",
        countObjects(glasses), objectCount)

    -- Hit boxes ---------------------------------------------------------------
    local card = cardHud.craftPanels["glasses-1"].instance
    eq("the crafting card hints its fold key on itself", card.dynamic.collapse.text, "-")
    eq("the header toggles the stalled filter", card:hitTest(card.x + 20, card.y + 5),
        "craft:filter")
    eq("‹ maps to a page back", card:hitTest(card.x + card.width - 24, card.y + 5),
        "craft:prev")
    eq("› maps to a page forward", card:hitTest(card.x + card.width - 12, card.y + 5),
        "craft:next")
    eq("a click below the crafting card misses", card:hitTest(card.x + 20, card.y + 500), nil)

    local handled = cardHud:handleSignal(monitor, "hud_click", "Tester",
        card.x + 20, card.y + 5, 0)
    check("a click on the header is handled", handled)
    check("the click toggled the stalled filter", settings.craft.stalledOnly)

    -- Keys --------------------------------------------------------------------
    -- Distinct from the energy bindings on purpose: ← → keep switching source,
    -- so a player's existing habits are untouched.
    --
    -- The signal is fed in its REAL shape: the routing key is the LWJGL SCANCODE
    -- in the last position, and the `character` before it is the junk OCGlasses
    -- actually sends (a live capture showed "[" as 27, "]" as 29). A test that
    -- put the ASCII code in `character` is exactly what hid the bug where every
    -- symbol hotkey did nothing in game.
    cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 0, 33)   -- 'f' = 33
    check("F toggles the stalled filter back", not settings.craft.stalledOnly)

    check("] pages the crafting card forward",
        cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 29, 27))  -- ']' = 27
    eq("paging moved the card", card.page, 1)
    check("[ pages the crafting card back",
        cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 27, 26))  -- '[' = 26
    eq("paging moved the card back", card.page, 0)
    -- Nothing to page to, so the card must not pretend it handled the key.
    check("[ at the start is not handled",
        not cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 27, 26))

    -- The real signal leads with the glasses ADDRESS; handleSignal must strip it
    -- and still route by scancode. This is the exact 5-field shape a live capture
    -- showed: (address, user, junk-char, scancode).
    check("] pages even with the leading glasses-address arg",
        cardHud:handleSignal(monitor, "hud_keyboard",
            "b6ec6652-c56a-4128-a851-4b10b77d2c18", "Tester", 29, 27))
    eq("the full-signal form still moved the page", card.page, 1)
    cardHud:handleSignal(monitor, "hud_keyboard",
        "b6ec6652-c56a-4128-a851-4b10b77d2c18", "Tester", 27, 26)  -- back to page 0

    -- With no energy card up, the energy keys must not silently mutate a hidden
    -- panel's source.
    check("← is ignored while only the crafting card is worn",
        not cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 0, 203))

    -- A page left pointing past the end would show an empty card while work runs.
    card.page = 5
    cardHud:update(monitor, craftMonitor)
    eq("the card clamps a page that ran off the end", card.page, 0)

    -- Fold toggle. The − in the header collapses the card to its strip, and the
    -- change rides the rebuild (it is geometry), so the panel object is replaced.
    eq("the header − maps to collapse", card:hitTest(card.x + 8, card.y + 5), "craft:collapse")
    check("clicking − folds the crafting card",
        cardHud:handleSignal(monitor, "hud_click", "Tester", card.x + 8, card.y + 5, 0))
    check("the fold is saved to settings", settings.craft.collapsed)
    cardHud:update(monitor, craftMonitor)
    local folded = cardHud.craftPanels["glasses-1"].instance
    check("a folded card reports itself collapsed", folded.collapsed)
    check("a folded card is shorter than the full one", folded.height < card.height)
    -- The whole folded strip is the expand button.
    eq("clicking a folded card expands it",
        folded:hitTest(folded.x + 40, folded.y + 5), "craft:collapse")
    cardHud:handleSignal(monitor, "hud_click", "Tester", folded.x + 40, folded.y + 5, 0)
    check("expanding clears the collapsed flag", not settings.craft.collapsed)
    cardHud:update(monitor, craftMonitor)
    card = cardHud.craftPanels["glasses-1"].instance

    -- The - key folds it too (scancode 12; the character is the junk OCGlasses sends).
    check("the - key folds the crafting card",
        cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 13, 12))
    check("the - key set the collapsed flag", settings.craft.collapsed)
    cardHud:update(monitor, craftMonitor)
    check("the - key unfolds it again",
        cardHud:handleSignal(monitor, "hud_keyboard", "Tester", 13, 12))
    check("the - key cleared the collapsed flag", not settings.craft.collapsed)
    cardHud:update(monitor, craftMonitor)
    card = cardHud.craftPanels["glasses-1"].instance

    settings.craft.enabled = false
    cardHud:update(monitor, craftMonitor)
    eq("hud drops the crafting card when disabled", cardHud.craftPanels["glasses-1"], nil)

    -- Crafting switched off in the config: nil craft monitor, no card, no error.
    settings.craft.enabled = true
    cardHud:update(monitor, nil)
    eq("hud draws no crafting card without a craft monitor",
        cardHud.craftPanels["glasses-1"], nil)

    cardHud:removeAll()
    eq("removeAll clears every crafting object from the glasses", countObjects(glasses), 0)

    fakeComponents["me-3"] = nil
    fakeTypes["me-3"] = nil
end

-- AR stock card ----------------------------------------------------------------
--
-- The third card on the same glasses. Like the crafting card it must stay
-- independent (worn alone) and must not leak objects. Its own twist is that it
-- follows the buffer the glasses are showing — it reads whichever view the
-- energy card would display and shows that buffer's watchlist.

do
    local states = require("core.states")

    local scConfig = configuration.defaults()
    scConfig.buffers = {
        {address = "lsc-sc", name = "Main LSC", kind = "lsc", enabled = true,
         stock = {enabled = true, watch = {
            {kind = "item", name = "gt:ti", damage = 0, label = "Titanium Ingot"},
            {kind = "fluid", name = "fl:tin", label = "Molten Tin"},
         }}},
    }

    -- One physical buffer view, staged directly (buildView decorates the table).
    local scMonitor = monitorLib.new(scConfig)
    clock = 12000
    local view = scMonitor:buildView("lsc-sc", {
        name = "Main LSC", kind = "lsc", state = states.ONLINE,
        address = "lsc-sc", stored = 100, capacity = 200,
    }, clock)
    view.address = "lsc-sc"
    scMonitor.views["lsc-sc"] = view
    table.insert(scMonitor.order, "lsc-sc")

    -- A stock monitor with the amounts already polled; one item out of stock.
    local scStock = stockLib.new(scConfig)
    scStock.snapshot = {
        [stockLib.key("item", "gt:ti", 0)] = {kind = "item", label = "Titanium Ingot", count = 4096, present = true},
        [stockLib.key("fluid", "fl:tin")] = {kind = "fluid", label = "Molten Tin", count = 0, present = false},
    }

    fakeComponents["glasses-1"] = fakeGlasses()
    fakeTypes["glasses-1"] = "glasses"

    local scHud = arHud.new(scConfig)
    local settings = configuration.glassesFor(scConfig, "glasses-1")
    settings.enabled = false        -- energy card off, to prove independence
    settings.source = "lsc-sc"      -- pin the glasses to the buffer
    settings.stock.enabled = true
    settings.stock.anchor = "bottom-left"
    settings.stock.rows = 5

    scHud:update(scMonitor, nil, scStock)
    check("hud builds the stock card", scHud.stockPanels["glasses-1"] ~= nil)
    eq("the stock card does not need the energy card", scHud.panels["glasses-1"], nil)

    -- No leak: objects are created once and mutated.
    local glasses = fakeComponents["glasses-1"]
    local objectCount = countObjects(glasses)
    scHud:update(scMonitor, nil, scStock)
    scHud:update(scMonitor, nil, scStock)
    eq("the stock card mutates its objects instead of leaking new ones",
        countObjects(glasses), objectCount)

    -- Content: it shows the watched rows for the buffer the glasses display.
    -- Labels are padded to a fixed width by text.fit (harmless on a glasses text
    -- object), so the trailing space is trimmed before comparing.
    local function trimmed(object) return (object.text or ""):gsub("%s+$", "") end
    local card = scHud.stockPanels["glasses-1"].instance
    eq("the stock card hints its fold key on itself", card.dynamic.collapse.text, "=")
    eq("the stock card names the buffer it follows", trimmed(card.dynamic.buffer), "Main LSC")
    eq("the stock card shows a present item's count", card.rowObjects[1].count.text, "4.1k")
    eq("the stock card labels the row", trimmed(card.rowObjects[1].label), "Titanium Ingot")
    eq("the stock card shows a fluid amount in mB", card.rowObjects[2].count.text, "0 mB")

    -- Follows the source: point the glasses at a buffer with no watchlist and the
    -- card empties, without a rebuild (source is not part of its signature).
    settings.source = "ghost"
    scHud:update(scMonitor, nil, scStock)
    eq("the stock card empties when the view has no watchlist",
        card.rowObjects[1].count.text, "")
    eq("the stock card explains an empty view", card.dynamic.empty.text, "nothing watched here")

    settings.source = "lsc-sc"
    scHud:update(scMonitor, nil, scStock)
    eq("the stock card follows the source back", trimmed(card.rowObjects[1].label), "Titanium Ingot")

    -- Fold toggle. The stock card gained its own hit region for this; clicking the
    -- − folds it to the header, and clicking the folded strip expands it again.
    eq("the stock header − maps to collapse", card:hitTest(card.x + 8, card.y + 5), "stock:collapse")
    check("clicking − folds the stock card",
        scHud:handleSignal(scMonitor, "hud_click", "Tester", card.x + 8, card.y + 5, 0))
    check("the fold is saved to settings", settings.stock.collapsed)
    scHud:update(scMonitor, nil, scStock)
    local foldedStock = scHud.stockPanels["glasses-1"].instance
    check("a folded stock card reports itself collapsed", foldedStock.collapsed)
    check("a folded stock card is shorter than the full one", foldedStock.height < card.height)
    eq("clicking a folded stock card expands it",
        foldedStock:hitTest(foldedStock.x + 40, foldedStock.y + 5), "stock:collapse")
    scHud:handleSignal(scMonitor, "hud_click", "Tester", foldedStock.x + 40, foldedStock.y + 5, 0)
    check("expanding clears the stock collapsed flag", not settings.stock.collapsed)
    scHud:update(scMonitor, nil, scStock)
    card = scHud.stockPanels["glasses-1"].instance

    -- The = key folds it too (scancode 13). This pair of glasses wears only the
    -- stock card, so it also proves the key arrives with no energy/craft card up.
    check("the = key folds the stock card",
        scHud:handleSignal(scMonitor, "hud_keyboard", "Tester", 29, 13))
    check("the = key set the stock collapsed flag", settings.stock.collapsed)
    scHud:update(scMonitor, nil, scStock)
    check("the = key unfolds it again",
        scHud:handleSignal(scMonitor, "hud_keyboard", "Tester", 29, 13))
    check("the = key cleared the stock collapsed flag", not settings.stock.collapsed)
    scHud:update(scMonitor, nil, scStock)
    card = scHud.stockPanels["glasses-1"].instance

    -- Off switch and the missing-monitor case both hide the card, no error.
    settings.stock.enabled = false
    scHud:update(scMonitor, nil, scStock)
    eq("hud drops the stock card when disabled", scHud.stockPanels["glasses-1"], nil)

    settings.stock.enabled = true
    scHud:update(scMonitor, nil, nil)
    eq("hud draws no stock card without a stock monitor", scHud.stockPanels["glasses-1"], nil)

    scHud:update(scMonitor, nil, scStock)  -- rebuild
    scHud:removeAll()
    eq("removeAll clears every stock object from the glasses", countObjects(glasses), 0)

    fakeComponents["glasses-1"] = nil
    fakeTypes["glasses-1"] = nil
end

-- Installer manifest -----------------------------------------------------------
--
-- setup.lua lists every file to download. A module that exists in the repo but
-- is missing from that list installs a broken copy that only fails in-game, at
-- require() time — so the list is checked against what actually loads here.

-- Pull in the renderers too, so they are covered by the manifest check and get
-- a load-time smoke test.
require("ui.app")
require("ui.panel")
require("ui.graph")
require("ui.widgets")

local function fileExists(path)
    local handle = io.open(path, "r")
    if handle then handle:close() return true end
    return false
end

local manifestSource = io.open("setup.lua", "r")
check("setup.lua is readable", manifestSource ~= nil)

if manifestSource then
    local source = manifestSource:read("*a")
    manifestSource:close()

    local manifest = {}
    local block = source:match("local FILES = {(.-)\n}")
    for path in (block or ""):gmatch('"([^"]+)"') do manifest[path] = true end
    check("setup.lua declares a file list", next(manifest) ~= nil)

    -- Every declared file must exist.
    for path in pairs(manifest) do
        check("manifest file exists: " .. path, fileExists(path))
    end

    -- Every module the app loads must be declared.
    for name in pairs(package.loaded) do
        if name:match("^lib%.") or name:match("^core") or name:match("^ui%.")
            or name == "ar" or name:match("^ar%.") or name == "config" then
            local flat = name:gsub("%.", "/") .. ".lua"
            local nested = name:gsub("%.", "/") .. "/init.lua"
            local path = fileExists(flat) and flat or nested
            check("setup.lua ships " .. name, manifest[path] == true,
                "add \"" .. path .. "\" to FILES in setup.lua")
        end
    end
end

-- Result ----------------------------------------------------------------------

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
