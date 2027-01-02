-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Simulated controller: Carrier Cloud Agent + two Carrier Thermostat zones, with a fake Carrier
-- GraphQL cloud and realtime WebSocket.
-- Run: lua5.1 test_harness.lua agent thermostat
local cjson = require("cjson")
local AGENT_DIR, ZONE_DIR = arg[1], arg[2]

local clock = 0
local timers = {}
local queue = {}
local function defer(fn) queue[#queue + 1] = fn end
-- Sunday 2026-11-29 10:07 local time
local fakeTime = os.time({ year = 2026, month = 11, day = 29, hour = 10, min = 7, sec = 0 })
os.time = (function(orig)
  return function(t) if t then return orig(t) end return fakeTime + math.floor(clock / 1000) end
end)(os.time)
os.date = (function(orig)
  return function(fmt, t) return orig(fmt, t or os.time()) end
end)(os.date)

-- ---------------- fake cloud
local function periods()
  return {
    { id = "1", activity = "wake", time = "06:00", enabled = "on" },
    { id = "2", activity = "away", time = "08:00", enabled = "on" },
    { id = "3", activity = "home", time = "17:00", enabled = "on" },
    { id = "4", activity = "sleep", time = "22:00", enabled = "on" },
    { id = "5", activity = "home", time = "00:00", enabled = "off" },
  }
end
local function program()
  local days = {}
  for d = 0, 6 do days[#days + 1] = { id = tostring(d), etag = "e", zoneId = "1", period = periods() } end
  return { id = "p", etag = "e", day = days }
end
local function activities(zone)
  return {
    { id = zone .. "h", zoneId = zone, type = "home", fan = "off", htsp = "68.0", clsp = "76.0" },
    { id = zone .. "a", zoneId = zone, type = "away", fan = "off", htsp = "62.0", clsp = "82.0" },
    { id = zone .. "s", zoneId = zone, type = "sleep", fan = "low", htsp = "64.0", clsp = "78.0" },
    { id = zone .. "w", zoneId = zone, type = "wake", fan = "off", htsp = "70.0", clsp = "75.0" },
    { id = zone .. "m", zoneId = zone, type = "manual", fan = "med", htsp = "71.0", clsp = "77.0" },
  }
end

local cloud = {
  logins = 0, refreshes = 0, calls = {}, mutations = {}, token = nil, refresh = nil, down = false,
  system = {
    profile = { serial = "SER123", name = "My Home", firmware = "4.17", model = "SYSTXCCITC01-B", brand = "Carrier",
      idutype = "furnace", idusource = "gas", odutype = "varcaphp" },
    status = {
      localTime = "2026-11-29T10:07:00-05:00", isDisconnected = false, cfgem = "F", mode = "gasheat", vacatrunning = "off",
      oat = "41", filtrlvl = "35", humlvl = "0", humid = "off",
      idu = { type = "furnace", opstat = "on", blwrpm = "650" }, odu = { type = "varcaphp", opstat = "off" },
      zones = {
        { id = "1", rt = "67.0", rh = "38", fan = "off", htsp = "62.0", clsp = "82.0", hold = "off", enabled = "on",
          currentActivity = "away", zoneconditioning = "active_heat" },
        { id = "2", rt = "70.0", rh = "40", fan = "off", htsp = "62.0", clsp = "82.0", hold = "off", enabled = "on",
          currentActivity = "away", zoneconditioning = "idle" },
        { id = "3", rt = "0", rh = "0", fan = "off", htsp = "0", clsp = "0", hold = "off", enabled = "off",
          currentActivity = "home", zoneconditioning = "idle" },
      },
    },
    config = {
      etag = "x", mode = "heat", cfgem = "F", cfgdead = "2", heatsource = "system", vacmint = "60", vacmaxt = "85", vacfan = "off",
      zones = {
        { id = "1", name = "Main Floor", enabled = "on", hold = "off", holdActivity = cjson.null, otmr = cjson.null, program = program(), activities = activities("1") },
        { id = "2", name = "Upstairs", enabled = "on", hold = "off", holdActivity = cjson.null, otmr = cjson.null, program = program(), activities = activities("2") },
        { id = "3", name = "Zone 3", enabled = "off", hold = "off", program = program(), activities = activities("3") },
      },
    },
  },
}

cloud.accounts = {
  ["home@example.com"] = { pw = "Furn&ce1", systems = function() return { cloud.system } end },
  ["shop@example.com"] = { pw = "Furn&ce1", systems = function()
    return { { profile = { serial = "SHOP1", name = "Shop", odutype = "none", idutype = "furnace" },
      status = { cfgem = "F", mode = "gasheat", isDisconnected = false, oat = "20",
        zones = { { id = "1", rt = "58.0", rh = "30", fan = "off", htsp = "55.0", clsp = "85.0", hold = "off", enabled = "on", currentActivity = "away", zoneconditioning = "idle" } } },
      config = { mode = "heat", cfgem = "F", zones = { { id = "1", name = "Shop Floor", enabled = "on", hold = "off", program = program(), activities = activities("1") } } } } }
  end },
  ["cabin@example.com"] = { pw = "Lake#2", systems = function()
    return { { profile = { serial = "CAB9", name = "Cabin", odutype = "none", idutype = "furnace" },
      status = { cfgem = "F", mode = "gasheat", isDisconnected = false, oat = "20",
        zones = { { id = "1", rt = "55.0", rh = "30", fan = "off", htsp = "55.0", clsp = "85.0", hold = "off", enabled = "on", currentActivity = "away", zoneconditioning = "idle" } } },
      config = { mode = "heat", cfgem = "F", zones = { { id = "1", name = "Cabin Main", enabled = "on", hold = "off", program = program(), activities = activities("1") } } } } }
  end },
}

local ws = { env = nil, stage = "closed", sent = {} }

local function bxor(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end
-- server text frame(s); split = number of fragments
local function serverFrames(data, frags)
  frags = frags or 1
  local out = {}
  local size = math.ceil(#data / frags)
  for i = 1, frags do
    local part = data:sub((i - 1) * size + 1, i * size)
    local fin = (i == frags) and 0x80 or 0
    local op = (i == 1) and 1 or 0
    local len = #part
    local hdr
    if len < 126 then hdr = string.char(fin + op, len)
    elseif len < 65536 then hdr = string.char(fin + op, 126, math.floor(len / 256), len % 256)
    else
      local b, n = {}, len
      for k = 8, 1, -1 do b[k] = n % 256; n = math.floor(n / 256) end
      hdr = string.char(fin + op, 127, unpack(b))
    end
    out[#out + 1] = hdr .. part
  end
  return table.concat(out)
end
local function unmask(d)
  local frames = {}
  while #d >= 2 do
    local b2 = d:byte(2)
    assert(b2 >= 128, "client frames must be masked")
    local len, pos = b2 % 128, 3
    if len == 126 then len = d:byte(3) * 256 + d:byte(4); pos = 5 end
    local m = { d:byte(pos, pos + 3) }; pos = pos + 4
    local p = d:sub(pos, pos + len - 1)
    local t = {}
    for i = 1, #p do t[i] = string.char(bxor(p:byte(i), m[(i - 1) % 4 + 1])) end
    frames[#frames + 1] = { op = d:byte(1) % 16, data = table.concat(t) }
    d = d:sub(pos + len)
  end
  return frames
end

local function toAgent(bytes, split)
  local env = ws.env
  if split then
    local a, b = math.floor(#bytes / 3), math.floor(2 * #bytes / 3)
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes:sub(1, a)) end)
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes:sub(a + 1, b)) end)
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes:sub(b + 1)) end)
  else
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes) end)
  end
end
local function wsPush(obj, frags, split) toAgent(serverFrames(cjson.encode(obj), frags), split) end

local function findById(list, id) for _, z in ipairs(list) do if z.id == id then return z end end end
local function findAct(zone, t) for _, a in ipairs(zone.activities) do if a.type == t then return a end end end

local function tokenResult(user)
  cloud.tokenUser = user or cloud.tokenUser
  cloud.token = "A" .. (cloud.logins + cloud.refreshes)
  cloud.refresh = "R" .. (cloud.logins + cloud.refreshes)
  return { token_type = "Bearer", expires_in = 3600, access_token = cloud.token, scope = "x", refresh_token = cloud.refresh }
end

local function gql(url, body, headers)
  if cloud.down then return 0, nil end
  local j = cjson.decode(body)
  assert(type(j.query) == "string" and j.query:find(j.operationName, 1, true), "query names its operation")
  local op, input = j.operationName, j.variables and j.variables.input
  cloud.calls[#cloud.calls + 1] = op
  if url == "https://dataservice.infinity.iot.carrier.com/graphql-no-auth" then
    if op == "assistedLogin" then
      local acct = cloud.accounts[input.username]
      if not acct or acct.pw ~= input.password then
        return 200, cjson.encode({ data = { assistedLogin = { success = false, status = "401", errorMessage = "Invalid credentials", data = cjson.null } } })
      end
      cloud.logins = cloud.logins + 1
      return 200, cjson.encode({ data = { assistedLogin = { success = true, status = "200", errorMessage = cjson.null, data = tokenResult(input.username) } } })
    elseif op == "fetchAccessToken" then
      if input.refreshToken ~= cloud.refresh or input.username ~= cloud.tokenUser or cloud.rejectRefresh then
        return 200, cjson.encode({ data = { fetchAccessToken = { success = false, errorMessage = "bad token", data = cjson.null } } })
      end
      cloud.refreshes = cloud.refreshes + 1
      return 200, cjson.encode({ data = { fetchAccessToken = { success = true, data = tokenResult() } } })
    end
    return 400, "{}"
  end
  assert(url == "https://dataservice.infinity.iot.carrier.com/graphql", "url " .. url)
  if headers["Authorization"] ~= "Bearer " .. tostring(cloud.token) or cloud.expireNext then
    cloud.expireNext = nil
    return 401, cjson.encode({ errors = { { message = "Unauthorized" } } })
  end
  if op == "getInfinitySystems" then
    assert(j.variables.userName == cloud.tokenUser, "userName matches the signed-in account")
    return 200, cjson.encode({ data = { infinitySystems = cloud.accounts[cloud.tokenUser].systems() } })
  end
  cloud.mutations[#cloud.mutations + 1] = { op = op, input = input, raw = body }
  if cloud.rejectNext then
    cloud.rejectNext = nil
    return 200, cjson.encode({ data = cjson.null, errors = { { message = "Zone is locked" } } })
  end
  local cfg = cloud.system.config
  if op == "updateInfinityConfig" then
    if input.mode then cfg.mode = input.mode end
  elseif op == "updateInfinityZoneActivity" then
    local a = findAct(findById(cfg.zones, input.zoneId), input.activityType)
    if input.htsp then a.htsp = input.htsp end
    if input.clsp then a.clsp = input.clsp end
    if input.fan then a.fan = input.fan end
  elseif op == "updateInfinityZoneConfig" then
    local z = findById(cfg.zones, input.zoneId)
    z.hold, z.holdActivity, z.otmr = input.hold, input.holdActivity, input.otmr
    local sz = findById(cloud.system.status.zones, input.zoneId)
    sz.hold = input.hold
  else
    return 400, "{}"
  end
  return 200, cjson.encode({ data = { [op] = { etag = "y" } } })
end

-- ---------------- per-driver environment
local function newEnv(name, dir, devId)
  local env = setmetatable({}, { __index = _G })
  env.Properties = {}
  env._vars, env._events, env._proxy, env._persist, env._lists = {}, {}, {}, {}, {}
  local C4 = {}
  env.C4 = C4
  function C4:GetDeviceID() return devId end
  function C4:UpdateProperty(n, v) env.Properties[n] = v end
  function C4:UpdatePropertyList(n, items, cur) env._lists[n] = items; env.Properties[n] = cur end
  function C4:AddVariable(n, v) env._vars[n] = v end
  function C4:SetVariable(n, v) env._vars[n] = v end
  function C4:FireEvent(e) env._events[#env._events + 1] = e end
  function C4:PersistSetValue(k, v) env._persist[k] = v end
  function C4:PersistGetValue(k) return env._persist[k] end
  function C4:JsonEncode(t) return cjson.encode(t) end
  function C4:JsonDecode(s) return cjson.decode(s) end
  function C4:SendToProxy(b, cmd, p) env._proxy[#env._proxy + 1] = { b = b, c = cmd, p = p } end
  function C4:SetTimer(ms, fn, rep)
    local t = { ms = ms, fn = fn, rep = rep, next = clock + ms, env = env }
    function t:Cancel() t.dead = true end
    timers[#timers + 1] = t
    return t
  end
  function C4:GetDevicesByC4iName(n) return env._find(n) end
  function C4:SendToDevice(dev, cmd, p) local copy = {}; for k, v in pairs(p) do copy[k] = v end; defer(function() env._route(dev, cmd, copy) end) end
  function C4:url()
    local u = {}
    function u:SetOption() end
    function u:OnDone(f) u.cb = f end
    function u:Post(url, b, h)
      defer(function()
        local code, rb = gql(url, b, h)
        if code == 0 then u.cb(u, {}, 7, "Couldn't connect") return end
        u.cb(u, { { code = code, body = rb } }, 0, nil)
      end)
    end
    function u:Get(url)
      -- update manifest: none published in the simulation
      defer(function() env._gets = (env._gets or 0) + 1; u.cb(u, { { code = 404, body = "404: Not Found" } }, 0, nil) end)
    end
    return u
  end
  function C4:CreateNetworkConnection(b, host) ws.host = host end
  function C4:NetPortOptions() end
  function C4:NetConnect(b, p)
    ws.env = env; ws.stage = "tcp"; ws.connects = (ws.connects or 0) + 1
    if cloud.down then return end
    defer(function() env.OnConnectionStatusChanged(b, p, "ONLINE") end)
  end
  function C4:NetDisconnect() ws.stage = "closed" end
  function C4:SendToNetwork(b, p, data)
    if ws.stage == "tcp" then
      assert(ws.host == "realtime.infinity.iot.carrier.com", "host " .. tostring(ws.host))
      ws.path = data:match("^GET (%S+) HTTP/1.1")
      ws.stage = "open"
      local okTok = ws.path == "/?Token=" .. tostring(cloud.token)
      defer(function() env.ReceivedFromNetwork(b, p, okTok and "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n" or "HTTP/1.1 401 Unauthorized\r\n\r\n") end)
      return
    end
    if ws.stage ~= "open" then return end
    for _, f in ipairs(unmask(data)) do
      assert(f.op == 1 or f.op == 10, "text frames expected")
      if f.op == 1 then ws.sent[#ws.sent + 1] = cjson.decode(f.data).action end
    end
  end
  env.print = function(...) end
  function C4:GetDriverFileName() return name == "agent" and "carrier_cloud_agent.c4z" or "carrier_thermostat.c4z" end
  function C4:GetProxyDevicesByName() return {} end
  -- add-ons in the .c4z root load into this driver's environment, like on a controller
  env.require = function(mod)
    if env._loaded and env._loaded[mod] then return end
    env._loaded = env._loaded or {}
    local c = assert(loadfile(dir .. "/" .. mod .. ".lua"))
    setfenv(c, env); c()
    env._loaded[mod] = true
  end
  local chunk = assert(loadfile(dir .. "/driver.lua"))
  setfenv(chunk, env)
  chunk()
  return env
end

local agent = newEnv("agent", AGENT_DIR, 100)
local z1 = newEnv("zone1", ZONE_DIR, 201)
local z2 = newEnv("zone2", ZONE_DIR, 202)
local devs = { [100] = agent, [201] = z1, [202] = z2 }
local function route(dev, cmd, p) local e = devs[dev]; if e then e.ExecuteCommand(cmd, p) end end
agent._route, z1._route, z2._route = route, route, route
agent._find = function(n) if n == "carrier_thermostat.c4z" then return { ["201"] = "Z1", ["202"] = "Z2" } end return {} end
z1._find = function(n) if n == "carrier_cloud_agent.c4z" then return { ["100"] = "Agent" } end return {} end
z2._find = z1._find

local function loadDefaults(env, dir)
  local x = io.open(dir .. "/driver.xml"):read("*a")
  for p in x:gmatch("<property>(.-)</property>") do
    local n = p:match("<name>(.-)</name>")
    env.Properties[n] = p:match("<default>(.-)</default>") or ""
  end
end
loadDefaults(agent, AGENT_DIR); loadDefaults(z1, ZONE_DIR); loadDefaults(z2, ZONE_DIR)

local function pump()
  for _ = 1, 500 do
    if #queue == 0 then return end
    local q = queue; queue = {}
    for _, f in ipairs(q) do f() end
  end
end
local function advance(ms)
  local target = clock + ms
  while true do
    pump()
    local nt
    for _, t in ipairs(timers) do if not t.dead and t.next <= target and (not nt or t.next < nt.next) then nt = t end end
    if not nt then break end
    clock = nt.next
    nt.fn()
    if nt.rep then nt.next = nt.next + nt.ms else nt.dead = true end
  end
  clock = target
  pump()
end

local function last(env, cmd) for i = #env._proxy, 1, -1 do if env._proxy[i].c == cmd and env._proxy[i].b == 5001 then return env._proxy[i].p end end end
local function has(t, v) for _, x in ipairs(t) do if x == v then return true end end end
local function count(t, v) local n = 0; for _, x in ipairs(t) do if x == v then n = n + 1 end end return n end
local function muts(from) local t = {}; for i = from + 1, #cloud.mutations do t[#t + 1] = cloud.mutations[i] end return t end
local pass = 0
local function check(c, m) if not c then error("FAIL: " .. m, 2) end pass = pass + 1; print("ok  " .. m) end
local function setProp(env, n, v) env.Properties[n] = v; env.OnPropertyChanged(n) end

-- ---------------- scenario
agent.OnDriverInit(); z1.OnDriverInit(); z2.OnDriverInit()
agent.OnDriverLateInit(); z1.OnDriverLateInit(); z2.OnDriverLateInit()
advance(4000)
check(agent.Properties["Account Status"]:find("Not signed in") ~= nil, "agent starts signed out")
check(z1.Properties["Status"]:find("Sign in") ~= nil, "zone asks for sign-in: " .. z1.Properties["Status"])
check(last(z1, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Heat,Cool,Auto,Fan Only", "all modes before the system is known")

-- wrong password: refused, event, no retry loop
agent.Properties["Email"] = "home@example.com"
setProp(agent, "Password", "wrong"); advance(2000)
check(agent.Properties["Account Status"]:find("not accepted") ~= nil, "bad password reported: " .. agent.Properties["Account Status"])
check(has(agent._events, "Sign-In Failed"), "Sign-In Failed event")
local nLogin = count(cloud.calls, "assistedLogin")
advance(10 * 60000)
check(count(cloud.calls, "assistedLogin") == nLogin, "rejected password is not retried")

-- good password
setProp(agent, "Password", "Furn&ce1"); advance(2000)
check(agent.Properties["Account Status"] == "Signed in", "signed in: " .. agent.Properties["Account Status"])
check(agent._persist.RefreshToken == cloud.refresh and agent._persist.Password == nil, "refresh token persisted, no password")
check(agent.Properties["Systems Found"] == "My Home (2 zones)", "systems: " .. agent.Properties["Systems Found"])
check(agent.Properties["Live Updates"] == "Connected (1 system)", "live: " .. agent.Properties["Live Updates"])
check(ws.path == "/?Token=" .. cloud.token, "socket opened with the access token")
check(agent._vars.SIGNED_IN == "1", "SIGNED_IN variable")

-- zone list: two zones, nothing auto-picked, disabled zone left out
advance(1000)
check(z1._lists["Zone Selection"] == "Main Floor,Upstairs,(choose a zone)", "zone list: " .. tostring(z1._lists["Zone Selection"]))
check(z1.Properties["Status"]:find("Choose a zone") ~= nil, "asks to choose")
setProp(z1, "Zone Selection", "Main Floor")
setProp(z2, "Zone Selection", "Upstairs")
advance(500)
check(z1._persist.Zone == "SER123:1" and z2._persist.Zone == "SER123:2", "zones chosen and persisted")
check(agent.Properties["Linked Zones"] == "Main Floor (device 201), Upstairs (device 202)", "linked: " .. agent.Properties["Linked Zones"])

-- initial state
check(z1.Properties["Status"] == "Connected" and last(z1, "CONNECTION").CONNECTED == "true", "zone connected")
check(last(z1, "HVAC_MODE_CHANGED").MODE == "Heat", "mode Heat")
check(last(z1, "HVAC_STATE_CHANGED").STATE == "Heat", "state Heat (active_heat)")
check(last(z2, "HVAC_STATE_CHANGED").STATE == "Fan", "upstairs idle but blower running -> Fan")
check(last(z1, "FAN_STATE_CHANGED").STATE == "On", "fan state On")
check(last(z1, "TEMPERATURE_CHANGED").TEMPERATURE == "67" and last(z1, "TEMPERATURE_CHANGED").SCALE == "FAHRENHEIT", "temp 67 F")
check(last(z1, "HUMIDITY_CHANGED").HUMIDITY == "38", "humidity 38")
check(last(z1, "OUTDOOR_TEMPERATURE_CHANGED").TEMPERATURE == "41", "outdoor 41")
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "62" and last(z1, "COOL_SETPOINT_CHANGED").SETPOINT == "82", "away setpoints 62/82")
check(last(z1, "FAN_MODE_CHANGED").MODE == "Auto", "fan Auto (Carrier off)")
check(last(z1, "HOLD_MODE_CHANGED").MODE == "Off", "no hold")
check(z1.Properties["Activity"] == "Away" and z1.Properties["Hold"] == "Following schedule", "activity Away, following schedule")
check(z1.Properties["Next Schedule Change"] == "5:00 PM (Home)", "next change: " .. z1.Properties["Next Schedule Change"])
check(z1._vars.ZONE_TEMP == "67" and z1._vars.HVAC_STATE == "Heat" and z1._vars.ACTIVITY == "Away", "variables")
check(last(z1, "EXTRAS_SETUP_CHANGED").XML:find('value="away"', 1, true) ~= nil, "extras list shows Away")
check(last(z1, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Heat,Cool,Auto,Fan Only", "heat pump system: all modes")

-- keepalive every 55 s
advance(56000)
check(has(ws.sent, "keepalive"), "keepalive sent")

-- live status: wrapped in a payload envelope, fragmented and split across reads
wsPush({ deviceId = "SER123", payload = { messageType = "InfinityStatus", timestamp = "t",
  zones = { { id = "1", rt = "68.5", zoneconditioning = "idle", timestamp = "t" } }, idu = { blwrpm = "0" } } }, 3, true)
advance(200)
check(last(z1, "TEMPERATURE_CHANGED").TEMPERATURE == "69", "live temperature 68.5 -> 69")
check(last(z1, "HVAC_STATE_CHANGED").STATE == "Idle", "live state Idle")
check(has(z1._events, "Heating or Cooling Stopped"), "Heating or Cooling Stopped event")
check(last(z1, "FAN_STATE_CHANGED").STATE == "Off", "fan state Off")
check(agent.Properties["Last Message"]:find("InfinityStatus My Home", 1, true) ~= nil, "last message shown")

-- live config: the away activity changes at the wall
wsPush({ messageType = "InfinityConfig", deviceId = "SER123", id = "msg1",
  zones = { { id = "1", activities = { { type = "away", htsp = "61.0", timestamp = "t", fanSettingId = "9" } } } } })
advance(200)
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "61", "live config activity setpoint 61")
check(last(z2, "HEAT_SETPOINT_CHANGED").SETPOINT == "62", "other zone unchanged")

-- heat setpoint arrows: three presses -> one Manual activity change + hold until next change
local m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { FAHRENHEIT = "62", CELSIUS = "16.5" })
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { FAHRENHEIT = "63" })
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { FAHRENHEIT = "64" })
advance(500)
check(#cloud.mutations == m0, "arrow presses gathered")
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "64", "setpoint shown at once")
advance(1500)
local mm = muts(m0)
check(#mm == 2 and mm[1].op == "updateInfinityZoneActivity" and mm[2].op == "updateInfinityZoneConfig", "two mutations in order")
check(mm[1].input.activityType == "manual" and mm[1].input.htsp == "64.0" and mm[1].input.clsp == "82.0" and mm[1].input.zoneId == "1", "manual activity 64/82")
check(mm[1].input.fan == "off", "fan kept (Auto)")
check(mm[2].input.hold == "on" and mm[2].input.holdActivity == "manual" and mm[2].input.otmr == "17:00", "hold Manual until 17:00")
check(has(ws.sent, "reconcile"), "reconcile asked after the change")
check(last(z1, "HOLD_MODE_CHANGED").MODE == "Next Schedule Change", "hold mode Next Schedule Change")
advance(9000)   -- agent reloads after the change
check(z1.Properties["Activity"] == "Manual" and z1.Properties["Hold"] == "Manual until 5:00 PM", "hold text: " .. z1.Properties["Hold"])
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "64", "setpoint stays after reload")
check(has(z1._events, "Hold Started") and has(z1._events, "Activity Changed"), "Hold Started and Activity Changed events")

-- Auto mode and the deadband
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Auto" }); advance(500)
mm = muts(m0)
check(#mm == 1 and mm[1].op == "updateInfinityConfig" and mm[1].input.mode == "auto" and mm[1].input.serial == "SER123", "mode auto sent")
check(last(z1, "HVAC_MODE_CHANGED").MODE == "Auto", "mode Auto shown")
advance(10000)
check(last(z2, "HVAC_MODE_CHANGED").MODE == "Auto", "system-wide mode reaches the other zone")
check(has(z1._events, "Mode Changed") and has(z2._events, "Mode Changed"), "Mode Changed events on both zones")
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_SETPOINT_COOL", { FAHRENHEIT = "65" }); advance(2000)
mm = muts(m0)
check(mm[1].input.clsp == "65.0" and mm[1].input.htsp == "63.0", "cool 65 pushes heat to 63 (2 F deadband): " .. mm[1].input.htsp)
check(mm[2].input.otmr == "17:00", "existing hold end kept")
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { FAHRENHEIT = "95" }); advance(2000)
mm = muts(m0)
check(mm[1].input.htsp == "90.0" and mm[1].input.clsp == "92.0", "heat capped at 90, cool 92")

-- fan
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_FAN", { MODE = "High" }); advance(500)
mm = muts(m0)
check(#mm == 2 and mm[1].input.fan == "high" and mm[1].input.activityType == "manual", "fan High as Manual")
check(last(z1, "FAN_MODE_CHANGED").MODE == "High", "fan shown High")
advance(10000)
check(last(z1, "FAN_MODE_CHANGED").MODE == "High", "fan stays High after reload")

-- resume schedule: nulls sent
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Off" }); advance(500)
mm = muts(m0)
check(#mm == 1 and mm[1].input.hold == "off" and mm[1].raw:find('"holdActivity":null', 1, true) and mm[1].raw:find('"otmr":null', 1, true), "resume sends hold off with nulls")
advance(10000)
check(last(z1, "HOLD_MODE_CHANGED").MODE == "Off" and z1.Properties["Hold"] == "Following schedule", "back on schedule")
check(has(z1._events, "Hold Ended"), "Hold Ended event")

-- holds
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "2 Hours" }); advance(500)
mm = muts(m0)
local expect = os.date("%H:%M", math.ceil((os.time() + 7200) / 900) * 900)
check(mm[1].input.holdActivity == "away" and mm[1].input.otmr == expect, "2 hours holds Away until " .. expect .. " got " .. tostring(mm[1].input.otmr))
advance(10000)
check(last(z1, "HOLD_MODE_CHANGED").MODE == "2 Hours", "hold label kept after reload")
check(has(z1._events, "Hold Started"), "Hold Started event")
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Permanent" }); advance(500)
mm = muts(m0)
check(mm[1].raw:find('"otmr":null', 1, true) and mm[1].input.hold == "on", "permanent hold sends otmr null")
advance(10000)
check(last(z1, "HOLD_MODE_CHANGED").MODE == "Permanent" and z1.Properties["Hold"] == "Away, permanent", "permanent: " .. z1.Properties["Hold"])
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Hold Until", TIME = "3:30 PM" }); advance(500)
mm = muts(m0)
check(mm[1].input.otmr == "15:30", "hold until 3:30 PM -> 15:30: " .. tostring(mm[1].input.otmr))
check(z1.Properties["Last Hold Params"]:find("TIME=3:30 PM", 1, true) ~= nil, "hold params recorded")
advance(10000)
check(last(z1, "HOLD_MODE_CHANGED").MODE == "Hold Until", "hold until shown")

-- activity from Extras: Home until next change
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "CA_EXTRA_ACTIVITY", { value = "home" }); advance(500)
mm = muts(m0)
check(mm[1].input.holdActivity == "home", "extras activity Home")
check(mm[1].input.otmr == "15:30", "already on hold: keeps hold end? got " .. tostring(mm[1].input.otmr))
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "68" and last(z1, "COOL_SETPOINT_CHANGED").SETPOINT == "76", "home setpoints shown")
advance(10000)
check(z1.Properties["Activity"] == "Home", "activity Home")
z1.ReceivedFromProxy(5001, "CA_EXTRA_RESUME", {}); advance(10000)
check(z1.Properties["Hold"] == "Following schedule", "resume from extras")
-- programming command, permanent
m0 = #cloud.mutations
z1.ExecuteCommand("Set Activity", { Activity = "Sleep", Hold = "Permanent" }); advance(500)
mm = muts(m0)
check(mm[1].input.holdActivity == "sleep" and mm[1].raw:find('"otmr":null', 1, true), "Set Activity Sleep permanent")
check(last(z1, "FAN_MODE_CHANGED").MODE == "Low", "sleep fan Low shown")
advance(10000)
z1.ExecuteCommand("Resume Schedule", {}); advance(10000)

-- a change Carrier refuses
cloud.rejectNext = true
local ev0 = count(z1._events, "Command Failed")
z1.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Cool" }); advance(500)
check(count(z1._events, "Command Failed") == ev0 + 1, "Command Failed event")
check(z1.Properties["Last Error"]:find("Zone is locked", 1, true) ~= nil, "error text shown")
check(last(z1, "HVAC_MODE_CHANGED").MODE == "Auto", "mode reverts to Auto")

-- access token expires: refresh token used, not the password
nLogin = count(cloud.calls, "assistedLogin")
advance(3600 * 1000 + 20 * 60000)
check(count(cloud.calls, "fetchAccessToken") >= 1 and count(cloud.calls, "assistedLogin") == nLogin, "token renewed with the refresh token")
check(agent._persist.RefreshToken == cloud.refresh, "new refresh token saved")

-- server says unauthorized: renews and retries once
cloud.expireNext = true
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Heat" }); advance(500)
mm = muts(m0)
check(#mm == 1 and mm[1].input.mode == "heat", "retried after 401")

-- socket closed by the cloud: reconnects
local c0 = ws.connects
toAgent(string.char(0x88, 2, 0x03, 0xE8)); advance(200)
check(agent.Properties["Live Updates"]:find("retrying", 1, true) ~= nil, "closed socket retries: " .. agent.Properties["Live Updates"])
check(z1.Properties["Live Updates"]:find("Down", 1, true) ~= nil, "zone shows live updates down")
advance(16000)
check(ws.connects == c0 + 1 and agent.Properties["Live Updates"]:find("Connected", 1, true) ~= nil, "reconnected")

-- system offline
wsPush({ messageType = "InfinityStatus", deviceId = "SER123", isDisconnected = true }); advance(200)
check(last(z1, "CONNECTION").CONNECTED == "false" and has(z1._events, "Zone Offline"), "offline system -> CONNECTION false, Zone Offline")
check(last(z1, "HVAC_STATE_CHANGED").STATE == "Off", "state Off while offline")
wsPush({ messageType = "InfinityStatus", deviceId = "SER123", isDisconnected = false }); advance(200)
check(last(z1, "CONNECTION").CONNECTED == "true" and has(z1._events, "Zone Online"), "back online")

-- filter alert and vacation
wsPush({ messageType = "InfinityStatus", deviceId = "SER123", filtrlvl = "91", vacatrunning = "on" }); advance(200)
check(has(z1._events, "Filter Needs Changing"), "Filter Needs Changing at 91%")
check(has(z1._events, "Vacation Started") and z1.Properties["Activity"] == "Vacation", "vacation started")
check(last(z1, "HEAT_SETPOINT_CHANGED").SETPOINT == "60" and last(z1, "COOL_SETPOINT_CHANGED").SETPOINT == "85", "vacation setpoints")
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_FAN", { MODE = "Low" }); advance(500)
check(#cloud.mutations == m0 and z1.Properties["Last Error"]:find("vacation", 1, true), "fan refused during vacation")
wsPush({ messageType = "InfinityStatus", deviceId = "SER123", vacatrunning = "off" }); advance(200)
check(has(z1._events, "Vacation Ended"), "vacation ended")

-- display scale: Celsius by property
setProp(z1, "Temperature Scale", "Celsius"); advance(200)
check(last(z1, "SCALE_CHANGED").SCALE == "CELSIUS", "scale Celsius")
check(last(z1, "TEMPERATURE_CHANGED").TEMPERATURE == "19.5" and last(z1, "TEMPERATURE_CHANGED").SCALE == "CELSIUS", "67 F (cloud reload) shown as 19.5 C: " .. last(z1, "TEMPERATURE_CHANGED").TEMPERATURE)
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { CELSIUS = "21.5", FAHRENHEIT = "71" }); advance(2000)
mm = muts(m0)
check(mm[1].input.htsp == "71.0", "21.5 C sent to a Fahrenheit system as 71: " .. mm[1].input.htsp)
setProp(z1, "Temperature Scale", "Carrier Setting"); advance(30000)

-- a Celsius Carrier system
cloud.system.status.cfgem = "C"
for _, z in ipairs(cloud.system.status.zones) do z.rt = "21.0" end
for _, z in ipairs(cloud.system.config.zones) do for _, a in ipairs(z.activities) do a.htsp, a.clsp = "20.0", "24.5" end end
cloud.system.config.zones[1].hold, cloud.system.config.zones[1].holdActivity = "off", cjson.null
agent.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(1000)
check(last(z1, "SCALE_CHANGED").SCALE == "CELSIUS" and last(z1, "TEMPERATURE_CHANGED").TEMPERATURE == "21", "Celsius system shown in C")
check(last(z1, "COOL_SETPOINT_CHANGED").SETPOINT == "24.5", "half degree C setpoint")
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_SETPOINT_HEAT", { CELSIUS = "21.5", FAHRENHEIT = "71" }); advance(2000)
mm = muts(m0)
check(mm[1].input.htsp == "21.5" and mm[1].input.clsp == "24.5", "Celsius setpoints sent: " .. mm[1].input.htsp .. "/" .. mm[1].input.clsp)
cloud.system.status.cfgem = "F"
for _, z in ipairs(cloud.system.config.zones) do for _, a in ipairs(z.activities) do a.htsp, a.clsp = "68.0", "76.0" end end
for _, z in ipairs(cloud.system.status.zones) do z.rt = "70.0" end
agent.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(1000)
check(last(z1, "SCALE_CHANGED").SCALE == "FAHRENHEIT", "back to F")

-- furnace without outdoor unit: no Cool/Auto
cloud.system.profile.odutype = "none"
agent.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(1000)
check(last(z1, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Heat,Fan Only", "furnace only: " .. last(z1, "ALLOWED_HVAC_MODES_CHANGED").MODES)
m0 = #cloud.mutations
z1.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Cool" }); advance(500)
check(#cloud.mutations == m0, "Cool refused on a furnace-only system")
setProp(z1, "Available Modes", "Heat and Cool"); advance(200)
check(last(z1, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Heat,Cool,Auto,Fan Only", "Available Modes override")
cloud.system.profile.odutype = "varcaphp"

-- controller restart with the cloud unreachable: refresh token kept, retried, recovers
local persisted = agent._persist
local agent2 = newEnv("agent", AGENT_DIR, 100)
agent2._persist = persisted; agent2._route = route; agent2._find = agent._find
loadDefaults(agent2, AGENT_DIR)
agent2.Properties["Email"] = "home@example.com"; agent2.Properties["Password"] = "Furn&ce1"
devs[100] = agent2
agent.StopSocket()
for _, t in ipairs(timers) do if t.env == agent then t.dead = true end end   -- old agent is gone
cloud.down = true
nLogin = count(cloud.calls, "assistedLogin")
agent2.OnDriverInit(); agent2.OnDriverLateInit(); advance(5000)
check(agent2.Properties["Account Status"]:find("Cannot reach", 1, true) ~= nil, "unreachable cloud reported: " .. agent2.Properties["Account Status"])
check(agent2._persist.RefreshToken ~= "" and agent2._persist.RefreshToken ~= nil, "refresh token kept on network errors")
advance(60000)
cloud.down = false
advance(130000)
check(agent2.Properties["Account Status"] == "Signed in" and count(cloud.calls, "assistedLogin") == nLogin, "recovered with the refresh token")
check(agent2.Properties["Systems Found"] == "My Home (2 zones)" and agent2.Properties["Live Updates"]:find("Connected", 1, true), "systems and live updates back")
advance(310000)
check(agent2.Properties["Linked Zones"]:find("Main Floor", 1, true) ~= nil, "zones re-linked: " .. agent2.Properties["Linked Zones"])

-- refresh token refused: falls back to the password
cloud.rejectRefresh = true
agent2.S.auth.expires = 0
z1.ExecuteCommand("Refresh Status", {}); advance(2000)
check(count(cloud.calls, "assistedLogin") == nLogin + 1 and agent2.Properties["Account Status"] == "Signed in", "password used when the refresh token is refused")
cloud.rejectRefresh = false

-- sign out
agent2.ExecuteCommand("LUA_ACTION", { ACTION = "SignOut" }); advance(1000)
check(agent2.Properties["Account Status"] == "Signed out" and (agent2._persist.RefreshToken or "") == "", "signed out, token cleared")
check(z1._lists["Zone Selection"] == "(none found)", "zone list emptied")
local calls0 = #cloud.calls
advance(10 * 60000)
check(#cloud.calls == calls0, "no sign-in after Sign Out")

-- ================= sign-in after reboot and after credential changes =================
local function bootAgent(props, persist)
  for _, t in ipairs(timers) do if t.env == devs[100] then t.dead = true end end
  if devs[100].S then pcall(devs[100].StopSocket) end
  local a = newEnv("agent", AGENT_DIR, 100)
  a._persist = persist; a._route = route; a._find = agent._find
  loadDefaults(a, AGENT_DIR)
  for k, v in pairs(props) do a.Properties[k] = v end
  devs[100] = a
  a.OnDriverInit(); a.OnDriverLateInit()
  return a
end
local creds = { Email = "home@example.com", Password = "Furn&ce1" }

-- sign in again after the Sign Out above, by the Sign In action
agent2.ExecuteCommand("LUA_ACTION", { ACTION = "SignIn" }); advance(3000)
check(agent2.Properties["Account Status"] == "Signed in", "Sign In action after Sign Out")
local savedPersist = agent2._persist

-- 1. reboot, cloud up, refresh token saved: signs in with no action and no password use
nLogin = count(cloud.calls, "assistedLogin")
local nRefresh = count(cloud.calls, "fetchAccessToken")
local a3 = bootAgent(creds, savedPersist); advance(6000)
check(a3.Properties["Account Status"] == "Signed in", "reboot: signed in by itself")
check(count(cloud.calls, "fetchAccessToken") == nRefresh + 1 and count(cloud.calls, "assistedLogin") == nLogin, "reboot: used the saved refresh token")
check(a3.Properties["Systems Found"] == "My Home (2 zones)" and a3.Properties["Live Updates"]:find("Connected", 1, true), "reboot: systems and live updates")
advance(300000)
check(a3.Properties["Linked Zones"]:find("Main Floor", 1, true) and z1.Properties["Status"] == "Connected", "reboot: zones linked and connected")

-- 2. reboot with the saved token gone (token wiped by an older version): password sign-in by itself
a3._persist.RefreshToken = ""
nLogin = count(cloud.calls, "assistedLogin")
a3 = bootAgent(creds, a3._persist); advance(6000)
check(a3.Properties["Account Status"] == "Signed in" and count(cloud.calls, "assistedLogin") == nLogin + 1, "reboot without a token: password sign-in, no Sign In needed")
check(a3._persist.RefreshToken == cloud.refresh, "reboot without a token: new token saved")

-- 3. reboot with a token the cloud refuses (expired): password fallback
cloud.rejectRefresh = true
nLogin = count(cloud.calls, "assistedLogin")
a3 = bootAgent(creds, a3._persist); advance(6000)
cloud.rejectRefresh = false
check(a3.Properties["Account Status"] == "Signed in" and count(cloud.calls, "assistedLogin") == nLogin + 1, "reboot with a refused token: password fallback")

-- 4. reboot while the cloud is down for 10 minutes: keeps the token and recovers alone
cloud.down = true
nLogin = count(cloud.calls, "assistedLogin")
local keep = a3._persist.RefreshToken
a3 = bootAgent(creds, a3._persist); advance(10 * 60000)
check(a3._persist.RefreshToken == keep, "cloud down at boot: token kept")
cloud.down = false
advance(6 * 60000)
check(a3.Properties["Account Status"] == "Signed in" and count(cloud.calls, "assistedLogin") == nLogin, "cloud back: signed in with the kept token")
check(a3.Properties["Live Updates"]:find("Connected", 1, true) ~= nil, "cloud back: live updates")

-- 5. password changed: old token dropped, fresh password sign-in, no Sign In action
nLogin = count(cloud.calls, "assistedLogin")
local oldToken = a3._persist.RefreshToken
setProp(a3, "Password", "Furn&ce1"); advance(3000)
check(count(cloud.calls, "assistedLogin") == nLogin + 1 and a3.Properties["Account Status"] == "Signed in", "password change: signs in fresh by itself")
check(a3._persist.RefreshToken ~= oldToken and a3._persist.RefreshToken == cloud.refresh, "password change: old token replaced")

-- 6. wrong new password: refused, then fixing it signs in by itself
setProp(a3, "Password", "typo"); advance(3000)
check(a3.Properties["Account Status"]:find("not accepted", 1, true) and a3._vars.SIGNED_IN == "0", "wrong new password reported")
check((a3._persist.RefreshToken or "") == "", "wrong new password: old account token not kept")
setProp(a3, "Password", "Furn&ce1"); advance(3000)
check(a3.Properties["Account Status"] == "Signed in", "fixed password: signed in by itself")

-- 7. email changed to another account while a reload is in flight: old reply ignored, new account loaded
a3.LoadSystems()                                  -- reply still queued for the old account
a3.Properties["Email"] = "cabin@example.com"; a3.Properties["Password"] = "Lake#2"
a3.OnPropertyChanged("Email"); a3.OnPropertyChanged("Password")
nLogin = count(cloud.calls, "assistedLogin")
advance(4000)
check(count(cloud.calls, "assistedLogin") == nLogin + 1, "email + password typed together: one sign-in")
check(a3.Properties["Systems Found"] == "Cabin (1 zones)", "new account's systems only: " .. a3.Properties["Systems Found"])
check(a3._persist.RefreshUser == "cabin@example.com", "token saved for the new account")
check(z1._lists["Zone Selection"]:find("Cabin Main", 1, true) and not z1._lists["Zone Selection"]:find("Upstairs", 1, true), "zone lists show the new account")

-- 8. reboot after the switch: the cabin token is used, not mixed with the old email
nRefresh = count(cloud.calls, "fetchAccessToken")
a3 = bootAgent({ Email = "cabin@example.com", Password = "Lake#2" }, a3._persist); advance(6000)
check(a3.Properties["Account Status"] == "Signed in" and count(cloud.calls, "fetchAccessToken") == nRefresh + 1, "reboot on the new account uses its token")

-- 9. token saved for another email (email edited while the controller was off): password used instead
nLogin = count(cloud.calls, "assistedLogin")
a3 = bootAgent(creds, a3._persist); advance(6000)
check(a3.Properties["Account Status"] == "Signed in" and count(cloud.calls, "assistedLogin") == nLogin + 1, "token of another email ignored at boot")
check(a3.Properties["Systems Found"] == "My Home (2 zones)", "right account after boot")

-- 10. password cleared: stops and asks, no sign-in attempts
local calls1 = #cloud.calls
setProp(a3, "Password", ""); advance(10 * 60000)
check(a3.Properties["Account Status"]:find("Enter the Carrier", 1, true) and #cloud.calls == calls1, "password cleared: asks for it, no sign-in attempts")
setProp(a3, "Password", "Furn&ce1"); advance(3000)
check(a3.Properties["Account Status"] == "Signed in", "password entered again: signed in")

-- 11. only the email changed (same password): signs in to the new account by itself
setProp(a3, "Email", "shop@example.com"); advance(3000)
check(a3.Properties["Account Status"] == "Signed in" and a3.Properties["Systems Found"] == "Shop (1 zones)", "email-only change: new account signed in by itself: " .. a3.Properties["Account Status"])
-- 12. mistyped email, then corrected (nothing else touched): signs in by itself
setProp(a3, "Email", "home@exampel.com"); advance(3000)
check(a3.Properties["Account Status"]:find("not accepted", 1, true) ~= nil, "mistyped email refused")
setProp(a3, "Email", "home@example.com"); advance(3000)
check(a3.Properties["Account Status"] == "Signed in" and a3.Properties["Systems Found"] == "My Home (2 zones)", "corrected email: signed in by itself")

-- ================= add-ons =================
check(z1.Properties["Current Version"] == "2027.01.01.2" and a3.Properties["Current Version"] == "2027.01.01.2", "updater shows Current Version 2027.01.01.2")
check((a3._gets or 0) >= 1 and (z1._gets or 0) >= 1, "updater asked GitHub for releases.json")
check(type(a3.HubReporter) == "table" and a3.HubReporter.cfg.name == "Carrier Cloud Agent", "hub reporter set up on the agent")
local ids = {}
for _, a in ipairs(a3.HubReporter.cfg.actions) do ids[#ids + 1] = a.id end
check(table.concat(ids, ","):find("status_report", 1, true) and table.concat(ids, ","):find("update_check", 1, true), "agent hub actions: " .. table.concat(ids, ","))
local rep = a3.StatusReport()
check(rep:find("My Home", 1, true) and rep:find("Main Floor", 1, true) and not rep:find("Furn&ce1", 1, true) and not rep:find(tostring(cloud.token), 1, true), "status report has systems, no password or token")
local zr = z1.ZoneReport()
check(zr:find("Carrier Thermostat 2027.01.01.2", 1, true) and zr:find("Activities:", 1, true), "zone report")
-- Debug Mode: off by default, turns itself off after 10 minutes
check(z1.Properties["Debug Mode"] == "Off" and a3.Properties["Debug Mode"] == "Off", "Debug Mode off by default")
setProp(z1, "Debug Mode", "On"); setProp(a3, "Debug Mode", "On")
check(z1.DEBUG_ON and a3.DEBUG_ON, "Debug Mode on")
advance(9 * 60000)
check(z1.DEBUG_ON and a3.DEBUG_ON, "still on after 9 minutes")
advance(61000)
check(not z1.DEBUG_ON and not a3.DEBUG_ON and z1.Properties["Debug Mode"] == "Off" and a3.Properties["Debug Mode"] == "Off", "Debug Mode off after 10 minutes")

print(string.format("\n%d checks passed", pass))
