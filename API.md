# Carrier API reference

Endpoint notes for the Carrier family (Carrier Cloud Agent, Carrier Thermostat). Last updated 2027-01-01.
Every endpoint and message we know of, whether the drivers use it today or not. No real tokens, serials or account details.

**Used**: a driver calls it today. **Not used**: known, not called. **Confirmed**: seen working with a real system (date). **Simulated**: only in the test harness.

Nothing in this family has been confirmed on a real Carrier system yet (the cloud container can't reach Carrier, and no system has been tested). Everything below is **Simulated** unless marked.

## Transport and auth

- Carrier Infinity / Bryant Evolution systems through the cloud the Carrier Home app uses. No official public API for home use (Carrier's partner OpenAPI needs enrolment and isn't used).
- GraphQL over HTTPS, JSON body `operationName`, `query`, `variables`; headers `Content-Type` and `Accept: application/json`.
  - Sign-in and token refresh: `https://dataservice.infinity.iot.carrier.com/graphql-no-auth` (no Authorization).
  - Everything else: `https://dataservice.infinity.iot.carrier.com/graphql` with `Authorization: <token_type> <access_token>` (token_type is normally Bearer).
- Tokens: `access_token` with `expires_in`; `refresh_token` kept in the driver's persistent storage so a reboot doesn't need the password. If a refresh is refused, the agent signs in with the password again.
- Live updates: plain WebSocket (no MQTT) to `wss://realtime.infinity.iot.carrier.com/?Token=<access_token>`, JSON text frames.
- A system is identified by its `serial`; a zone by `serial` + `zoneId` (the agent's zone key is `serial:zoneId`).

## GraphQL operations

### mutation assistedLogin (graphql-no-auth)
- Variables: `input.username`, `input.password`.
- Returns: `success`, `status`, `errorMessage`, `data.token_type`, `data.expires_in`, `data.access_token`, `data.scope`, `data.refresh_token`.
- Used: yes (agent, sign-in).

### mutation fetchAccessToken (graphql-no-auth)
- Variables: `input.username`, `input.refreshToken`.
- Returns: same fields as assistedLogin.
- Used: yes (agent, when the access token is about to expire and after a reboot).

### query getInfinitySystems(userName)
- Returns `infinitySystems[]`, each with:
  - `profile`: `serial`, `name`, `firmware`, `model`, `brand`, `indoorModel`, `indoorSerial`, `idutype` (indoor unit type), `idusource`, `outdoorModel`, `outdoorSerial`, `odutype` (outdoor unit type; "none" = no outdoor unit, so no cooling).
  - `status`: `localTime`, `localTimeOffset`, `utcTime`, `wcTime`, `isDisconnected`, `cfgem` (F or C), `mode` (running mode), `vacatrunning` (vacation on/off), `oat` (outdoor temperature), `odu.type` / `opstat` / `iducfm` / `lockactive`, `filtrlvl` (filter used %), `idu.type` / `opstat` / `cfm` / `statpress` / `blwrpm` / `lockoutactive`, `vent`, `ventlvl`, `humid`, `humlvl`, `uvlvl`, and `zones[]`: `id`, `rt` (room temp), `rh` (humidity), `fan`, `htsp`, `clsp` (can go stale over the socket, so setpoints are read from config instead), `hold`, `enabled`, `currentActivity`, `zoneconditioning` (idle, active_heat, active_cool...).
  - `config`: `etag`, `mode` (off, heat, cool, auto, fanonly), `cfgem`, `cfgdead` (heat/cool deadband), `cfgvent`, `cfghumid`, `cfguv`, `cfgfan`, `heatsource`, vacation `vacat` / `vacstart` / `vacend` / `vacmint` / `vacmaxt` / `vacfan`, `fueltype`, `gasunit`, `filtertype`, `filterinterval`, `zones[]` (`id`, `name`, `enabled`, `hold`, `holdActivity`, `otmr` (hold-until time, "HH:MM" or null = permanent), `occEnabled`, `program.day[].period[]` (`activity`, `time`, `enabled`), `activities[]` (`type` home/away/sleep/wake/manual/vacation, `fan`, `htsp`, `clsp`)), `humidityHome` / `humidityAway` (`humid`, `humidifier`, `rhtg`, `rclg`, `rclgovercool`).
- Used: yes (agent: full reload every 15 minutes while live, 5 minutes without live updates, and 8 s after each change). Not read today: indoor/outdoor serials and models beyond display, vent/UV/humidifier settings, energy fields.

### mutation updateInfinityConfig
- Variables: `input.serial`, `input.mode` (also accepts `heatsource`, `humidityHome`, vacation fields).
- Returns: `etag`.
- Used: yes, for `mode` only (system-wide mode). heatsource, humidity and vacation: not used.

### mutation updateInfinityZoneActivity
- Variables: `input.serial`, `zoneId`, `activityType`, `htsp`, `clsp`, `fan` (off/low/med/high).
- Returns: `etag`.
- Used: yes (setpoint changes into the `manual` activity; fan changes on the current activity).

### mutation updateInfinityZoneConfig
- Variables: `input.serial`, `zoneId`, `hold` (on/off), `holdActivity`, `otmr` (time or null).
- Returns: `etag`.
- Used: yes (holds, Resume Schedule sends hold off with null activity and time).

### Known, not used
- `getUser` (account profile), `getInfinityEnergy(serial)` (energy use), `updateInfinityProgramDay` (schedule editing).

## Live updates (WebSocket)

- Connect after sign-in (Control4 binding 6001). Send `{"action":"keepalive"}` every 55 s; send `{"action":"reconcile"}` after a mutation to get fresh state.
- Messages: JSON; the body may be wrapped in `payload`. `messageType` (or `name`) says what it is: `InfinityStatus` (same shape as `status` above) or `InfinityConfig` (same shape as `config`). Zones are merged by `id`, activities by `type`. Envelope fields `messageType`, `name`, `deviceId`, `serial`, `timestamp`, `updatedTime` are dropped.
- Used: yes.

## Control4 messages between drivers

Thermostat to agent:
- `CA_HELLO` with the chosen zone key: link and ask for the list.
- `CA_BYE`: unlink.
- `CA_COMMAND` with `ACTION` = `SET_MODE`, `SET_SETPOINTS`, `SET_FAN`, `HOLD` (`ACTIVITY`, until time), `RESUME`, `REFRESH`.

Agent to thermostats:
- `CA_ZONE_LIST`: zones of all systems for Zone Selection.
- `CA_STATUS`: `KEY`, `SERIAL`, `ZONE`, `NAME`, `SYSTEM`, `LIVE`, `HAVE`, `ONLINE`, `UNITS`, `MODE`, `OPMODE`, `RT`, `RH`, `OAT`, `CONDITIONING`, `STATUS_FAN`, `STATUS_HTSP`, `STATUS_CLSP`, `ACTIVITY`, `HOLD`, `HOLD_ACTIVITY`, `OTMR`, `HTSP`, `CLSP`, `FAN`, `NEXT_TIME`, `NEXT_ACTIVITY`, `DEADBAND`, `FILTER`, `HUMLVL`, `HUMID`, `VACATION`, `BLOWER`, `IDU_OPSTAT`, `ODU_OPSTAT`, `IDU_TYPE`, `ODU_TYPE`, `IDU_SOURCE`, `HEATSOURCE`, `MODEL`, `FIRMWARE`, `ZONE_COUNT`, plus each activity's setpoints and fan.
- `CA_ERROR` `MESSAGE`.

Driver Hub: reports Status Report and Refresh Systems (agent), Zone Report (thermostat).

## Open questions (unverified)
- Whether Carrier accepts setpoints with decimals ("72.0"), the exact "fanonly" string for Fan Only, and the Hold Until time format from Navigator.
