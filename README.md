# Control4 drivers for Carrier Infinity and Bryant Evolution

Control4 DriverWorks drivers that put each zone of a Carrier Infinity or Bryant Evolution HVAC system on
a Control4 thermostat. They connect through the Carrier cloud, using the same account as the Carrier Home
or Bryant Home app, with live updates over a WebSocket.

> These drivers are unofficial. They are not made, endorsed or supported by Carrier Corporation or by
> Snap One / Control4. Carrier, Infinity, Bryant and Evolution are trademarks of their owners. The cloud
> API they use is private and can change without notice.

**Status: beta.** The drivers pass a simulated test suite but have not yet been confirmed on a real
Carrier or Bryant system. See [Tested equipment](#tested-equipment).

## Drivers in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| Carrier Cloud Agent | `carrier_cloud_agent.c4z` | Agent | 2027.01.01.2 | beta | Signs in to the Carrier account, finds systems and zones, keeps the live-update connection, sends changes |
| Carrier Thermostat | `carrier_thermostat.c4z` | thermostatV2 | 2027.01.01.2 | beta | One per zone: temperature, setpoints, modes, fan, holds and comfort activities in Navigator |

Status is the release status the updater sees in `releases.json` (beta, release candidate or stable). `python3 tools/readme_status.py` checks this table against it, and `--fix` updates it.

Versions are dates: `year.month.day.build` (Toronto time). driver.xml uses the same date as one number,
`YYYYMMDDNN`.

## Features

- Modes Off, Heat, Cool, Auto and Fan Only (system-wide, as on the wall control). Cool and Auto are hidden
  on systems with no outdoor unit, or set **Available Modes** by hand.
- Separate heat and cool setpoints (heat 40-90 F, cool 50-99 F, 1 F or 0.5 C steps); the heat/cool deadband
  is kept in Auto.
- Fan Auto, Low, Medium and High.
- Setpoint and fan changes work like the wall control: they go into the Manual activity and hold until the
  next schedule change, or permanently (**Changes Hold Until**).
- Holds: Next Schedule Change, 1, 2, 4 or 8 hours, Hold Until a time, Permanent; Resume Schedule.
- Comfort activities (Home, Away, Sleep, Wake, Manual) as a list in Extras.
- Zone humidity, outdoor temperature, heating/cooling/fan state, filter use, vacation.
- Events and variables for programming (heating or cooling started and stopped, mode, activity, hold,
  filter, vacation, online/offline, command failed).
- Stays signed in after reboots with Carrier's refresh token; retries by itself when the cloud is
  unreachable; signs in again by itself when the email or password changes.
- Debug Mode (off by default, turns itself off after 10 minutes).
- Updates from this repo (see [Updates](#updates)) and reports to the THEORY Driver Hub agent.

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

## Tested equipment

Confirmed working on real hardware. Nothing has been confirmed yet.

| Model | Type | Firmware / app version | Driver version | Verified | Notes |
|---|---|---|---|---|---|
| (none yet) | | | | | |

Control4 OS tested: none yet.

## Untested or partly tested

These should work from the protocol, but nobody has confirmed them yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| Carrier Infinity Touch (SYSTXCCITC01-A) | Untested | Must be Wi-Fi connected and working in the Carrier Home app |
| Carrier Infinity System Control (SYSTXCCITC01-B / -C) | Untested | As above |
| Bryant Evolution Connex (SYSTXBBECC01) | Untested | Same cloud as Carrier; Bryant Home app account |
| Two-setpoint layout in the Control4 app | Untested | Driver uses separate heat and cool setpoints |
| "Fan Only" HVAC mode name | Untested | Control4 must accept the custom mode name |
| Extras activity list and Hold Until | Untested | Parameter names are not documented; the driver accepts common forms and records what arrives (Last Commands Received, Last Hold Params) |
| Celsius systems | Untested | Supported in code (half-degree steps) |
| Multi-system accounts | Untested | Zones are listed as "System - Zone" |

## Known limitations

- The system mode is shared by all zones, so changing it on one zone changes every zone.
- Schedules, vacation scheduling, humidifier/dehumidify settings and heat source (hybrid heat) can't be
  changed from Control4 yet. Vacation set at the wall control is shown.
- Carrier holds end at a clock time, so timed holds are rounded up to the next quarter hour, and Hold Until
  is limited to 24 hours.
- Cloud only: no local control. Internet or Carrier cloud outages stop control.

## Requirements

- Control4 OS 3.3.0 or later
- A Wi-Fi Infinity or Evolution wall control registered to a Carrier Home or Bryant Home app account
- The app's email and password

## Installation

1. Download both `.c4z` files from the newest folder in [`c4z/`](c4z/).
2. In Composer Pro, add the **Carrier Cloud Agent** (Agents > Add).
3. Enter the app **Email** and **Password** in the agent's Properties. It signs in by itself; check
   **Account Status**, **Systems Found** and **Live Updates**.
4. Add one **Carrier Thermostat** per zone and pick the zone in **Zone Selection** (picked automatically
   when the account has one zone).
5. Put each thermostat in its room, then refresh Navigators.

## Updates

Both drivers check this repo's `releases.json`. **Current Version** is what is installed and **Server
Version** is the newest stable release. **Available Versions** lists every newer release with its status
(beta, release candidate, stable): pick one and run **Install Selected Version**, or run **Update to
Latest Stable**. **Automatic Updates** (off by default) installs stable releases after **Stable Days**,
and critical ones straight away, between 2 and 5 AM.

## Adding a new device or model

- **Agent** (`src/agent/driver.lua`): sign-in, GraphQL queries and mutations, live-update WebSocket, and
  `ZoneParams`, which turns Carrier's system data into the values each zone driver uses.
- **Thermostat** (`src/thermostat/driver.lua`): maps zone state to the Control4 thermostat proxy. Mode,
  fan and activity names are in the tables at the top (`MODE_TO_CARRIER`, `FAN_TO_CARRIER`,
  `ACTIVITY_NAMES`); setpoint limits are `HEAT_MIN_F` ... `COOL_MAX_F`; which modes are offered is
  `AllowedModes()`.

To add or check a model:

1. Install the drivers and turn on Debug Mode on both.
2. Run the agent's **Status Report** (through the Driver Hub) or copy the Lua output. It lists each
   system's model, firmware, equipment types and every zone, without passwords or tokens.
3. Open an issue with the wall control model, the indoor and outdoor unit types, what works and what
   doesn't, and that report.
4. Or change the code yourself, run the simulated tests, and open a pull request.

## Reporting problems

Open an issue with: driver versions, Control4 OS version, wall control model, what you expected, what
happened, and the Lua output with Debug Mode on, plus **Last Commands Received** from the thermostat.
Remove your email, serial numbers and anything else personal before posting.

## Building from source

Each `.c4z` is a zip of its driver folder, with the files at the zip root:

```
cd src/agent      && zip -X -r ../../carrier_cloud_agent.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
cd src/thermostat && zip -X -r ../../carrier_thermostat.c4z  driver.xml driver.lua hub_reporter.lua theory_updater.lua www
```

Simulated tests (Lua 5.1 with lua-cjson): `cd src && lua5.1 test_harness.lua agent thermostat`

`tools/releases.py` maintains `releases.json` (add a release, change its status).

Documentation: each driver's Documentation tab (`src/<driver>/www/documentation.html`) is made by `python3 tools/docgen.py` from `src/<driver>/doc.yaml`, driver.xml and driver.lua. Edit doc.yaml, not the HTML. Run `python3 tools/docgen.py --check` before every build: it fails if any property, action, command, event, variable or connection is not documented, or if the version history doesn't match the driver's version.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.

The GraphQL query and mutation text in the Carrier Cloud Agent is adapted from
carrier_api (MIT License, Copyright (c) 2021 fuatakgun); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
