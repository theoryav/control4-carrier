-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Carrier Cloud Agent for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  Signs in to a Carrier Infinity / Bryant Evolution account (the account used
  in the Carrier Home / Bryant Home app), lists the systems and zones on it,
  keeps one live-update WebSocket for all of them and sends changes for the
  "Carrier Thermostat" zone drivers.

  The Carrier cloud API is unofficial (the private GraphQL API of the app) and
  can change without notice.

  The GraphQL query and mutation text is adapted from carrier_api
  (MIT License, Copyright (c) 2021 fuatakgun); see THIRD_PARTY_NOTICES.md.
]]

DRIVER_VERSION = "2027.01.01.2"
ZONE_C4Z = "carrier_thermostat.c4z"
UPDATE_REPO = "theoryav/control4-carrier"

require("hub_reporter")
require("theory_updater")

GRAPHQL_NO_AUTH = "https://dataservice.infinity.iot.carrier.com/graphql-no-auth"
GRAPHQL = "https://dataservice.infinity.iot.carrier.com/graphql"
WS_HOST = "realtime.infinity.iot.carrier.com"

local WS_BINDING = 6001
local WS_PORT = 443
local KEEPALIVE_MS = 55000
local BACKOFF_MIN, BACKOFF_MAX = 15, 300
local POLL_LIVE = 15 * 60         -- s between full reloads while live updates run
local POLL_DOWN = 5 * 60          -- s between full reloads while they don't
local AFTER_COMMAND_MS = 8000     -- full reload this long after a change

S = {
  auth = {},          -- access, refresh, expires, type
  systems = {},       -- serial -> { serial, profile, status, config }
  order = {},         -- serials
  linked = {},        -- zone driver device id -> key "serial:zoneId" ("" = none chosen)
  ws = { state = "Idle", backoff = BACKOFF_MIN },
  retry = { wait = 15 },
  gen = 0,            -- bumped when the account changes; late replies for an older one are ignored
}

NULL = setmetatable({}, { __tostring = function() return "null" end })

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
  print("[Carrier Agent] " .. table.concat(t, " "))
  if HubReporter then HubReporter.Log("debug", table.concat(t, " ")) end
end

-- Debug Mode: Off by default, and turns itself Off after 10 minutes
function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Carrier Agent] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[Carrier Agent] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[Carrier Agent] Debug Mode Off")
  end
end

local lastProps = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if lastProps[n] == v then return end
  lastProps[n] = v
  C4:UpdateProperty(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
  Dbg("ERROR:", msg)
end

function SetStatus(s) SetProp("Account Status", s) end

-- small JSON encoder (the variables need real nulls, which C4:JsonEncode can't write)
local function JStr(s)
  return '"' .. tostring(s):gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\"
    elseif c == "\n" then return "\\n" elseif c == "\r" then return "\\r" elseif c == "\t" then return "\\t" end
    return string.format("\\u%04x", c:byte())
  end) .. '"'
end

function Json(v)
  if v == nil or v == NULL then return "null" end
  local t = type(v)
  if t == "string" then return JStr(v) end
  if t == "number" then
    if v == math.floor(v) then return string.format("%d", v) end
    return tostring(v)
  end
  if t == "boolean" then return v and "true" or "false" end
  if t == "table" then
    if #v > 0 then
      local out = {}
      for i = 1, #v do out[i] = Json(v[i]) end
      return "[" .. table.concat(out, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local out = {}
    for _, k in ipairs(keys) do out[#out + 1] = JStr(k) .. ":" .. Json(v[k]) end
    return "{" .. table.concat(out, ",") .. "}"
  end
  return "null"
end

local function JsonDecode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, t = pcall(C4.JsonDecode, C4, s)
  if ok and type(t) == "table" then return t end
  return nil
end

-- a scalar from the API: Carrier sometimes wraps one as {"_": v}; "none" and null mean nothing
function V(x)
  if type(x) == "table" then
    if x._ ~= nil then return V(x._) end
    local k, only = next(x)
    if k ~= nil and next(x, k) == nil and type(only) ~= "table" then return V(only) end
    return nil
  end
  if type(x) == "string" then
    if x == "none" then return nil end
    return x
  end
  if type(x) == "number" then
    if x == math.floor(x) then return string.format("%d", x) end
    return tostring(x)
  end
  if type(x) == "boolean" then return x and "true" or "false" end
  return nil
end
local function S0(x) return V(x) or "" end

local bxor = (bit and bit.bxor) or function(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function Base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    out[#out + 1] = B64:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
      .. B64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
      .. (b and B64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "=")
      .. (c and B64:sub(n % 64 + 1, n % 64 + 1) or "=")
  end
  return table.concat(out)
end

local function RandomBytes(n)
  local t = {}
  for i = 1, n do t[i] = string.char(math.random(0, 255)) end
  return table.concat(t)
end

local function Clean(s) return (tostring(s or ""):gsub("[|,\r\n%[%]]", " ")) end

-- characters that may not appear in a URL query are escaped
function UrlQuery(s)
  return (tostring(s):gsub("[^%w%-%._~!%$&'%(%)%*%+,;=:@/%?%%]", function(c) return string.format("%%%02X", c:byte()) end))
end

---------------------------------------------------------------------------
-- GraphQL
---------------------------------------------------------------------------
Q = {}
Q.LOGIN = [[
mutation assistedLogin($input: AssistedLoginInput!) {
  assistedLogin(input: $input) {
    success status errorMessage
    data { token_type expires_in access_token scope refresh_token }
  }
}]]
Q.REFRESH = [[
mutation fetchAccessToken($input: FetchAccessTokenInput!) {
  fetchAccessToken(input: $input) {
    success errorMessage
    data { token_type expires_in access_token scope refresh_token }
  }
}]]
Q.SYSTEMS = [[
query getInfinitySystems($userName: String!) {
  infinitySystems(userName: $userName) {
    profile { serial name firmware model brand indoorModel indoorSerial idutype idusource outdoorModel outdoorSerial odutype }
    status {
      localTime localTimeOffset utcTime wcTime isDisconnected cfgem mode vacatrunning oat
      odu { type opstat iducfm lockactive }
      filtrlvl
      idu { type opstat cfm statpress blwrpm lockoutactive }
      vent ventlvl humid humlvl uvlvl
      zones { id rt rh fan htsp clsp hold enabled currentActivity zoneconditioning }
    }
    config {
      etag mode cfgem cfgdead cfgvent cfghumid cfguv cfgfan heatsource vacat vacstart vacend vacmint vacmaxt vacfan
      fueltype gasunit filtertype filterinterval
      zones {
        id name enabled hold holdActivity otmr occEnabled
        program { id etag day { id etag zoneId period { id zoneId dayId activity time enabled } } }
        activities { id zoneId type fan htsp clsp }
      }
      humidityHome { humid humidifier rhtg rclg rclgovercool }
      humidityAway { humid humidifier rhtg rclg rclgovercool }
    }
  }
}]]
Q.CONFIG = [[
mutation updateInfinityConfig($input: InfinityConfigInput!) {
  updateInfinityConfig(input: $input) { etag }
}]]
Q.ZONE_ACTIVITY = [[
mutation updateInfinityZoneActivity($input: InfinityZoneActivityInput!) {
  updateInfinityZoneActivity(input: $input) { etag }
}]]
Q.ZONE_CONFIG = [[
mutation updateInfinityZoneConfig($input: InfinityZoneConfigInput!) {
  updateInfinityZoneConfig(input: $input) { etag }
}]]

-- cb(ok, code, data, errText)
function Gql(url, opName, query, variables, headers, cb)
  Dbg("GraphQL", opName)
  local h = { ["Content-Type"] = "application/json", ["Accept"] = "application/json" }
  for k, v in pairs(headers or {}) do h[k] = v end
  local body = '{"operationName":' .. JStr(opName) .. ',"query":' .. JStr(query) .. ',"variables":' .. Json(variables or {}) .. '}'
  local t = C4:url()
  t:SetOption("timeout", 30)
  t:SetOption("fail_on_error", false)
  t:OnDone(function(_, responses, errCode, errMsg)
    local r = responses and responses[#responses] or {}
    local code = tonumber(r.code) or 0
    if errCode and errCode ~= 0 and code == 0 then
      local okcb, err = pcall(cb, false, 0, nil, "network error: " .. tostring(errMsg))
      if not okcb then SetError("Handler error: " .. tostring(err)) end
      return
    end
    Dbg("GraphQL", opName, code, tostring(r.body or ""):sub(1, 400))
    local j = JsonDecode(r.body)
    local errText = nil
    if j and type(j.errors) == "table" and #j.errors > 0 then
      local parts = {}
      for _, e in ipairs(j.errors) do parts[#parts + 1] = tostring(type(e) == "table" and e.message or e) end
      errText = table.concat(parts, "; ")
    end
    local ok = code >= 200 and code < 300 and j ~= nil and type(j.data) == "table" and errText == nil
    if not ok and not errText then errText = "HTTP " .. code end
    local okcb, err = pcall(cb, ok, code, j and j.data, errText)
    if not okcb then SetError("Handler error: " .. tostring(err)) end
  end)
  t:Post(url, body, h)
end

local function AuthError(code, errText)
  if code == 401 or code == 403 then return true end
  local e = tostring(errText or ""):lower()
  return e:find("unauthori", 1, true) or e:find("not authori", 1, true) or e:find("token", 1, true)
    or e:find("expired", 1, true) or e:find("forbidden", 1, true)
end

---------------------------------------------------------------------------
-- sign-in (password once, then the refresh token)
---------------------------------------------------------------------------
local function AcceptTokens(d)
  S.auth.access = tostring(d.access_token)
  S.auth.type = (d.token_type and d.token_type ~= "") and tostring(d.token_type) or "Bearer"
  S.auth.expires = os.time() + (tonumber(d.expires_in) or 3600)
  if d.refresh_token and type(d.refresh_token) == "string" and d.refresh_token ~= "" then
    S.auth.refresh = d.refresh_token
    C4:PersistSetValue("RefreshToken", d.refresh_token)
    C4:PersistSetValue("RefreshUser", Prop("Email"))
  end
  S.rejected = false
  S.retry.wait = 15
  SetStatus("Signed in")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "1")
end

-- cb(ok, kind) kind = "rejected" (password/token refused) or "network"
function PasswordLogin(cb)
  local gen = S.gen
  Gql(GRAPHQL_NO_AUTH, "assistedLogin", Q.LOGIN, { input = { username = Prop("Email"), password = Prop("Password") } }, nil,
    function(ok, code, data, errText)
      if gen ~= S.gen then cb(false, "stale"); return end
      local r = data and data.assistedLogin
      if ok and type(r) == "table" and r.success == true and type(r.data) == "table" and r.data.access_token then
        AcceptTokens(r.data)
        cb(true)
      elseif type(r) == "table" and r.success == false then
        Dbg("assistedLogin refused:", r.errorMessage, r.status)
        cb(false, "rejected", tostring(V(r.errorMessage) or V(r.status) or "refused"))
      elseif code == 400 or code == 401 or code == 403 then
        cb(false, "rejected", errText)
      else
        cb(false, "network", errText)
      end
    end)
end

function RefreshLogin(cb)
  local gen = S.gen
  Gql(GRAPHQL_NO_AUTH, "fetchAccessToken", Q.REFRESH, { input = { username = Prop("Email"), refreshToken = S.auth.refresh } }, nil,
    function(ok, code, data, errText)
      if gen ~= S.gen then cb(false, "stale"); return end
      local r = data and data.fetchAccessToken
      if ok and type(r) == "table" and r.success == true and type(r.data) == "table" and r.data.access_token then
        AcceptTokens(r.data)
        cb(true)
      elseif (type(r) == "table" and r.success == false) or code == 400 or code == 401 or code == 403 then
        cb(false, "rejected", errText)
      else
        cb(false, "network", errText)
      end
    end)
end

local tokenWaiters = nil

-- cb(ok) once a valid access token is available
function EnsureToken(cb)
  if S.auth.access and (S.auth.expires or 0) > os.time() + 60 then cb(true); return end
  if tokenWaiters then tokenWaiters[#tokenWaiters + 1] = cb; return end
  local w = { cb }
  tokenWaiters = w
  local function done(ok)
    if tokenWaiters == w then tokenWaiters = nil end
    for _, f in ipairs(w) do pcall(f, ok) end
  end
  if Prop("Email") == "" or Prop("Password") == "" then
    if not S.auth.refresh then
      SetStatus("Enter the Carrier app email and password, then run Sign In")
      done(false)
      return
    end
  end
  local function viaPassword()
    if Prop("Password") == "" then
      S.auth = {}
      SetStatus("Sign-in expired - enter the password and run Sign In")
      done(false)
      return
    end
    PasswordLogin(function(ok, kind, why)
      if ok then done(true); return end
      if kind == "stale" then done(false); return end
      S.auth.access = nil
      if kind == "rejected" then
        S.rejected = true
        SetStatus("Email or password was not accepted (" .. tostring(why) .. ")")
        C4:FireEvent("Sign-In Failed")
      else
        SetStatus("Cannot reach the Carrier cloud - retrying (" .. tostring(why) .. ")")
      end
      pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
      done(false)
    end)
  end
  if S.auth.refresh then
    RefreshLogin(function(ok, kind, why)
      if ok then done(true); return end
      if kind == "stale" then done(false); return end
      if kind == "rejected" then
        Dbg("Refresh token refused, signing in with the password")
        S.auth.refresh = nil
        C4:PersistSetValue("RefreshToken", "")
        viaPassword()
      else
        -- network trouble: keep the refresh token and try again later
        S.auth.access = nil
        SetStatus("Cannot reach the Carrier cloud - retrying (" .. tostring(why) .. ")")
        done(false)
      end
    end)
  else
    viaPassword()
  end
end

function SignedIn() return S.auth.access ~= nil end

-- Authenticated GraphQL call; renews the token and retries once on an auth error.
function Call(opName, query, variables, cb, retried)
  EnsureToken(function(ok)
    if not ok then if cb then cb(false, 0, nil, "not signed in") end return end
    Gql(GRAPHQL, opName, query, variables, { ["Authorization"] = S.auth.type .. " " .. S.auth.access }, function(ok2, code, data, errText)
      if not ok2 and not retried and AuthError(code, errText) then
        S.auth.expires = 0
        S.auth.access = nil
        Call(opName, query, variables, cb, true)
        return
      end
      if cb then cb(ok2, code, data, errText) end
    end)
  end)
end

function NewGeneration()
  S.gen = S.gen + 1
  tokenWaiters = nil
  if S.retry.timer then S.retry.timer:Cancel(); S.retry.timer = nil end
  S.retry.wait = 15
end

function SignIn()
  NewGeneration()
  StopSocket()
  S.auth = {}
  S.rejected = false
  S.signedOut = false
  C4:PersistSetValue("RefreshToken", "")
  SetStatus("Signing in...")
  EnsureToken(function(ok) if ok then LoadSystems() else ScheduleRetry() end end)
end

function SignOut()
  NewGeneration()
  StopSocket()
  S.auth, S.systems, S.order = {}, {}, {}
  S.signedOut = true
  C4:PersistSetValue("RefreshToken", "")
  SetStatus("Signed out")
  SetProp("Systems Found", "None")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  CallZones()
end

-- after a network failure: try again 15 s .. 5 min later
function ScheduleRetry()
  if S.rejected or S.signedOut or S.retry.timer then return end
  if Prop("Email") == "" then return end
  local wait = S.retry.wait or 15
  S.retry.wait = math.min(wait * 2, 300)
  S.retry.timer = C4:SetTimer(wait * 1000, function()
    S.retry.timer = nil
    EnsureToken(function(ok) if ok then LoadSystems() else ScheduleRetry() end end)
  end)
end

---------------------------------------------------------------------------
-- systems and zones
---------------------------------------------------------------------------
local loading = false
function LoadSystems()
  if loading then return end
  loading = true
  local gen = S.gen
  Call("getInfinitySystems", Q.SYSTEMS, { userName = Prop("Email") }, function(ok, code, data, errText)
    if gen ~= S.gen then return end      -- the account changed meanwhile
    loading = false
    local list = ok and data and data.infinitySystems
    if type(list) ~= "table" then
      SetError("Could not read the systems (" .. tostring(errText or code) .. ")")
      if not SignedIn() then ScheduleRetry() end
      return
    end
    S.lastLoad = os.time()
    local seen, order, names = {}, {}, {}
    for _, sys in ipairs(list) do
      local serial = type(sys) == "table" and type(sys.profile) == "table" and V(sys.profile.serial)
      if serial and not seen[serial] then
        seen[serial] = true
        local s = S.systems[serial] or { serial = serial }
        s.profile = sys.profile
        s.status = type(sys.status) == "table" and sys.status or {}
        s.config = type(sys.config) == "table" and sys.config or {}
        S.systems[serial] = s
        order[#order + 1] = serial
        names[#names + 1] = (V(s.profile.name) or serial) .. " (" .. #ZoneList(s) .. " zones)"
      end
    end
    for serial in pairs(S.systems) do if not seen[serial] then S.systems[serial] = nil end end
    S.order = order
    SetProp("Systems Found", #names > 0 and table.concat(names, ", ") or "None on this account")
    SetProp("Last Message", os.date("%Y-%m-%d %H:%M:%S") .. "  full refresh")
    CallZones()
    SendAllStatus()
    if #order > 0 then
      if not S.ws.want then StartSocket() end
    else
      StopSocket()
    end
  end)
end

local function FindById(list, id)
  if type(list) ~= "table" then return nil end
  for _, z in ipairs(list) do
    if type(z) == "table" and V(z.id) == tostring(id) then return z end
  end
end

-- enabled zones of a system: { {id=, name=}, ... }
function ZoneList(s)
  local out = {}
  local cz = type(s.config) == "table" and s.config.zones or nil
  for _, z in ipairs(type(cz) == "table" and cz or {}) do
    if type(z) == "table" and V(z.enabled) ~= "off" then
      local id = V(z.id)
      if id then out[#out + 1] = { id = id, name = V(z.name) or ("Zone " .. id) } end
    end
  end
  if #out == 0 then
    local sz = type(s.status) == "table" and s.status.zones or nil
    for _, z in ipairs(type(sz) == "table" and sz or {}) do
      if type(z) == "table" and V(z.enabled) ~= "off" and V(z.id) then out[#out + 1] = { id = V(z.id), name = "Zone " .. V(z.id) } end
    end
  end
  return out
end

local function Split(key)
  local serial, zone = tostring(key or ""):match("^(.*):([^:]+)$")
  return serial, zone
end

---------------------------------------------------------------------------
-- live updates: WebSocket with JSON text messages
---------------------------------------------------------------------------
local function SetWs(state)
  S.ws.state = state
  SetProp("Live Updates", state)
end

local function KillWsTimers()
  for _, k in ipairs({ "pingTimer", "retryTimer", "watchTimer" }) do
    if S.ws[k] then pcall(function() S.ws[k]:Cancel() end); S.ws[k] = nil end
  end
end

local function CloseNet()
  if S.ws.netUp or S.ws.connecting then pcall(C4.NetDisconnect, C4, WS_BINDING, WS_PORT) end
  S.ws.netUp, S.ws.connecting, S.ws.open = false, false, false
end

function Live() return S.ws.open == true end

function StopSocket()
  KillWsTimers()
  S.ws.want = false
  CloseNet()
  SetWs("Idle")
  SendAllStatus()
end

function ScheduleWsRetry(why)
  KillWsTimers()
  local wasLive = S.ws.open
  CloseNet()
  if wasLive then SendAllStatus() end
  if not S.ws.want then return end
  local wait = S.ws.backoff or BACKOFF_MIN
  S.ws.backoff = math.min(wait * 2, BACKOFF_MAX)
  SetWs((why or "Disconnected") .. " - retrying in " .. wait .. "s")
  S.ws.retryTimer = C4:SetTimer(wait * 1000, function() S.ws.retryTimer = nil; StartSocket() end)
end

function StartSocket()
  if #S.order == 0 then return end
  KillWsTimers()
  CloseNet()
  S.ws.want = true
  EnsureToken(function(ok)
    if not ok then ScheduleWsRetry("Not signed in"); return end
    S.ws.rx, S.ws.msg = "", ""
    S.ws.connecting = true
    SetWs("Connecting")
    C4:CreateNetworkConnection(WS_BINDING, WS_HOST, "SSL")
    C4:NetPortOptions(WS_BINDING, WS_PORT, "SSL", {
      AUTO_CONNECT = false, MONITOR_CONNECTION = false, KEEP_CONNECTION = false,
      KEEP_ALIVE = true, DELIMITER = "", SUPPRESS_CONNECTION_EVENTS = true,
    })
    C4:NetConnect(WS_BINDING, WS_PORT)
    S.ws.watchTimer = C4:SetTimer(30000, function()
      S.ws.watchTimer = nil
      if not S.ws.open then ScheduleWsRetry("Connection timed out") end
    end)
  end)
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
  if idBinding ~= WS_BINDING then return end
  Dbg("Net", idBinding, nPort, strStatus)
  if strStatus == "ONLINE" then
    if S.ws.netUp or not S.ws.connecting then return end
    S.ws.netUp = true
    S.ws.key = Base64(RandomBytes(16))
    C4:SendToNetwork(WS_BINDING, WS_PORT, table.concat({
      "GET /?Token=" .. UrlQuery(S.auth.access or "") .. " HTTP/1.1",
      "Host: " .. WS_HOST,
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: " .. S.ws.key,
      "Sec-WebSocket-Version: 13",
    }, "\r\n") .. "\r\n\r\n")
  else
    local was = S.ws.netUp
    S.ws.netUp = false
    if S.ws.want and was then ScheduleWsRetry("Connection closed") end
  end
end

function WsFrame(payload, opcode)
  local len = #payload
  local hdr
  if len < 126 then
    hdr = string.char(0x80 + opcode, 0x80 + len)
  elseif len < 65536 then
    hdr = string.char(0x80 + opcode, 0x80 + 126, math.floor(len / 256), len % 256)
  else
    local b, n = {}, len
    for i = 8, 1, -1 do b[i] = n % 256; n = math.floor(n / 256) end
    hdr = string.char(0x80 + opcode, 0x80 + 127, unpack(b))
  end
  local mask = RandomBytes(4)
  local m = { mask:byte(1, 4) }
  local out = {}
  for i = 1, len do out[i] = string.char(bxor(payload:byte(i), m[(i - 1) % 4 + 1])) end
  return hdr .. mask .. table.concat(out)
end

function WsSend(obj)
  if not S.ws.open then return false end
  C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(Json(obj), 1))
  return true
end

function ReceivedFromNetwork(idBinding, nPort, strData)
  if idBinding ~= WS_BINDING then return end
  S.ws.rx = (S.ws.rx or "") .. strData
  if not S.ws.open then
    local e = S.ws.rx:find("\r\n\r\n", 1, true)
    if not e then return end
    local head = S.ws.rx:sub(1, e - 1)
    S.ws.rx = S.ws.rx:sub(e + 4)
    local status = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
    if status ~= 101 then
      Dbg("Handshake rejected:", head)
      if status == 401 or status == 403 then S.auth.expires = 0 end
      ScheduleWsRetry("Cloud rejected connection (HTTP " .. tostring(status) .. ")")
      return
    end
    S.ws.open = true
    S.ws.connecting = false
    S.ws.backoff = BACKOFF_MIN
    if S.ws.watchTimer then S.ws.watchTimer:Cancel(); S.ws.watchTimer = nil end
    SetWs("Connected (" .. #S.order .. (#S.order == 1 and " system)" or " systems)"))
    S.ws.pingTimer = C4:SetTimer(KEEPALIVE_MS, function() WsSend({ action = "keepalive" }) end, true)
    SendAllStatus()
  end
  ParseWsFrames()
end

function ParseWsFrames()
  while S.ws.open do
    local d = S.ws.rx
    if #d < 2 then return end
    local b1, b2 = d:byte(1, 2)
    local fin = b1 >= 128
    local opcode = b1 % 16
    local masked = b2 >= 128
    local len = b2 % 128
    local pos = 3
    if len == 126 then
      if #d < 4 then return end
      len = d:byte(3) * 256 + d:byte(4); pos = 5
    elseif len == 127 then
      if #d < 10 then return end
      len = 0
      for i = 3, 10 do len = len * 256 + d:byte(i) end
      pos = 11
    end
    local mask
    if masked then
      if #d < pos + 3 then return end
      mask = { d:byte(pos, pos + 3) }; pos = pos + 4
    end
    if #d < pos + len - 1 then return end
    local payload = d:sub(pos, pos + len - 1)
    S.ws.rx = d:sub(pos + len)
    if mask then
      local t = {}
      for i = 1, #payload do t[i] = string.char(bxor(payload:byte(i), mask[(i - 1) % 4 + 1])) end
      payload = table.concat(t)
    end
    if opcode == 0 or opcode == 1 or opcode == 2 then
      if opcode ~= 0 then S.ws.msg = "" end
      S.ws.msg = (S.ws.msg or "") .. payload
      if fin then
        local m = S.ws.msg
        S.ws.msg = ""
        local ok, err = pcall(OnMessage, m)
        if not ok then SetError("Live update handler: " .. tostring(err)) end
      end
    elseif opcode == 8 then
      local codeNum = #payload >= 2 and (payload:byte(1) * 256 + payload:byte(2)) or 0
      ScheduleWsRetry("Cloud closed connection (" .. codeNum .. ")")
      return
    elseif opcode == 9 then
      C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(payload, 10))
    end
  end
end

---------------------------------------------------------------------------
-- merging live messages into the last full refresh
---------------------------------------------------------------------------
local function IsList(t) return type(t) == "table" and (#t > 0 or next(t) == nil) end

-- objects merge key by key; lists are replaced, except lists of objects with an id
function Merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and not IsList(v) and type(dst[k]) == "table" and not IsList(dst[k]) then
      Merge(dst[k], v)
    elseif type(v) == "table" and IsList(v) and #v > 0 and type(v[1]) == "table" and (v[1].id ~= nil or v[1].type ~= nil)
      and type(dst[k]) == "table" and IsList(dst[k]) then
      MergeList(dst[k], v)
    else
      dst[k] = v
    end
  end
end

-- zones match by id; activities by type
function MergeList(dst, src)
  for _, item in ipairs(src) do
    if type(item) == "table" then
      local match
      for _, old in ipairs(dst) do
        if type(old) == "table" then
          if item.id ~= nil and V(old.id) == V(item.id) and (item.type == nil or V(old.type) == V(item.type)) then match = old; break end
          if item.id == nil and item.type ~= nil and V(old.type) == V(item.type) then match = old; break end
        end
      end
      -- an activity's id can differ from the stored one: match activities by type
      if not match and item.type ~= nil then
        for _, old in ipairs(dst) do
          if type(old) == "table" and V(old.type) == V(item.type) then match = old; break end
        end
      end
      if match then Merge(match, item) else dst[#dst + 1] = item end
    end
  end
end

local DROP = { messageType = true, name = true, deviceId = true, serial = true, timestamp = true, updatedTime = true,
  id = true, infinitySystemConfigurationId = true }

local function Strip(t)
  if type(t) ~= "table" then return end
  t.timestamp = nil
  t.zoneConfigurationId = nil
  t.fanSettingId = nil
  for _, v in pairs(t) do if type(v) == "table" then Strip(v) end end
end

function OnMessage(text)
  local m = JsonDecode(text)
  if not m then Dbg("Non-JSON message:", text:sub(1, 200)); return end
  if type(m.payload) == "table" and not IsList(m.payload) then
    local body = m.payload
    if body.deviceId == nil and m.deviceId ~= nil then body.deviceId = m.deviceId end
    m = body
  end
  local kind = V(m.messageType) or V(m.name)
  local serial = V(m.deviceId) or V(m.serial)
  Dbg("Live", tostring(kind), tostring(serial), text:sub(1, 600))
  local s = serial and S.systems[serial]
  if not s then return end
  local body = {}
  for k, v in pairs(m) do if not DROP[k] then body[k] = v end end
  Strip(body)
  if kind == "InfinityStatus" then
    Merge(s.status, body)
  elseif kind == "InfinityConfig" then
    Merge(s.config, body)
  elseif kind == "diagnostic-device-info" then
    local v = type(m.value) == "table" and m.value or {}
    if type(v.system) == "table" then Merge(s.status, v.system) end
    for _, unit in ipairs({ "idu", "odu" }) do
      if type(v[unit]) == "table" then
        s.status[unit] = type(s.status[unit]) == "table" and s.status[unit] or {}
        Merge(s.status[unit], v[unit])
      end
    end
  else
    return
  end
  s.seen = os.time()
  SetProp("Last Message", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(kind) .. " " .. (V(s.profile and s.profile.name) or serial))
  SendSystemStatus(s)
end

---------------------------------------------------------------------------
-- zone status for the thermostat drivers
---------------------------------------------------------------------------
ACTIVITY_TYPES = { "home", "away", "sleep", "wake", "manual", "vacation" }

local function FindActivity(cz, kind)
  if not (cz and kind) then return nil end
  for _, a in ipairs(type(cz.activities) == "table" and cz.activities or {}) do
    if type(a) == "table" and V(a.type) == kind then return a end
  end
end

-- today's (or a given weekday's) enabled schedule periods, sorted by time
local function DayPeriods(cz, wday)       -- wday 0 = Sunday
  local prog = type(cz.program) == "table" and cz.program or {}
  local days = type(prog.day) == "table" and prog.day or {}
  local day = days[wday + 1]
  for _, d in ipairs(days) do
    if type(d) == "table" and V(d.id) == tostring(wday) then day = d; break end
  end
  local out = {}
  for _, p in ipairs(type(day) == "table" and type(day.period) == "table" and day.period or {}) do
    if type(p) == "table" and V(p.enabled) == "on" and V(p.time) then out[#out + 1] = { time = V(p.time), activity = V(p.activity) } end
  end
  table.sort(out, function(a, b) return a.time < b.time end)
  return out
end

-- next schedule change after now: "HH:MM" (today or tomorrow) and its activity
function NextPeriod(cz)
  if type(cz) ~= "table" then return nil end
  local now = os.date("*t")
  local nowHM = string.format("%02d:%02d", now.hour, now.min)
  local wday = now.wday - 1
  for _, p in ipairs(DayPeriods(cz, wday)) do
    local h, m = p.time:match("^(%d+):(%d+)")
    if h and string.format("%02d:%02d", tonumber(h), tonumber(m)) > nowHM then return p.time, p.activity end
  end
  local tomorrow = DayPeriods(cz, (wday + 1) % 7)
  if tomorrow[1] then return tomorrow[1].time, tomorrow[1].activity end
end

function ZoneParams(s, zoneId)
  local st, cf, pr = s.status or {}, s.config or {}, s.profile or {}
  local sz = FindById(st.zones, zoneId) or {}
  local cz = FindById(cf.zones, zoneId) or {}
  local hold = V(cz.hold) or V(sz.hold) or "off"
  local act = V(sz.currentActivity)
  if hold == "on" and V(cz.holdActivity) then act = V(cz.holdActivity) end
  if V(st.vacatrunning) == "on" then act = "vacation" end
  local a = FindActivity(cz, act)
  local htsp, clsp, fan
  if act == "vacation" then
    htsp, clsp, fan = V(cf.vacmint), V(cf.vacmaxt), V(cf.vacfan)
  elseif a then
    htsp, clsp, fan = V(a.htsp), V(a.clsp), V(a.fan)
  end
  local nextTime, nextAct = NextPeriod(cz)
  local p = {
    KEY = s.serial .. ":" .. zoneId, SERIAL = s.serial, ZONE = zoneId,
    NAME = Clean(V(cz.name) or ("Zone " .. zoneId)), SYSTEM = Clean(V(pr.name) or s.serial),
    LIVE = Live() and "1" or "0", HAVE = "1",
    ONLINE = (V(st.isDisconnected) == "true") and "0" or "1",
    UNITS = V(st.cfgem) or V(cf.cfgem) or "F",
    MODE = S0(cf.mode), OPMODE = S0(st.mode),
    RT = S0(sz.rt), RH = S0(sz.rh), OAT = S0(st.oat),
    CONDITIONING = S0(sz.zoneconditioning), STATUS_FAN = S0(sz.fan),
    STATUS_HTSP = S0(sz.htsp), STATUS_CLSP = S0(sz.clsp),
    ACTIVITY = act or "", HOLD = hold, HOLD_ACTIVITY = S0(cz.holdActivity), OTMR = S0(cz.otmr),
    HTSP = htsp or S0(sz.htsp), CLSP = clsp or S0(sz.clsp), FAN = fan or S0(sz.fan),
    NEXT_TIME = nextTime or "", NEXT_ACTIVITY = nextAct or "",
    DEADBAND = S0(cf.cfgdead), FILTER = S0(st.filtrlvl), HUMLVL = S0(st.humlvl), HUMID = S0(st.humid),
    VACATION = V(st.vacatrunning) == "on" and "1" or "0",
    BLOWER = S0(type(st.idu) == "table" and st.idu.blwrpm), IDU_OPSTAT = S0(type(st.idu) == "table" and st.idu.opstat),
    ODU_OPSTAT = S0(type(st.odu) == "table" and st.odu.opstat),
    IDU_TYPE = S0(pr.idutype), ODU_TYPE = S0(pr.odutype), IDU_SOURCE = S0(pr.idusource),
    HEATSOURCE = S0(cf.heatsource), MODEL = S0(pr.model), FIRMWARE = S0(pr.firmware),
    ZONE_COUNT = tostring(#ZoneList(s)),
  }
  local kinds = {}
  for _, kind in ipairs(ACTIVITY_TYPES) do
    local x = FindActivity(cz, kind)
    if x then
      kinds[#kinds + 1] = kind
      local K = kind:upper()
      p["A_" .. K .. "_HTSP"], p["A_" .. K .. "_CLSP"], p["A_" .. K .. "_FAN"] = S0(x.htsp), S0(x.clsp), S0(x.fan)
    end
  end
  p.ACTIVITIES = table.concat(kinds, ",")
  return p
end

function SendSystemStatus(s)
  for dev, key in pairs(S.linked) do
    local serial, zone = Split(key)
    if serial == s.serial then C4:SendToDevice(dev, "CA_STATUS", ZoneParams(s, zone), true) end
  end
end

function SendAllStatus()
  for _, serial in ipairs(S.order) do
    if S.systems[serial] then SendSystemStatus(S.systems[serial]) end
  end
end

---------------------------------------------------------------------------
-- changes
---------------------------------------------------------------------------
local reloadTimer = nil
local function ReloadSoon()
  if reloadTimer then reloadTimer:Cancel() end
  reloadTimer = C4:SetTimer(AFTER_COMMAND_MS, function() reloadTimer = nil; LoadSystems() end)
end

-- runs the mutations one after another; stops at the first failure
function Mutate(steps, dev, what)
  local i = 0
  local function nextStep()
    i = i + 1
    local st = steps[i]
    if not st then
      WsSend({ action = "reconcile" })
      ReloadSoon()
      return
    end
    Dbg("Change", what, st[1], Json(st[3]))
    Call(st[1], st[2], st[3], function(ok, code, data, errText)
      if ok then nextStep(); return end
      local msg = what .. " was not accepted (" .. tostring(errText or code) .. ")"
      SetError(msg)
      if dev then C4:SendToDevice(dev, "CA_ERROR", { MESSAGE = msg }, true) end
      -- undo the optimistic local change with what the cloud really has
      LoadSystems()
    end)
  end
  nextStep()
end

local function Num(v) local n = tonumber(v); return n end

-- returns an error text, or nil when the change was sent
function ZoneCommand(s, zoneId, action, p, dev)
  local cz = FindById(s.config and s.config.zones, zoneId)
  local function localZone(fn) if cz then pcall(fn, cz) end end
  if action == "SET_MODE" then
    local mode = tostring(p.VALUE or "")
    if not ({ off = 1, heat = 1, cool = 1, auto = 1, fanonly = 1 })[mode] then return "Unknown mode " .. mode end
    Mutate({ { "updateInfinityConfig", Q.CONFIG, { input = { serial = s.serial, mode = mode } } } }, dev, "Mode change")
    s.config.mode = mode
  elseif action == "SET_SETPOINTS" then
    -- like the thermostat: setpoints go into the Manual activity, then the zone holds Manual
    local htsp, clsp = p.HTSP, p.CLSP
    if not (Num(htsp) and Num(clsp)) then return "Setpoints missing" end
    local input = { serial = s.serial, zoneId = zoneId, activityType = "manual", htsp = tostring(htsp), clsp = tostring(clsp) }
    if p.FAN and p.FAN ~= "" then input.fan = p.FAN end
    local untilT = (p.UNTIL ~= nil and p.UNTIL ~= "") and p.UNTIL or NULL
    Mutate({
      { "updateInfinityZoneActivity", Q.ZONE_ACTIVITY, { input = input } },
      { "updateInfinityZoneConfig", Q.ZONE_CONFIG, { input = { serial = s.serial, zoneId = zoneId, hold = "on", holdActivity = "manual", otmr = untilT } } },
    }, dev, "Setpoint change")
    localZone(function(z)
      local a = FindActivity(z, "manual")
      if a then a.htsp, a.clsp = input.htsp, input.clsp; if input.fan then a.fan = input.fan end end
      z.hold, z.holdActivity, z.otmr = "on", "manual", untilT ~= NULL and untilT or nil
    end)
  elseif action == "SET_FAN" then
    local fan = tostring(p.VALUE or "")
    if not ({ off = 1, low = 1, med = 1, high = 1 })[fan] then return "Unknown fan mode " .. fan end
    local act = tostring(p.ACTIVITY or "")
    if act == "" or act == "vacation" then return "Fan speed can't be changed during " .. (act == "" and "this activity" or "vacation") end
    Mutate({ { "updateInfinityZoneActivity", Q.ZONE_ACTIVITY, { input = { serial = s.serial, zoneId = zoneId, activityType = act, fan = fan } } } }, dev, "Fan change")
    localZone(function(z) local a = FindActivity(z, act); if a then a.fan = fan end end)
  elseif action == "HOLD" then
    local act = tostring(p.ACTIVITY or "")
    if not FindActivity(cz, act) then return "Activity " .. act .. " is not set up for this zone" end
    local untilT = (p.UNTIL ~= nil and p.UNTIL ~= "") and p.UNTIL or NULL
    Mutate({ { "updateInfinityZoneConfig", Q.ZONE_CONFIG, { input = { serial = s.serial, zoneId = zoneId, hold = "on", holdActivity = act, otmr = untilT } } } }, dev, "Hold")
    localZone(function(z) z.hold, z.holdActivity, z.otmr = "on", act, untilT ~= NULL and untilT or nil end)
  elseif action == "RESUME" then
    Mutate({ { "updateInfinityZoneConfig", Q.ZONE_CONFIG, { input = { serial = s.serial, zoneId = zoneId, hold = "off", holdActivity = NULL, otmr = NULL } } } }, dev, "Resume schedule")
    localZone(function(z) z.hold, z.holdActivity, z.otmr = "off", nil, nil end)
  elseif action == "REFRESH" then
    SendSystemStatus(s)
    LoadSystems()
    return nil
  else
    return "Unknown action " .. tostring(action)
  end
  SendSystemStatus(s)
end

---------------------------------------------------------------------------
-- zone driver discovery
---------------------------------------------------------------------------
function ZoneDriverIds()
  local ids = {}
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, ZONE_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then ids[#ids + 1] = id end
    end
  end
  table.sort(ids)
  return ids
end

function ZoneListText()
  local items = {}
  for _, serial in ipairs(S.order) do
    local s = S.systems[serial]
    if s then
      local zones = ZoneList(s)
      local sysName = Clean(V(s.profile and s.profile.name) or serial)
      for _, z in ipairs(zones) do
        local label = (#S.order > 1 or #zones == 1) and (sysName .. " - " .. Clean(z.name)) or Clean(z.name)
        items[#items + 1] = label .. " [" .. serial .. ":" .. z.id .. "]"
      end
    end
  end
  return table.concat(items, "|")
end

function SendList(dev)
  C4:SendToDevice(dev, "CA_ZONE_LIST", {
    ITEMS = ZoneListText(), SIGNED_IN = SignedIn() and "1" or "0",
    BRIDGE = tostring(C4:GetDeviceID()),
  }, true)
end

local function StatusFor(dev)
  local serial, zone = Split(S.linked[dev])
  local s = serial and S.systems[serial]
  if s and zone then C4:SendToDevice(dev, "CA_STATUS", ZoneParams(s, zone), true) end
end

function CallZones()
  for _, dev in ipairs(ZoneDriverIds()) do
    SendList(dev)
    StatusFor(dev)
  end
  UpdateLinked()
end

function UpdateLinked()
  local t = {}
  for dev, key in pairs(S.linked) do
    local serial, zone = Split(key)
    local s = serial and S.systems[serial]
    local name = "none"
    if s then
      local cz = FindById(s.config and s.config.zones, zone)
      name = (cz and V(cz.name)) or ("Zone " .. zone)
    elseif key ~= "" then
      name = key
    end
    t[#t + 1] = name .. " (device " .. dev .. ")"
  end
  table.sort(t)
  SetProp("Linked Zones", #t > 0 and table.concat(t, ", ") or "None")
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "SignIn" then S.signedOut = false; SignIn()
    elseif a == "Refresh" then LoadSystems()
    elseif a == "Reconnect" then StopSocket(); S.ws.backoff = BACKOFF_MIN; StartSocket()
    elseif a == "SignOut" then SignOut()
    end
    return
  end
  local dev = tonumber(tParams.DEVICE)
  if strCommand == "CA_HELLO" then
    if dev then
      S.linked[dev] = tParams.ZONE or ""
      SendList(dev)
      StatusFor(dev)
      UpdateLinked()
    end
  elseif strCommand == "CA_BYE" then
    if dev then S.linked[dev] = nil; UpdateLinked() end
  elseif strCommand == "CA_COMMAND" then
    local serial, zone = Split(tParams.ZONE)
    local s = serial and S.systems[serial]
    local err
    if not SignedIn() and not S.auth.refresh then err = "Not signed in on the Carrier Cloud Agent"
    elseif not s then err = "Zone not found on the account"
    else err = ZoneCommand(s, zone, tParams.ACTION, tParams, dev) end
    if err then
      SetError(err)
      if dev then C4:SendToDevice(dev, "CA_ERROR", { MESSAGE = err }, true) end
    end
  end
end

-- Email or Password changed: forget the old sign-in and sign in fresh with the new
-- details (after a short pause, so typing both only signs in once)
local credTimer = nil
function CredentialsChanged()
  NewGeneration()
  loading = false
  StopSocket()
  S.auth, S.systems, S.order = {}, {}, {}
  S.rejected, S.signedOut = false, false
  C4:PersistSetValue("RefreshToken", "")
  C4:PersistSetValue("RefreshUser", "")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  SetProp("Systems Found", "None")
  if credTimer then credTimer:Cancel() end
  if Prop("Email") == "" or Prop("Password") == "" then
    credTimer = nil
    SetStatus("Enter the Carrier app email and password")
    CallZones()
    return
  end
  SetStatus("Signing in...")
  credTimer = C4:SetTimer(1500, function()
    credTimer = nil
    SignIn()
  end)
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Email" or strProperty == "Password" then
    CredentialsChanged()
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

-- every 2 minutes: sign in again, reload and reconnect if something was lost
function Watchdog()
  if S.signedOut or S.rejected then return end
  if Prop("Email") == "" then return end
  if not SignedIn() then
    if not S.retry.timer and (Prop("Password") ~= "" or S.auth.refresh) then
      EnsureToken(function(ok) if ok then LoadSystems() end end)
    end
    return
  end
  local age = os.time() - (S.lastLoad or 0)
  if #S.order == 0 or age >= (Live() and POLL_LIVE or POLL_DOWN) then LoadSystems() end
  if #S.order > 0 and not S.ws.want then StartSocket() end
end

function OnDriverInit()
  math.randomseed(os.time() + (C4:GetDeviceID() or 0))
  C4:AddVariable("SIGNED_IN", "0", "BOOL", true, false)
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  lastProps["Debug Mode"] = nil
  SetProp("Systems Found", "None")
  SetProp("Linked Zones", "None")
  SetWs("Idle")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  local rt = C4:PersistGetValue("RefreshToken")
  if type(rt) == "string" and rt ~= "" and C4:PersistGetValue("RefreshUser") == Prop("Email") then S.auth.refresh = rt end
  if Prop("Email") ~= "" and (Prop("Password") ~= "" or S.auth.refresh) then
    SetStatus("Signing in...")
    C4:SetTimer(2000, function() EnsureToken(function(ok) if ok then LoadSystems() else ScheduleRetry() end end) end)
  else
    SetStatus("Not signed in - enter email and password, then run Sign In")
  end
  C4:SetTimer(3000, function() CallZones() end)
  C4:SetTimer(120000, function() local ok, e = pcall(Watchdog); if not ok then SetError("Watchdog: " .. tostring(e)) end end, true)
  -- pick up newly added zone drivers
  C4:SetTimer(300000, function() CallZones() end, true)
  HubSetup()
end

---------------------------------------------------------------------------
-- Driver Hub reports and GitHub updates
---------------------------------------------------------------------------
function StatusReport()
  local out = {
    "Carrier Cloud Agent " .. DRIVER_VERSION,
    "Account: " .. Prop("Account Status") .. (S.auth.refresh and " (refresh token saved)" or ""),
    "Access token valid for: " .. (S.auth.access and (math.max(0, (S.auth.expires or 0) - os.time()) .. " s") or "none"),
    "Live updates: " .. Prop("Live Updates"),
    "Last full refresh: " .. (S.lastLoad and os.date("%Y-%m-%d %H:%M:%S", S.lastLoad) or "never"),
    "Last message: " .. Prop("Last Message"),
    "Last error: " .. Prop("Last Error"),
  }
  for _, serial in ipairs(S.order) do
    local s = S.systems[serial]
    local pr, st, cf = s.profile or {}, s.status or {}, s.config or {}
    out[#out + 1] = string.format("System %s: model %s, firmware %s, indoor %s/%s, outdoor %s, mode %s (%s), units %s, outdoor temp %s, %s",
      V(pr.name) or "?", S0(pr.model), S0(pr.firmware), S0(pr.idutype), S0(pr.idusource), S0(pr.odutype),
      S0(cf.mode), S0(st.mode), S0(st.cfgem), S0(st.oat), V(st.isDisconnected) == "true" and "OFFLINE" or "online")
    for _, z in ipairs(ZoneList(s)) do
      local p = ZoneParams(s, z.id)
      out[#out + 1] = string.format("  Zone %s %s: %s F/%s%% rh, %s, activity %s, hold %s %s, heat %s cool %s fan %s, next %s %s",
        z.id, p.NAME, p.RT, p.RH, p.CONDITIONING, p.ACTIVITY, p.HOLD, p.OTMR, p.HTSP, p.CLSP, p.FAN, p.NEXT_TIME, p.NEXT_ACTIVITY)
    end
  end
  out[#out + 1] = "Linked zones: " .. Prop("Linked Zones")
  return table.concat(out, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Carrier Cloud Agent",
    version = DRIVER_VERSION,
    actions = {
      { id = "status_report", label = "Status Report", readonly = true,
        description = "Sign-in, systems, zones, live updates and last error (no passwords or tokens)",
        run = function() return StatusReport() end },
      { id = "refresh_systems", label = "Refresh Systems", readonly = true,
        description = "Re-reads every system from the Carrier cloud, then returns the status report",
        run = function(_, ctx)
          LoadSystems()
          C4:SetTimer(5000, function() HubReporter.ActionResult(ctx, StatusReport(), true) end)
          return nil
        end },
    },
    state = function()
      local linked = 0
      for _ in pairs(S.linked) do linked = linked + 1 end
      return { signed_in = SignedIn(), systems = #S.order, live_updates = Prop("Live Updates"),
        linked_zones = linked, account_status = Prop("Account Status") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  StopSocket()
end
