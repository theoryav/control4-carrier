-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Carrier Thermostat for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  One zone of a Carrier Infinity / Bryant Evolution system on the thermostat
  proxy: Off / Heat / Cool / Auto / Fan Only (the mode is system-wide, as on
  the wall control), heat and cool setpoints, fan Auto / Low / Medium / High,
  holds (until the next schedule change, for a time, until a time, or
  permanent) and the comfort activities (Home, Away, Sleep, Wake, Manual) in
  Extras. Talks to the cloud through the Carrier Cloud Agent, found
  automatically.

  Like the wall control, a setpoint or fan change puts the zone on the Manual
  activity and holds it.
]]

DRIVER_VERSION = "2027.01.01.2"
AGENT_C4Z = "carrier_cloud_agent.c4z"
UPDATE_REPO = "theoryav/control4-carrier"

require("hub_reporter")
require("theory_updater")

local PROXY = 5001
local SETPOINT_DELAY = 1500    -- ms; arrow presses are gathered into one change
local EXPECT_SECONDS = 25      -- after a change, older cloud updates do not undo it in the UI

-- setpoint limits (F) of the Infinity / Evolution wall controls
HEAT_MIN_F, HEAT_MAX_F = 40, 90
COOL_MIN_F, COOL_MAX_F = 50, 99
DEFAULT_DEADBAND_F = 2

ALL_MODES = { "Off", "Heat", "Cool", "Auto", "Fan Only" }
MODE_TO_CARRIER = { Off = "off", Heat = "heat", Cool = "cool", Auto = "auto", ["Fan Only"] = "fanonly" }
CARRIER_TO_MODE = { off = "Off", heat = "Heat", cool = "Cool", auto = "Auto", fanonly = "Fan Only" }
FAN_TO_CARRIER = { Auto = "off", Low = "low", Medium = "med", High = "high" }
CARRIER_TO_FAN = { off = "Auto", low = "Low", med = "Medium", high = "High" }
FAN_MODES = "Auto,Low,Medium,High"
ACTIVITY_NAMES = { home = "Home", away = "Away", sleep = "Sleep", wake = "Wake", manual = "Manual", vacation = "Vacation" }
ACTIVITY_ORDER = { "home", "away", "sleep", "wake", "manual" }

HOLDS = { { "1 Hour", 3600 }, { "2 Hours", 7200 }, { "4 Hours", 14400 }, { "8 Hours", 28800 } }
HOLD_MODES = "Off,Next Schedule Change,1 Hour,2 Hours,4 Hours,8 Hours,Hold Until,Permanent"

S = {
  agent = nil, zone = "", items = {}, signedIn = false,
  st = {},                     -- last status from the agent
  mode = "Off", hvacState = "Off", fan = "Auto", fanState = "Off",
  heatF = 68, coolF = 76,
  holdMode = "Off", activity = "",
  expect = {},                 -- field -> { value, untilT }
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------
local function Prop(n) return (Properties and Properties[n]) or "" end

DEBUG_MINUTES = 10
DEBUG_ON = false
local debugTimer = nil

function Dbg(...)
  if not DEBUG_ON then return end
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  print("[Carrier Thermostat] " .. table.concat(t, " "))
  if HubReporter then HubReporter.Log("debug", table.concat(t, " ")) end
end

function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Carrier Thermostat] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
    end)
  elseif was then
    print("[Carrier Thermostat] Debug Mode Off")
  end
end

local shown = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if shown[n] == v then return end
  shown[n] = v
  C4:UpdateProperty(n, v)
end

local vars = {}
local function SetVar(n, v)
  v = tostring(v)
  if vars[n] == v then return end
  vars[n] = v
  C4:SetVariable(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
  Dbg("ERROR:", msg)
end

local lastCommands = {}
function LogCommand(cmd, params)
  local parts = {}
  for k, v in pairs(params or {}) do
    if type(v) ~= "table" then parts[#parts + 1] = tostring(k) .. "=" .. tostring(v) end
  end
  table.sort(parts)
  table.insert(lastCommands, 1, os.date("%H:%M:%S") .. " " .. cmd .. (#parts > 0 and (" {" .. table.concat(parts, ", ") .. "}") or ""))
  while #lastCommands > 10 do table.remove(lastCommands) end
  SetProp("Last Commands Received", table.concat(lastCommands, " | "))
end

local function Notify(cmd, params) C4:SendToProxy(PROXY, cmd, params or {}, "NOTIFY") end
local function Fire(e) C4:FireEvent(e) end

-- an expected value wins over cloud reports for a short while after a change
local function Expect(field, value) S.expect[field] = { value = value, untilT = os.time() + EXPECT_SECONDS } end
local function Expected(field)
  local e = S.expect[field]
  if e and os.time() < e.untilT then return e.value end
  S.expect[field] = nil
  return nil
end

---------------------------------------------------------------------------
-- temperatures: kept in F inside the driver
---------------------------------------------------------------------------
local function CarrierC() return S.st.units == "C" end
function ToF(v)
  local n = tonumber(v)
  if not n then return nil end
  if CarrierC() then return n * 9 / 5 + 32 end
  return n
end
-- value for the Carrier cloud: whole F, or C in half degrees
function FromF(f)
  if CarrierC() then return string.format("%.1f", math.floor((f - 32) * 5 / 9 * 2 + 0.5) / 2) end
  return string.format("%.1f", math.floor(f + 0.5))
end

function Scale()
  local p = Prop("Temperature Scale")
  if p == "Celsius" then return "CELSIUS" end
  if p == "Fahrenheit" then return "FAHRENHEIT" end
  return CarrierC() and "CELSIUS" or "FAHRENHEIT"
end
local function InC() return Scale() == "CELSIUS" end
local function Trim(n)
  if n == math.floor(n) then return string.format("%d", n) end
  return string.format("%.1f", n)
end
-- display value: whole F, or C in half degrees
function Out(f)
  if f == nil then return nil end
  if InC() then return math.floor((f - 32) * 5 / 9 * 2 + 0.5) / 2 end
  return math.floor(f + 0.5)
end
local function OutS(f) return Trim(Out(f)) end
local function Txt(f) return f and (OutS(f) .. (InC() and " C" or " F")) or "-" end
local function FToC(f) return math.floor((f - 32) * 5 / 9 * 2 + 0.5) / 2 end
local function R(x) return x and math.floor(x + 0.5) or nil end

function Deadband()
  local d = tonumber(S.st.deadband)
  if d and d > 0 then return CarrierC() and d * 9 / 5 or d end
  return DEFAULT_DEADBAND_F
end

-- snap to the display resolution and the setpoint limits
local function Snap(f, lo, hi)
  if InC() then f = (math.floor((f - 32) * 5 / 9 * 2 + 0.5) / 2) * 9 / 5 + 32
  else f = math.floor(f + 0.5) end
  if f < lo then f = lo end
  if f > hi then f = hi end
  return f
end

---------------------------------------------------------------------------
-- proxy state
---------------------------------------------------------------------------
function AllowedModes()
  local p = Prop("Available Modes")
  local heat, cool = true, true
  if p == "Heat Only" then cool = false
  elseif p == "Cool Only" then heat = false
  elseif p ~= "Heat and Cool" then
    local odu = tostring(S.st.odu_type or ""):lower():gsub("%s", "")
    local idu = tostring(S.st.idu_type or ""):lower():gsub("%s", "")
    if S.st.have and (odu == "" or odu == "none") and idu ~= "" and idu ~= "fancoil" then cool = false end
  end
  local m = { "Off" }
  if heat then m[#m + 1] = "Heat" end
  if cool then m[#m + 1] = "Cool" end
  if heat and cool then m[#m + 1] = "Auto" end
  m[#m + 1] = "Fan Only"
  return table.concat(m, ",")
end

function SendSetpoints()
  local sc = Scale()
  Notify("HEAT_SETPOINT_CHANGED", { SETPOINT = OutS(S.heatF), SCALE = sc })
  Notify("COOL_SETPOINT_CHANGED", { SETPOINT = OutS(S.coolF), SCALE = sc })
  local single = (S.mode == "Cool") and S.coolF or S.heatF
  Notify("SINGLE_SETPOINT_CHANGED", { SETPOINT = OutS(single), SCALE = sc })
  SetProp("Heat Setpoint", Txt(S.heatF))
  SetProp("Cool Setpoint", Txt(S.coolF))
  SetVar("HEAT_SETPOINT", OutS(S.heatF))
  SetVar("COOL_SETPOINT", OutS(S.coolF))
end

function SendAll()
  S.sentScale = Scale()
  Notify("SCALE_CHANGED", { SCALE = S.sentScale })
  S.sentModes = AllowedModes()
  Notify("ALLOWED_HVAC_MODES_CHANGED", { MODES = S.sentModes })
  Notify("ALLOWED_FAN_MODES_CHANGED", { MODES = FAN_MODES })
  Notify("ALLOWED_HOLD_MODES_CHANGED", { MODES = HOLD_MODES })
  Notify("CONNECTION", { CONNECTED = S.connected and "true" or "false" })
  Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
  Notify("HVAC_STATE_CHANGED", { STATE = S.hvacState })
  Notify("FAN_MODE_CHANGED", { MODE = S.fan })
  Notify("FAN_STATE_CHANGED", { STATE = S.fanState })
  Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
  SendSetpoints()
  if S.tempF then Notify("TEMPERATURE_CHANGED", { TEMPERATURE = OutS(S.tempF), SCALE = S.sentScale }) end
  if S.oatF then Notify("OUTDOOR_TEMPERATURE_CHANGED", { TEMPERATURE = OutS(S.oatF), SCALE = S.sentScale }) end
  if S.rh then Notify("HUMIDITY_CHANGED", { HUMIDITY = tostring(S.rh) }) end
  S.lastExtras = nil
  PushExtras()
end

local function Set(field, notifyCmd, key, value)
  if S[field] == value then return false end
  S[field] = value
  Notify(notifyCmd, { [key] = value })
  return true
end

-- mode and hold shown on the proxy; events fire for changes from anywhere
function ShowMode(mode)
  if Set("mode", "HVAC_MODE_CHANGED", "MODE", mode) and S.st.have and S.modeKnown then Fire("Mode Changed") end
  S.modeKnown = S.st.have
end

function ShowHold(hold)
  local prev = S.holdMode
  if Set("holdMode", "HOLD_MODE_CHANGED", "MODE", hold) and S.st.have and S.holdKnown then
    if prev == "Off" and hold ~= "Off" then Fire("Hold Started") end
    if prev ~= "Off" and hold == "Off" then Fire("Hold Ended") end
  end
  S.holdKnown = S.st.have
end

-- "HH:MM" (24 h) as shown to people
function TimeText(hm)
  local h, m = tostring(hm or ""):match("^(%d+):(%d+)")
  if not h then return tostring(hm or "") end
  h = tonumber(h)
  local ap = h >= 12 and "PM" or "AM"
  local h12 = h % 12
  if h12 == 0 then h12 = 12 end
  return string.format("%d:%s %s", h12, m, ap)
end

-- which hold the zone is in, from Carrier's hold / otmr
function HoldFromStatus(st)
  if st.hold ~= "on" then return "Off" end
  local otmr = st.otmr or ""
  if otmr == "" then return "Permanent" end
  if S.holdChosen and S.holdChosen.otmr == otmr then return S.holdChosen.mode end
  if st.next_time ~= "" and otmr == st.next_time then return "Next Schedule Change" end
  return "Hold Until"
end

function HvacState(st, mode)
  if not S.connected or mode == "Off" then return "Off" end
  local c = st.conditioning or ""
  if c:find("active_heat", 1, true) or c:find("prep_heat", 1, true) then return "Heat" end
  if c:find("active_cool", 1, true) or c:find("prep_cool", 1, true) then return "Cool" end
  if (tonumber(st.blower) or 0) > 0 then return "Fan" end
  if mode == "Fan Only" and st.fan ~= "off" and st.fan ~= "" then return "Fan" end
  return "Idle"
end

-- status from the agent for our zone
function ApplyStatus(p)
  S.lastP = p
  local prev = S.st
  local st = {
    have = p.HAVE == "1", live = p.LIVE == "1", online = p.ONLINE == "1",
    units = (p.UNITS == "C") and "C" or "F", mode = p.MODE, opmode = p.OPMODE,
    rt = p.RT, rh = p.RH, oat = p.OAT, conditioning = p.CONDITIONING,
    hold = p.HOLD, hold_activity = p.HOLD_ACTIVITY, otmr = p.OTMR, activity = p.ACTIVITY,
    htsp = p.HTSP, clsp = p.CLSP, fan = p.FAN, next_time = p.NEXT_TIME or "", next_activity = p.NEXT_ACTIVITY or "",
    deadband = p.DEADBAND, filter = p.FILTER, vacation = p.VACATION, blower = p.BLOWER,
    idu_type = p.IDU_TYPE, odu_type = p.ODU_TYPE, activities = p.ACTIVITIES or "",
    name = p.NAME, system = p.SYSTEM, model = p.MODEL,
    acts = {},
  }
  for k in tostring(st.activities):gmatch("[^,]+") do
    local K = k:upper()
    st.acts[k] = { htsp = p["A_" .. K .. "_HTSP"], clsp = p["A_" .. K .. "_CLSP"], fan = p["A_" .. K .. "_FAN"] }
  end
  S.st = st
  local wasKnown = prev.have == true
  if S.sentScale ~= Scale() or S.sentModes ~= AllowedModes() then SendAll() end

  -- connection
  local connected = (st.have and st.online) and true or false
  if connected ~= S.connected then
    S.connected = connected
    Notify("CONNECTION", { CONNECTED = connected and "true" or "false" })
    if wasKnown or connected then Fire(connected and "Zone Online" or "Zone Offline") end
  end
  SetVar("IS_ONLINE", connected and "1" or "0")

  -- mode (system-wide)
  ShowMode(Expected("mode") or CARRIER_TO_MODE[st.mode or ""] or S.mode)

  -- setpoints of the current activity (unless the user is mid-change)
  local h, c = ToF(st.htsp), ToF(st.clsp)
  if not S.setpointTimer then
    local eh, ec = Expected("heatF"), Expected("coolF")
    local nh, nc = eh or h or S.heatF, ec or c or S.coolF
    if Out(nh) ~= Out(S.heatF) or Out(nc) ~= Out(S.coolF) or S.setpointMode ~= S.mode then
      S.heatF, S.coolF, S.setpointMode = nh, nc, S.mode
      SendSetpoints()
    end
  end

  -- fan
  local fan = Expected("fan") or CARRIER_TO_FAN[st.fan or ""] or S.fan
  Set("fan", "FAN_MODE_CHANGED", "MODE", fan)

  -- activity and hold
  local activity = Expected("activity") or st.activity or ""
  if activity ~= S.activity then
    local was = S.activity
    S.activity = activity
    if wasKnown and was ~= "" then Fire("Activity Changed") end
  end
  ShowHold(Expected("holdMode") or HoldFromStatus(st))

  -- state
  local state = HvacState(st, S.mode)
  local prevState = S.hvacState
  if Set("hvacState", "HVAC_STATE_CHANGED", "STATE", state) and wasKnown then
    if state == "Heat" then Fire("Heating Started")
    elseif state == "Cool" then Fire("Cooling Started")
    elseif (prevState == "Heat" or prevState == "Cool") then Fire("Heating or Cooling Stopped") end
  end
  local fanState = (state == "Heat" or state == "Cool" or state == "Fan") and "On" or "Off"
  Set("fanState", "FAN_STATE_CHANGED", "STATE", fanState)

  -- temperatures and humidity
  local t = ToF(st.rt)
  if t and Out(t) ~= (S.tempF and Out(S.tempF)) then
    S.tempF = t
    Notify("TEMPERATURE_CHANGED", { TEMPERATURE = OutS(t), SCALE = Scale() })
  end
  local o = ToF(st.oat)
  if o and Out(o) ~= (S.oatF and Out(S.oatF)) then
    S.oatF = o
    Notify("OUTDOOR_TEMPERATURE_CHANGED", { TEMPERATURE = OutS(o), SCALE = Scale() })
  end
  local rh = tonumber(st.rh)
  if rh and rh ~= S.rh then
    S.rh = rh
    Notify("HUMIDITY_CHANGED", { HUMIDITY = tostring(rh) })
  end

  -- filter and vacation
  local filter = tonumber(st.filter)
  local alertAt = tonumber(Prop("Filter Alert %")) or 90
  if wasKnown and filter and alertAt > 0 then
    local pf = tonumber(prev.filter)
    if pf and pf < alertAt and filter >= alertAt then Fire("Filter Needs Changing") end
  end
  if wasKnown and prev.vacation ~= st.vacation then
    if st.vacation == "1" then Fire("Vacation Started") elseif prev.vacation == "1" then Fire("Vacation Ended") end
  end

  -- variables and read-only properties
  local actName = ACTIVITY_NAMES[activity] or activity
  SetVar("ZONE_TEMP", t and OutS(t) or "0")
  SetVar("ZONE_HUMIDITY", rh or 0)
  SetVar("OUTDOOR_TEMP", o and OutS(o) or "0")
  SetVar("HVAC_MODE", S.mode)
  SetVar("HVAC_STATE", state)
  SetVar("FAN_MODE", S.fan)
  SetVar("ACTIVITY", actName)
  SetVar("HOLD", S.holdMode)
  SetVar("HOLD_UNTIL", (st.hold == "on" and st.otmr ~= "") and st.otmr or "")
  SetVar("FILTER_USED", filter or 0)
  SetVar("VACATION", st.vacation == "1" and "1" or "0")
  SetProp("Zone", (st.system or "") .. " / " .. (st.name or ""))
  SetProp("Current State", state .. (connected and "" or " (system offline)"))
  SetProp("Temperature", Txt(t))
  SetProp("Humidity", rh and (rh .. "%") or "-")
  SetProp("Outdoor Temperature", Txt(o))
  SetProp("Activity", actName ~= "" and actName or "-")
  SetProp("Hold", HoldText())
  SetProp("Next Schedule Change", st.next_time ~= "" and (TimeText(st.next_time) .. " (" .. (ACTIVITY_NAMES[st.next_activity] or st.next_activity) .. ")") or "-")
  SetProp("Filter Used", filter and (filter .. "%") or "-")
  SetProp("Live Updates", st.live and "Connected" or "Down (see the Carrier Cloud Agent)")
  SetProp("Status", connected and "Connected" or (st.have and "System offline in the Carrier cloud" or "Waiting for the zone"))
  PushExtras()
end

function HoldText()
  local st = S.st
  if S.holdMode == "Off" then return "Following schedule" end
  local act = ACTIVITY_NAMES[st.hold_activity or ""] or ACTIVITY_NAMES[S.activity] or "Manual"
  if S.holdMode == "Permanent" or (st.otmr or "") == "" then return act .. ", permanent" end
  return act .. " until " .. TimeText(st.otmr)
end

---------------------------------------------------------------------------
-- commands to the agent
---------------------------------------------------------------------------
function Send(action, params)
  if not S.agent then SetError("Carrier Cloud Agent not found"); Fire("Command Failed"); return false end
  if S.zone == "" then SetError("Choose a zone in the Zone property"); Fire("Command Failed"); return false end
  local p = { DEVICE = tostring(C4:GetDeviceID()), ZONE = S.zone, ACTION = action }
  for k, v in pairs(params or {}) do p[k] = tostring(v) end
  Dbg("Command", action)
  C4:SendToDevice(S.agent, "CA_COMMAND", p, true)
  return true
end

-- the hold end ("HH:MM", "" = permanent) for a setpoint/fan/activity change
function ChangeUntil()
  local st = S.st
  -- already holding: keep that hold's end
  if st.hold == "on" then return st.otmr or "" end
  if Prop("Changes Hold Until") == "Permanent" then return "" end
  return st.next_time or ""
end

-- quarter-hour "HH:MM" at or after a time
function QuarterHM(t)
  t = math.ceil(t / 900) * 900
  return os.date("%H:%M", t)
end

function SetMode(mode)
  local carrier = MODE_TO_CARRIER[mode or ""]
  if not carrier then
    if mode == "Fan" then carrier, mode = "fanonly", "Fan Only" else Notify("HVAC_MODE_CHANGED", { MODE = S.mode }); return end
  end
  local allowed = "," .. AllowedModes() .. ","
  if not allowed:find("," .. mode .. ",", 1, true) then
    SetError(mode .. " is not available on this system (Available Modes)")
    Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
    return
  end
  Expect("mode", mode)
  ShowMode(mode)
  SendSetpoints()
  Send("SET_MODE", { VALUE = carrier })
end

-- send the shown setpoints as a Manual hold (after the arrows stop)
function QueueSetpoints()
  if S.setpointTimer then S.setpointTimer:Cancel() end
  S.setpointTimer = C4:SetTimer(SETPOINT_DELAY, function()
    S.setpointTimer = nil
    SendManual(nil)
  end)
end

function SendManual(fanName)
  local fan = FAN_TO_CARRIER[fanName or S.fan] or "off"
  Expect("heatF", S.heatF); Expect("coolF", S.coolF); Expect("fan", fanName or S.fan)
  Expect("activity", "manual")
  local untilT = ChangeUntil()
  local hm = untilT == "" and "Permanent" or (untilT == S.st.next_time and "Next Schedule Change" or "Hold Until")
  if S.st.hold == "on" then hm = S.holdMode ~= "Off" and S.holdMode or hm end
  S.holdChosen = { mode = hm, otmr = untilT }
  Expect("holdMode", hm)
  ShowHold(hm)
  Send("SET_SETPOINTS", { HTSP = FromF(S.heatF), CLSP = FromF(S.coolF), FAN = fan, UNTIL = untilT })
end

-- which = "heat" / "cool"; keeps the heat-cool deadband by moving the other one
function SetSetpoint(which, f)
  local db = Deadband()
  if which == "heat" then
    S.heatF = Snap(f, HEAT_MIN_F, HEAT_MAX_F)
    if S.coolF < S.heatF + db then S.coolF = Snap(S.heatF + db + (InC() and 0.4 or 0), COOL_MIN_F, COOL_MAX_F) end
    if S.coolF < S.heatF + db then S.heatF = Snap(S.coolF - db - (InC() and 0.4 or 0), HEAT_MIN_F, HEAT_MAX_F) end
  else
    S.coolF = Snap(f, COOL_MIN_F, COOL_MAX_F)
    if S.heatF > S.coolF - db then S.heatF = Snap(S.coolF - db - (InC() and 0.4 or 0), HEAT_MIN_F, HEAT_MAX_F) end
    if S.heatF > S.coolF - db then S.coolF = Snap(S.heatF + db + (InC() and 0.4 or 0), COOL_MIN_F, COOL_MAX_F) end
  end
  SendSetpoints()
  QueueSetpoints()
end

function SetFan(name)
  if name == "On" then name = "Low" end
  if not FAN_TO_CARRIER[name or ""] then Notify("FAN_MODE_CHANGED", { MODE = S.fan }); return end
  if S.activity == "vacation" then
    SetError("Fan speed can't be changed during vacation")
    Notify("FAN_MODE_CHANGED", { MODE = S.fan })
    return
  end
  Set("fan", "FAN_MODE_CHANGED", "MODE", name)
  if S.setpointTimer then S.setpointTimer:Cancel(); S.setpointTimer = nil end
  SendManual(name)
end

-- hold the current (or a chosen) activity
function HoldActivity(act, untilT, holdName)
  if not (S.st.acts or {})[act] then
    SetError((ACTIVITY_NAMES[act] or tostring(act)) .. " is not set up for this zone")
    Fire("Command Failed")
    PushExtras()
    return false
  end
  S.holdChosen = { mode = holdName, otmr = untilT }
  Expect("activity", act)
  Expect("holdMode", holdName)
  ShowHold(holdName)
  S.activity = act
  local a = S.st.acts[act]
  local h, c = ToF(a.htsp), ToF(a.clsp)
  if h and c then
    S.heatF, S.coolF = h, c
    Expect("heatF", h); Expect("coolF", c)
    SendSetpoints()
  end
  if CARRIER_TO_FAN[a.fan or ""] then
    Expect("fan", CARRIER_TO_FAN[a.fan]); Set("fan", "FAN_MODE_CHANGED", "MODE", CARRIER_TO_FAN[a.fan])
  end
  Send("HOLD", { ACTIVITY = act, UNTIL = untilT })
  PushExtras()
  return true
end

function SetActivity(act, hold)
  act = tostring(act or ""):lower()
  for k, v in pairs(ACTIVITY_NAMES) do if v:lower() == act then act = k end end
  local untilT, label
  if hold == "Permanent" then untilT = ""
  elseif hold == "Next Schedule Change" then untilT = S.st.next_time or ""
  else
    -- from Extras: like a setpoint change (keeps a running hold's end)
    untilT = ChangeUntil()
    if S.st.hold == "on" and S.holdMode ~= "Off" then label = S.holdMode end
  end
  label = label or (untilT == "" and "Permanent" or (untilT == S.st.next_time and "Next Schedule Change" or "Hold Until"))
  HoldActivity(act, untilT, label)
end

function Resume()
  S.holdChosen = nil
  Expect("holdMode", "Off")
  ShowHold("Off")
  S.expect.activity, S.expect.heatF, S.expect.coolF, S.expect.fan = nil, nil, nil, nil
  Send("RESUME")
  PushExtras()
end

-- "Hold Until" end time: the proxy's parameter isn't documented, so accept the
-- common shapes (epoch s/ms, "YYYY-MM-DD HH:MM", "HH:MM") and record what came in
function ParseUntil(t)
  local raw = {}
  for k, v in pairs(t or {}) do raw[#raw + 1] = tostring(k) .. "=" .. tostring(v) end
  table.sort(raw)
  SetProp("Last Hold Params", table.concat(raw, ", "))
  for k, v in pairs(t or {}) do
    if k ~= "MODE" then
      local sv = tostring(v)
      local n = tonumber(sv)
      if n and n > 1e12 then return math.floor(n / 1000) end
      if n and n > 1e9 then return math.floor(n) end
      local Y, M, D, h, mi = sv:match("(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d?):(%d%d)")
      if Y then return os.time({ year = Y, month = M, day = D, hour = h, min = mi, sec = 0 }) end
      local h2, m2, ap = sv:match("^(%d%d?):(%d%d)%s*([AaPp]?)")
      if h2 then
        h2 = tonumber(h2)
        if ap ~= "" then
          ap = ap:upper()
          if ap == "A" and h2 == 12 then h2 = 0 elseif ap == "P" and h2 < 12 then h2 = h2 + 12 end
        end
        local d = os.date("*t")
        local tt = os.time({ year = d.year, month = d.month, day = d.day, hour = h2, min = tonumber(m2), sec = 0 })
        if tt <= os.time() then tt = tt + 86400 end
        return tt
      end
    end
  end
  return nil
end

function SetHold(mode, params)
  mode = tostring(mode or "Off")
  if mode == "Off" then Resume(); return end
  local act = S.activity ~= "" and S.activity or "manual"
  if act == "vacation" then
    SetError("The system is in vacation mode")
    Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
    return
  end
  local untilT
  if mode == "Permanent" then untilT = ""
  elseif mode == "Next Schedule Change" then
    untilT = S.st.next_time or ""
    if untilT == "" then mode = "Permanent" end
  elseif mode == "Hold Until" then
    local t = ParseUntil(params)
    if not t or t - os.time() < 60 then
      SetError("Hold time not understood - see Last Hold Params")
      Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
      return
    end
    if t - os.time() > 86400 - 900 then t = os.time() + 86400 - 900 end
    untilT = QuarterHM(t)
  else
    for _, h in ipairs(HOLDS) do if h[1] == mode then untilT = QuarterHM(os.time() + h[2]) end end
    if not untilT then
      SetError("Unknown hold " .. mode)
      Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
      return
    end
  end
  HoldActivity(act, untilT, mode)
end

---------------------------------------------------------------------------
-- Extras: comfort activity list and Resume Schedule
---------------------------------------------------------------------------
function PushExtras()
  local items = {}
  for _, k in ipairs(ACTIVITY_ORDER) do
    if (S.st.acts or {})[k] then
      local a = S.st.acts[k]
      local h, c = ToF(a.htsp), ToF(a.clsp)
      local range = (h and c) and (" (" .. OutS(h) .. "-" .. OutS(c) .. ")") or ""
      items[#items + 1] = '<item text="' .. ACTIVITY_NAMES[k] .. range .. '" value="' .. k .. '"/>'
    end
  end
  local cur = S.activity
  local xml = '<extras_setup><extra><section label="Comfort">'
  if #items > 0 then
    xml = xml .. '<object type="list" id="activity" label="Activity: ' .. (ACTIVITY_NAMES[cur] or "-") .. '" command="CA_EXTRA_ACTIVITY"'
      .. ((cur ~= "" and cur ~= "vacation") and (' value="' .. cur .. '"') or '')
      .. '><list maxselections="1" minselections="1">' .. table.concat(items) .. '</list></object>'
  end
  xml = xml .. '<object type="button" id="resume" label="' .. HoldText() .. '" command="CA_EXTRA_RESUME"><buttontext>'
    .. (S.holdMode == "Off" and "Refresh" or "Resume Schedule") .. '</buttontext></object>'
  xml = xml .. '</section></extra></extras_setup>'
  if xml ~= S.lastExtras then
    S.lastExtras = xml
    Notify("EXTRAS_SETUP_CHANGED", { XML = xml })
  end
end

---------------------------------------------------------------------------
-- agent link
---------------------------------------------------------------------------
function FindAgent()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, AGENT_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then return id end
    end
  end
end

function Hello()
  S.agent = S.agent or FindAgent()
  if not S.agent then
    SetProp("Bridge", "Not found - add the Carrier Cloud Agent")
    SetProp("Status", "Carrier Cloud Agent not found")
    return
  end
  SetProp("Bridge", "Carrier Cloud Agent (device " .. S.agent .. ")")
  C4:SendToDevice(S.agent, "CA_HELLO", { DEVICE = tostring(C4:GetDeviceID()), ZONE = S.zone }, true)
end

function ReceiveList(p)
  if tonumber(p.BRIDGE) then S.agent = tonumber(p.BRIDGE) end
  S.signedIn = p.SIGNED_IN == "1"
  local items, current = {}, nil
  S.items = {}
  for line in tostring(p.ITEMS or ""):gmatch("[^|]+") do
    local key = line:match("%[([^%]]+)%]$")
    local name = line:gsub("%s*%[[^%]]+%]$", "")
    if key then
      if S.items[name] then name = name .. " (" .. key .. ")" end
      items[#items + 1] = name
      S.items[name] = key
      if key == S.zone then current = name end
    end
  end
  if #items == 0 then
    C4:UpdatePropertyList("Zone Selection", "(none found)", "(none found)")
    SetProp("Status", S.signedIn and "No zones on the account" or "Sign in on the Carrier Cloud Agent")
    return
  end
  -- one zone and nothing chosen yet: pick it
  if not current and S.zone == "" and #items == 1 then
    current = items[1]
    S.zone = S.items[current]
    C4:PersistSetValue("Zone", S.zone)
    Hello()
  end
  if not current then items[#items + 1] = "(choose a zone)"; current = "(choose a zone)" end
  C4:UpdatePropertyList("Zone Selection", table.concat(items, ","), current)
  if S.zone == "" then SetProp("Status", "Choose a zone in the Zone Selection property") end
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
local function ParamF(p)
  local c, f = tonumber(p.CELSIUS), tonumber(p.FAHRENHEIT)
  if InC() and c then return c * 9 / 5 + 32 end
  if f then return f end
  if c then return c * 9 / 5 + 32 end
  local sp = tonumber(p.SETPOINT)
  if sp then
    local sc = tostring(p.SCALE or ""):upper()
    if sc == "CELSIUS" or sc == "C" or (sc == "" and InC()) then return sp * 9 / 5 + 32 end
    return sp
  end
end

local PROXY_CMDS = {
  SET_MODE_HVAC = function(p) SetMode(p.MODE) end,
  SET_SETPOINT_HEAT = function(p) local f = ParamF(p); if f then SetSetpoint("heat", f) end end,
  SET_SETPOINT_COOL = function(p) local f = ParamF(p); if f then SetSetpoint("cool", f) end end,
  SET_SETPOINT_SINGLE = function(p)
    local f = ParamF(p)
    if f then SetSetpoint(S.mode == "Cool" and "cool" or "heat", f) end
  end,
  SET_MODE_FAN = function(p) SetFan(p.MODE) end,
  SET_MODE_HOLD = function(p) SetHold(p.MODE, p) end,
  SET_SCALE = function(p)
    if p.SCALE == "CELSIUS" or p.SCALE == "FAHRENHEIT" then
      local v = p.SCALE == "CELSIUS" and "Celsius" or "Fahrenheit"
      if Properties then Properties["Temperature Scale"] = v end
      C4:UpdateProperty("Temperature Scale", v)
    end
    RefreshScale()
  end,
  GET_STATE = function() SendAll(); Send("REFRESH") end,
  CA_EXTRA_RESUME = function() if S.holdMode == "Off" then Send("REFRESH") else Resume() end end,
}
PROXY_CMDS.INC_SETPOINT_HEAT = function() SetSetpoint("heat", S.heatF + (InC() and 0.9 or 1)) end
PROXY_CMDS.DEC_SETPOINT_HEAT = function() SetSetpoint("heat", S.heatF - (InC() and 0.9 or 1)) end
PROXY_CMDS.INC_SETPOINT_COOL = function() SetSetpoint("cool", S.coolF + (InC() and 0.9 or 1)) end
PROXY_CMDS.DEC_SETPOINT_COOL = function() SetSetpoint("cool", S.coolF - (InC() and 0.9 or 1)) end
-- the list's parameter name isn't documented: take any parameter that names an activity
PROXY_CMDS.CA_EXTRA_ACTIVITY = function(p)
  local function act(v)
    v = tostring(v or ""):lower()
    if ACTIVITY_NAMES[v] and v ~= "vacation" then return v end
    for k, n in pairs(ACTIVITY_NAMES) do if n:lower() == v and k ~= "vacation" then return k end end
  end
  for _, k in ipairs({ "VALUE", "value", "SELECTION", "ITEM", "ID" }) do
    if act(p[k]) then SetActivity(act(p[k])); return end
  end
  for _, v in pairs(p) do
    if act(v) then SetActivity(act(v)); return end
  end
  SetError("Activity not understood - see Last Commands Received")
end

function RefreshScale()
  SendAll()
  if S.lastP then ApplyStatus(S.lastP) end
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
  tParams = tParams or {}
  LogCommand(idBinding .. ":" .. strCommand, tParams)
  if idBinding ~= PROXY then return end
  local fn = PROXY_CMDS[strCommand]
  if fn then
    local ok, err = pcall(fn, tParams)
    if not ok then SetError(strCommand .. ": " .. tostring(err)) end
  end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  if idBinding == PROXY and bIsBound then SendAll() end
end

local USER_CMDS = {
  ["Set HVAC Mode"] = function(p) SetMode(p["Mode"]) end,
  ["Set Heat Setpoint"] = function(p) local f = tonumber(p["Temperature F"]); if f then SetSetpoint("heat", f) end end,
  ["Set Cool Setpoint"] = function(p) local f = tonumber(p["Temperature F"]); if f then SetSetpoint("cool", f) end end,
  ["Set Fan Mode"] = function(p) SetFan(p["Fan"]) end,
  ["Set Activity"] = function(p) SetActivity(p["Activity"], p["Hold"]) end,
  ["Set Hold"] = function(p) SetHold(p["Hold"], {}) end,
  ["Resume Schedule"] = function() Resume() end,
  ["Refresh Status"] = function() Send("REFRESH") end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "CA_STATUS" then
    if tParams.KEY == S.zone then ApplyStatus(tParams) end
    return
  elseif strCommand == "CA_ZONE_LIST" then
    ReceiveList(tParams); return
  elseif strCommand == "CA_ERROR" then
    SetError(tParams.MESSAGE); Fire("Command Failed")
    -- the cloud did not take it: show what Carrier really reports again
    S.expect, S.holdChosen = {}, nil
    if S.lastP then ApplyStatus(S.lastP) end
    return
  end
  LogCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "Refresh" then S.agent = nil; Hello(); Send("REFRESH")
    elseif a == "Resume" then Resume() end
    return
  end
  local fn = USER_CMDS[strCommand]
  if fn then
    local ok, err = pcall(fn, tParams)
    if not ok then SetError(strCommand .. ": " .. tostring(err)) end
  end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Zone Selection" then
    local key = S.items[v]
    if key and key ~= S.zone then
      S.zone = key
      C4:PersistSetValue("Zone", key)
      S.st, S.connected, S.lastP, S.expect = {}, nil, nil, {}
      Hello()
    end
  elseif strProperty == "Temperature Scale" then
    RefreshScale()
  elseif strProperty == "Available Modes" then
    SendAll()
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  local vlist = {
    { "ZONE_TEMP", "0", "NUMBER" }, { "ZONE_HUMIDITY", "0", "NUMBER" }, { "OUTDOOR_TEMP", "0", "NUMBER" },
    { "HEAT_SETPOINT", "0", "NUMBER" }, { "COOL_SETPOINT", "0", "NUMBER" },
    { "HVAC_MODE", "Off", "STRING" }, { "HVAC_STATE", "Off", "STRING" }, { "FAN_MODE", "Auto", "STRING" },
    { "ACTIVITY", "", "STRING" }, { "HOLD", "Off", "STRING" }, { "HOLD_UNTIL", "", "STRING" },
    { "FILTER_USED", "0", "NUMBER" }, { "VACATION", "0", "BOOL" }, { "IS_ONLINE", "0", "BOOL" },
  }
  for _, v in ipairs(vlist) do C4:AddVariable(v[1], v[2], v[3], true, false) end
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  shown["Debug Mode"] = nil
  local z = C4:PersistGetValue("Zone")
  if type(z) == "string" then S.zone = z end
  S.connected = false
  SetProp("Status", "Looking for the Carrier Cloud Agent...")
  SetProp("Last Commands Received", "")
  SendAll()
  C4:SetTimer(3000, function() Hello() end)
  C4:SetTimer(10000, function() SendAll() end)
  -- re-announce every 5 minutes (covers agent restarts)
  C4:SetTimer(300000, function() Hello() end, true)
  HubSetup()
end

---------------------------------------------------------------------------
-- Driver Hub reports and GitHub updates
---------------------------------------------------------------------------
function ZoneReport()
  local st = S.st or {}
  local acts = {}
  for _, k in ipairs(ACTIVITY_ORDER) do
    local a = (st.acts or {})[k]
    if a then acts[#acts + 1] = string.format("%s %s/%s fan %s", k, tostring(a.htsp), tostring(a.clsp), tostring(a.fan)) end
  end
  return table.concat({
    "Carrier Thermostat " .. DRIVER_VERSION,
    "Zone: " .. Prop("Zone") .. " (" .. (S.zone ~= "" and "selected" or "none selected") .. "), agent " .. tostring(S.agent or "not found"),
    "Status: " .. Prop("Status") .. ", live updates " .. Prop("Live Updates"),
    "Shown: mode " .. S.mode .. ", state " .. S.hvacState .. ", fan " .. S.fan .. "/" .. S.fanState
      .. ", heat " .. OutS(S.heatF) .. " cool " .. OutS(S.coolF) .. " " .. Scale() .. ", hold " .. S.holdMode,
    "Carrier: units " .. tostring(st.units) .. ", mode " .. tostring(st.mode) .. " (" .. tostring(st.opmode) .. "), rt " .. tostring(st.rt)
      .. ", rh " .. tostring(st.rh) .. ", conditioning " .. tostring(st.conditioning) .. ", activity " .. tostring(st.activity)
      .. ", hold " .. tostring(st.hold) .. " " .. tostring(st.otmr) .. ", next " .. tostring(st.next_time) .. " " .. tostring(st.next_activity),
    "Equipment: indoor " .. tostring(st.idu_type) .. ", outdoor " .. tostring(st.odu_type) .. ", modes offered " .. AllowedModes(),
    "Activities: " .. table.concat(acts, "; "),
    "Last error: " .. Prop("Last Error"),
    "Last commands: " .. Prop("Last Commands Received"),
    "Last hold params: " .. Prop("Last Hold Params"),
  }, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Carrier Thermostat",
    version = DRIVER_VERSION,
    actions = {
      { id = "zone_report", label = "Zone Report", readonly = true,
        description = "What the zone shows in Control4 next to what Carrier reports, plus the last commands",
        run = function() return ZoneReport() end },
    },
    state = function()
      return { zone = Prop("Zone"), connected = S.connected == true, mode = S.mode, state = S.hvacState,
        heat = OutS(S.heatF), cool = OutS(S.coolF), fan = S.fan, hold = S.holdMode, activity = S.activity }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.agent then
    C4:SendToDevice(S.agent, "CA_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true)
  end
end
