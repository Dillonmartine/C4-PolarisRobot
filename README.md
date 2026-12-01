# Pool Robot (iAquaLink) — Control4 Experience Driver

A Control4 DriverWorks **Experience driver** for Zodiac / Polaris robotic pool cleaners on the iAquaLink cloud. Tapping the **Pool Robot** icon in the Control4 app opens a control page where you can:

- **Check status:** cleaning / idle / returning, time remaining with a progress ring, the estimated finish time, canister state, error code, water temperature and run hours.
- **Start or stop** a cleaning cycle.
- **Change the cleaning mode:** Floor Only, Floor & Walls, Smart Floor & Walls, Waterline Only. Each mode shows its cycle length.
- **Adjust the cleaning time:** add or remove time in the robot's step size (usually 15 minutes). The page shows the mode's default length, the extra time and the total.

**Current version:** 18 · **File:** `PoolRobotButton.c4z` · **Proxy:** `uibutton` with a driver-hosted web view

| Dark theme, cleaning | Light theme, idle | Phone |
|---|---|---|
| ![Dark theme while cleaning](docs/screenshots/tablet-dark.png) | ![Light theme while idle](docs/screenshots/tablet-light.png) | ![Phone layout](docs/screenshots/phone-dark.png) |

The page follows the Control4 X4 look, in dark and light themes, and always fits the screen without scrolling. The navigation icon shows the robot in black and white and changes when it's cleaning:

![Navigation icons: idle and cleaning](docs/screenshots/icons.png)

> **Unofficial driver.** It uses the iAquaLink cloud API, which was reverse-engineered from the official iAquaLink app. Zodiac/Fluidra doesn't support or document this API, and it can change without notice.

---

## Requirements

- Control4 **OS 3.1.3 or later**. The page shows on T3/T4 touchscreens and, with a current Control4 app, on phones and tablets (local and remote).
- Internet access from the controller (outbound HTTPS/WSS on port 443).
- An iAquaLink account with the robot already set up in the iAquaLink app.
- A **VR / Vortex-family** robot (Polaris VRX iQ+, Zodiac RA 65xx iQ and similar), which uses the `vr` command set. Other families (CycloNext, CycloBat, i2d) report their state differently and may not work.
- Composer Pro, for installation.

## Installation

1. In Composer Pro, open **Driver → Add or Update Driver or Agent** and select `PoolRobotButton.c4z`.
2. In **System Design**, add **Pool Robot (iAquaLink)** to the room (or select the existing one to upgrade it in place).
3. Fill in the properties below.
4. In the room's **Navigator** properties, make the **Pool Robot** button visible in the menus where you want it.
5. Refresh Navigators.

**Upgrading from v14 to v17:** add the new `.c4z` over the existing driver; nothing to reconfigure.

**Upgrading from v13 or earlier:** add the new `.c4z` over the existing driver. The selected robot, credentials and canister state are kept. Two behavior changes:
- Tapping the icon now **opens the control page** instead of toggling the robot. Use the page's Start/Stop button, or the **Toggle Cleaning** command in programming.
- New installs default **Poll Interval** to 120 seconds; an existing project keeps its current value. The page refreshes the status each time it's opened, even with polling off.

## Setup

1. Enter the iAquaLink **Email** and **Password**. The driver logs in and loads the robot list.
2. Choose the robot in the **Robot** dropdown (selected automatically if there's only one).
3. Check **Status**: it goes `Logged in` → `Loading robot list...` → `Found N robot(s)`, then shows the robot's state.

## The control page

| Area | What it shows / does |
|---|---|
| Header | Robot name, current mode, when the status was last updated, a state badge (turns red with an error code), and a refresh button. |
| Status ring | While cleaning: time remaining and progress, plus "Finishes around …". While idle: the length of the next cycle. |
| Start / Stop | Starts or stops cleaning. While a command is in progress, the button shows a spinner and the other controls pause. |
| Cleaning mode | Four tiles with each mode's cycle length; the current mode is highlighted. |
| Cleaning time | − / + change the extra time by one step. Shows the mode default, extra time and per-tap step. The total applies to the current cycle while cleaning, or the next cycle when idle. |
| Details | Canister (OK/Full), error code, water temperature in °F or °C per the **Temperature Units** setting (the robot reports °C), and the robot's lifetime run hours. Values the robot doesn't report show as `--`. |

Problems (wrong credentials, robot offline, unconfirmed commands) appear as a red banner at the top of the page. If the driver isn't set up yet, a banner says to finish setup in Composer.

## Properties

| Property | Type | Editable | Description |
|---|---|---|---|
| **Driver Version** | Text | Read-only | Driver version. |
| **Email** / **Password** | Text / Password | Yes | iAquaLink account. Changing either clears the session and reloads the robot list. |
| **Robot** | Dropdown | Yes | Robots on the account, shown as `Name (SERIAL)`. Devices named "VR" are left out. |
| **Robot Serial** | Text | Read-only | Serial number of the selected robot. |
| **Poll Interval (Seconds)** | Text | Yes | How often to read the robot's status. `0` turns scheduled polling off. Minimum 15. Default 120. |
| **Status** | Text | Read-only | Last driver activity or error. |
| **Current State** | Text | Read-only | `Idle`, `Cleaning`, `Paused`, `Returning`, `Offline` or `Unknown`. |
| **Cleaning Mode** | Text | Read-only | Current cleaning mode. |
| **Cycle Time** | Text | Read-only | Total cycle length, e.g. `180 min (165 + 15 extra)`. |
| **Time Remaining** | Text | Read-only | Minutes left while cleaning; counts down between polls. |
| **Canister** | Text | Read-only | `OK`, `Full` or `Unknown`. |
| **Error** | Text | Read-only | `None` or the robot's error code. |
| **Temperature Units** | List | Yes | `Fahrenheit` (default) or `Celsius`, for the water temperature on the page. Changing it updates an open page straight away. |
| **UI Theme** | List | Yes | `Auto` (default), `Dark` or `Light`. Auto follows the device's light/dark setting where the browser reports it, and otherwise uses Dark. |
| **Debug Mode** | List | Yes | `Print` writes detailed logs to Composer's Lua tab. Everything is also written to the driver log. |

## Programming

### Commands (device commands; the main ones are also on the Actions tab)

| Command | Parameters | What it does |
|---|---|---|
| Start Cleaning | — | Starts a cycle. |
| Stop Cleaning | — | Stops the robot. |
| Toggle Cleaning | — | Starts if idle, stops if cleaning (the old tap behavior). |
| Set Cleaning Mode | Mode: Floor Only / Floor & Walls / Smart Floor & Walls / Waterline Only | Changes the cleaning mode. |
| Add Time / Reduce Time | — | Adds or removes one step of extra time. |
| Set Extra Time | Minutes (0–240) | Sets the extra time directly; rounded to the robot's step size. |
| Refresh Status | — | Reads the robot's status now. |
| Refresh Robot List | — | Reloads the Robot dropdown. |

### Events

| Event | Fires when |
|---|---|
| Cleaning Started | The robot goes from idle to cleaning (from any source, including the iAquaLink app). |
| Cleaning Stopped | The robot stops or finishes its cycle. |
| Canister Full / Canister Emptied | The canister state changes. The last state is saved, so a reboot doesn't re-fire it. |
| Robot Error | The robot reports a non-zero error code. |

State-change events are detected from status reports, so they depend on polling (or a command) to notice the change.

### Variables

`ROBOT_STATE` (string, includes `Offline`), `IS_CLEANING` (bool), `CLEANING_MODE` (string), `TIME_REMAINING` (minutes), `CANISTER_FULL` (bool), `ROBOT_ONLINE` (bool).

### Examples

- **Morning clean:** Scheduler 7:00 AM → *Pool Robot → Set Cleaning Mode (Floor & Walls)*, then *Start Cleaning*.
- **Quick tidy before guests:** a "Party" scene → *Set Cleaning Mode (Floor Only)*, *Set Extra Time (0)*, *Start Cleaning*.
- **Canister alert:** When *Pool Robot → Canister Full* → push notification.
- **Error alert:** When *Pool Robot → Robot Error* → push notification with the robot's `Error` property.

## How it works

| Step | Endpoint | Purpose |
|---|---|---|
| Login | `POST https://prod.zodiac-io.com/users/v1/login` | Session tokens and user ID. |
| Robot list | `GET https://r-api.iaqualink.net/devices.json` | Devices on the account. |
| Status | `GET https://prod.zodiac-io.com/devices/v1/{serial}/shadow` | The robot's reported state. |
| Commands | WebSocket `wss://prod-socket.zodiac-io.com/devices` | `authorize`, then `setCleanerState` / `setCleaningMode`. |

**Commands.** Commands are queued and sent over one short WebSocket session: connect → authorize → wait for the robot's reported state → send each command and wait up to 8 seconds for the cloud to echo it → close. Nothing stays open. A status read follows 4 seconds later. If the authorize reply shows the robot isn't connected, nothing is sent and the page says the robot is offline: the cloud would otherwise accept and echo the command without the robot ever receiving it. Every command also has a 30-second hard limit covering login, connection and sending, after which it gives up and reports that the robot may be offline.

**Online/offline.** The cloud reports the robot's own connection in `state.reported.aws.status` (`connected` when online) and when it last checked in, in `aws.timestamp`. While it isn't connected, the driver shows **Offline** and treats the robot as not cleaning, whatever its last reported state was.

| Action | Message | Field in `equipment.robot` |
|---|---|---|
| Start / stop | `setCleanerState` | `state`: 1 start, 0 stop |
| Mode | `setCleaningMode` | `prCyc`: 0 Waterline Only, 1 Floor Only, 2 Smart Floor & Walls, 3 Floor & Walls |
| Extra time | `setCleaningMode` | `stepper`: extra minutes, followed by a message clearing it (as the app does) |

**Status fields read:** `state`, `prCyc`, `cycleStartTime`, `durations` (`waterTim`, `quickTim`, `smartTim`, `deepTim`, `firstSmartTim`), `stepper`, `stepperAdjTime`, `canister`, `errorState`, `totalHours`, `sensors.sns_1`. Time remaining = `cycleStartTime` + (mode duration + `stepper`) − now. Before the robot has learned its Smart cycle, `smartTim` is 0 and `firstSmartTim` is used.

**Page ↔ driver.** The page (`www/ui/index.html`, declared via `web_view_url` and `mobile_web_view_enabled`) uses the UI Button proxy's JavaScript API. It sends commands with `C4.sendCommand(cmd, params, false, true)`, which reaches the driver's `UIRequest()` and returns the new status, and it also receives status pushes through `C4:SendDataToUI`, as one `<pool_robot>` element holding a JSON object. The driver opens the page as `index.html?d=<device id>` and includes the same id in each status, so the page ignores pushes from any other Pool Robot driver.

**Button start-up.** The UI Button proxy ignores the page address and icon if they arrive before it's ready, so the driver sends them at start-up, again after 3 and 20 seconds, and whenever the proxy asks (`GET_URL` / `REFRESH`). The icon is otherwise sent only when the robot starts or stops. The page is self-contained (inline CSS/JS) and written for older touchscreen browsers (ES5, no CSS variables or grid).

**Look.** The page follows the Control4 X4 app's style: neutral, flat cards and inverted colours for the selected option, in matching dark and light themes.

**Fits without scrolling.** The page never scrolls. Phones get a compact one-column layout with the ring beside the Start/Stop button, and short screens get a tighter version of the two-column layout. If the content is still taller than the screen (because of the app's own bars, a very small phone, or landscape on a phone), the page scales itself down to fit and refits on rotation or resize.

**Previewing the page.** Open `www/ui/index.html` in any browser (add `?theme=light` or `?theme=dark` to pick a theme). With no controller present it runs in preview mode with sample data and simulated commands.

## Troubleshooting

Set **Debug Mode** to `Print` and open the **Lua** tab in Composer.

| Symptom | Likely cause and fix |
|---|---|
| Tapping the icon doesn't open a page | OS older than 3.1.3, or an outdated Control4 app on the phone. Also refresh Navigators after upgrading. |
| Page stays on "Connecting..." while Composer shows the driver working | The page isn't receiving the driver's status. Select the driver in Composer, open the **Lua** tab and watch the output while you open the page (Debug Mode isn't needed). `[Pool Robot] panel request via Navigator: GetStatus` means the page reaches the driver; `[Pool Robot panel] panel start \| C4 api present` means Navigator's bridge exists on that device; `first ... payload type=... starts: ...` shows the format Navigator uses; `unrecognised ... payload` appears only for a format the page doesn't handle yet. Send those lines to whoever maintains the driver. |
| Page says "Finish setup in Composer" | Email, password or robot isn't set. |
| `Login failed (401/403)` | Wrong credentials; check them in the iAquaLink app. |
| "The robot is offline" | iAquaLink reports the robot as disconnected. Check that it's in the pool, powered on and connected in the iAquaLink app. The warning clears by itself once the robot reconnects. |
| "Robot didn't respond - it may be offline" | The command got no answer within 30 seconds (login, connection or the robot itself). |
| "Command sent but not confirmed" | The cloud didn't echo the command within 8 seconds. Check the iAquaLink app; the status refresh 4 seconds later shows what the robot actually did. |
| "iAquaLink rejected the connection" | The session expired. The driver logs in again on the next try. |
| Mode or time changes don't take effect | Your robot may not be VR-family, or may only accept changes in certain states. Look for `ws message` lines in the log. |
| Time remaining looks wrong | The controller's clock is used for the countdown; check its time zone and time sync. |

## Known limitations

- **Unofficial API:** a change on Zodiac's side can break the driver.
- **Robot families:** only the `vr` command set is implemented.
- **Mode codes and the stepper** come from community captures of VR robots (RA 65xx iQ, VRX iQ+) and haven't been confirmed on every model.
- **Error codes** are shown as numbers; their meanings aren't documented.
- **The "VR" exclusion matches device names**, not types. Edit `EXCLUDED_DEVICE_NAMES` in `driver.lua` to change it.
- **Appears under Comfort, not Pools.** Control4 lists only Pool-type drivers under Pools, and Experience buttons can only go in the Listen, Watch, Security and Comfort menus. Showing the robot under Pools would mean adding a second, Pool-type connection that uses Control4's standard pool controls instead of this page.
- The page can't show anything the robot doesn't report, so values like temperature appear as `--` on models that don't send them.

## Security notes

- The password is stored as a Composer password property and sent only to the Zodiac login endpoint over TLS.
- Session tokens are kept in memory only.
- The device-list request passes the session token as a URL query parameter, as that endpoint expects. Anything logging full URLs may capture it.
- `API_KEY` in `driver.lua` is the public application key embedded in the iAquaLink app, not an account secret.
- The web page receives status only; credentials never reach it.

## Package contents

```
PoolRobotButton.c4z
├── driver.xml              Proxy, web view, commands, properties, events
├── driver.lua              Driver logic
├── dkjson.lua              JSON library (MIT, David Kolf)
└── www/
    ├── ui/index.html       The control page (self-contained)
    ├── documentation.rtf   Composer documentation tab
    └── icons/              Composer icons + app icons (default/selected)
```

### Repository layout

```
PoolRobotButton.c4z           Ready-to-install driver (built from PoolRobotButton/)
PoolRobotButton/              Driver source (the files that go in the .c4z)
├── icons/source/             Colour originals the navigation icons are made from
└── tools/make_icons.py       Rebuilds every icon size from icons/source/
docs/screenshots/             Images used in this README
```

**Building the .c4z.** From `PoolRobotButton/`, run:

```
zip -X -r ../PoolRobotButton.c4z driver.xml driver.lua dkjson.lua www -x "www/icons-old/*"
```

**Icons.** The navigation icons are the original robot photo renders with the colour and the OFF/CLEANING text removed, re-centred on a square canvas. Idle and cleaning use the same crop and scale so the robot doesn't shift between states. The colour originals are in `icons/source/`. To regenerate every size in `www/icons/`, run `python3 tools/make_icons.py` (needs Pillow).

The `icons/` source artwork, `tools/` and `www/icons-old/` in the repo aren't included in the package.

## Version history

| Version | Changes |
|---|---|
| 18 | New **Temperature Units** setting (Fahrenheit by default, or Celsius) for the water temperature on the page. The robot reports °C; the page converts it. |
| 17 | When the robot is offline, Start and other commands now stop straight away with "The robot is offline" instead of staying on "Starting...", and the page shows **Offline** with when the robot was last seen. Every command has a 30-second hard limit. Fixed a bug that left every command after the first one stuck (Control4's `KillTimer` returns 0, not nil). Start-up calls moved into `OnDriverLateInit`, as Control4 requires. New `ROBOT_ONLINE` variable. |
| 16 | Fix for the page staying on "Connecting..." (the same issue found in the Hatch Rest driver). The page now reads the driver's status in every form Navigator may deliver it: plain XML, XML escaped once or twice, numeric escapes, a JSON-quoted string, an object, or the direct return value of the command. Added diagnostics to the Lua log (see Troubleshooting). |
| 15 | Navigator reliability fixes, matching the Hatch Rest driver: the page address and icon are re-sent 3 and 20 seconds after start-up and when the proxy asks for them, so a Navigator no longer misses them. Page commands now go through `UIRequest`, and parameters are accepted in every form Navigators send them, so changing the cleaning mode from the page works on every Navigator. Each page only accepts status from its own driver. The icon is sent only when the state changes. |
| 14 | Rebuilt as an Experience driver with a control page: live status and countdown, start/stop, cleaning mode, extra cleaning time. The page follows the X4 look with dark and light themes (**UI Theme** property), fits any screen without scrolling, and is built to load in the app away from home. New commands (Toggle Cleaning, Set Cleaning Mode, Add/Reduce Time, Set Extra Time, Refresh Status), events (Cleaning Started/Stopped, Robot Error), variables and status properties. Commands now go through a queued WebSocket session. Tapping the icon opens the page instead of toggling. Navigation icons are now black and white, without the OFF/CLEANING text. |
| 13 | Added the **Canister** property and the **Canister Full** / **Canister Emptied** events. |
| 12 | Proxy defaults to "Pool Robot"; Composer uses the robot icons. |
| 11 | **Robot** dropdown from the account, **Refresh Robot List**, "VR" name filter. |
| 10 | Status polling, idle/cleaning icon states, **Current State**. |
| 7 | Initial start/stop over the WebSocket API with a tap-to-toggle button. |
