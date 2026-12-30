# Tick

A menu-bar time tracker for a self-hosted [solidtime](https://www.solidtime.io) server, with optional support for the 8-sided [Timeular](https://timeular.com) tracker. It works offline and syncs when the server is reachable. macOS 14 or later.

Tick is an independent project. It is not affiliated with or endorsed by solidtime or Timeular.

## Features

- Start, stop and resume timers from the menu bar, with a note prompt and note suggestions per project.
- Offline first: every action is saved locally and queued, then synced to solidtime when the server is reachable. Two Macs can track against the same account (see [Sync rules](#sync-rules)).
- Idle detection after sleep or screen lock.
- **Timeular tracker**: flip the cube to start a project, stand it upright to stop. See [Timeular tracker](#timeular-tracker).

## Install on a Mac

Needs macOS 14 or later, and internet access for the first build (it downloads GRDB).

**1. Developer tools.** Skip if `swift --version` already works.

```sh
xcode-select --install
```

**2. Get the code.**

```sh
git clone https://github.com/danielemassaiu/solidtime-tick-timeular.git tick
cd tick
```

**3. Private certificate authority (only if your server uses one).** Tick uses the system trust store and never skips certificate validation. If your server's certificate comes from a private CA (for example Caddy's internal CA), trust that CA's root certificate first, for your user only (macOS asks for your password):

```sh
security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db /path/to/root.crt
```

**4. Build and install.**

```sh
scripts/build.sh
cp -R dist/Tick.app /Applications/
open /Applications/Tick.app
```

**5. Set up.** In the Settings window that opens:

1. **URL**: the address of your solidtime web UI, for example `https://solidtime.example.com`
2. **API token**: create one in the solidtime web UI under Profile → API tokens. Use a separate token per Mac so you can revoke one alone.
3. **Test Connection**, then **Save**.
4. Optionally turn on **Launch at login**.

The first setup needs the server to be reachable. After that Tick works offline.

## Update

Quit Tick, then in the repository:

```sh
git pull
scripts/build.sh
rm -rf /Applications/Tick.app && cp -R dist/Tick.app /Applications/
open /Applications/Tick.app
```

Entries and settings are kept. If macOS asks for Keychain access, choose **Always Allow**.

## Tests

```sh
scripts/test.sh             # unit tests, no server needed
```

## Using it

- Click a project to start. The timer starts immediately; type a note and click **Save** (or press Enter), or **Skip** (Esc). ⇧↩ adds a line. ↑↓ scroll through earlier notes and Tab or Enter takes one. With a note highlighted, ⌫ (or ✕) removes it from the suggestions on that Mac; time entries are not changed, and saving the same text again brings it back.
- **Open solidtime Dashboard** opens the web UI in your browser.
- While running, the menu bar shows a pill in the project's color with the elapsed time.
- **Resume Last** restarts the previous project and note.
- After 5 minutes or more of sleep or screen lock, Tick offers to stop the timer at the moment you left. This can be turned off in Settings, and only applies to timers started on that Mac.
- Billable follows the project's "billable by default" setting. Tasks and tags are not supported; values set in the web UI are left alone.

## Timeular tracker

Tick can use the 8-sided Timeular tracker (the Bluetooth LE "ZEI" cube) as a physical timer switch. It talks to the tracker directly over Bluetooth, without the Timeular app or account.

**Setup.** Open Settings → Timeular, put the tracker in pairing mode, and click **Pair Tracker**. macOS asks for Bluetooth permission the first time, and may show its own pairing prompt. Once the status says "Connected" (with the battery level), choose an action for each side:

| Setting | Effect when the side comes up |
| --- | --- |
| A project | Starts that project, with the same note prompt as the menu. Does nothing if that project is already running. |
| Stop timer | Stops the running timer. |
| Nothing | Ignored. |

Flip the tracker to see which side is which: the side that is up is marked **◀ up** in Settings. Standing the tracker upright, on no side, always stops the timer.

**Behaviour.**

- **Settle delay.** A flip only counts once the tracker has stayed on that side for the delay set under **Wait before acting** (default 2 seconds, 0 to 10; 0 acts immediately). Spinning the cube through several sides therefore starts nothing, and only the side it settles on does. The timer is still dated to the moment of the flip, so the delay costs no tracked time. The delay applies to the upright stop too.
- The side the tracker rests on when it connects is only noted, not acted on, so connecting never starts or stops a timer.
- A flip is only acted on while Tick is running and the tracker is connected. It is not replayed afterwards.
- Tick reconnects by itself after sleep, a Bluetooth reset or the tracker going out of range. A sleeping tracker reconnects when you flip it. Tick never forgets the pairing on its own; **Forget** removes it.
- Projects that are archived or no longer exist are ignored.

**How it works.** Tick reads two things from the tracker: the orientation (service `C7E70010-C847-11E6-8175-8C89A55D403C`, characteristic `C7E70012-…`, one byte: 1 to 8 for a side, 0 when upright) and the battery level. Everything the tracker reports goes through `SideMap` in `Sources/TickCore/TimeularSides.swift` (pure logic, unit tested) and `Sources/Tick/TimeularTracker.swift` (CoreBluetooth).

**Limits.**

- Tick only reads from the tracker. It does not control the tracker's RGB LED: the tracker has more writable characteristics, but their meaning is not documented, and Tick does not write to them.
- Only the original 8-sided tracker has been tried. Behaviour on other Timeular hardware is unknown.
- The protocol was worked out from public projects and by looking at the device, not from official documentation, and could change with new firmware.

## Sync rules

The local database is what you see. Changes are queued and replayed in order. A sync runs after every action, on wake, on network changes, every 5 minutes, and on **Sync Now**.

- One running timer: if both Macs started one offline, **the later start keeps running** and the earlier one ends where the later one begins.
- Finished entries that overlap because of offline tracking are trimmed the same way: the earlier entry ends where the later one starts. If a short entry sits **inside** a long one, the long one ends where the short one starts, and its remaining time is **not** recreated. The menu shows a notice for every trim, so you can fix it in the web UI.
- If both Macs stopped the same timer, the earlier stop wins.
- Edits made elsewhere (web UI, other Mac) win, unless this Mac has an unsent change to the same field.
- Overlaps you create on purpose in the web UI are not touched.
- A change the server refuses appears under **Refused Changes**, where you can retry or discard it. It is not retried automatically.

## Troubleshooting

**"The certificate for this server is invalid"**
If your server uses a private CA, trust its root certificate (step 3 above). Tick never skips certificate validation and refuses plain `http://`.

**macOS asks for Keychain access after a rebuild**
The default ad-hoc signature changes on each build. Choose *Always Allow*, or build with a certificate of your own: `CODESIGN_IDENTITY="Apple Development: …" scripts/build.sh`.

**Always "Offline"**
Check that your server address resolves and loads in Safari. If macOS asked about local network access, allow it under System Settings → Privacy & Security → Local Network.

**"The server rejected the API token"**
Create a new token and save it in Settings. Queued changes are kept.

**Build errors such as "redefinition of module 'SwiftBridging'" or undefined `PackageDescription` symbols**
These come from stale files in an upgraded Command Line Tools install. The scripts work around them, so build with `scripts/build.sh` rather than `swift build`. To fix the install itself, reinstall the Command Line Tools or install Xcode.

**The Timeular does not pair or keeps disconnecting**
Check that Tick has Bluetooth access (System Settings → Privacy & Security → Bluetooth) and that the tracker is in pairing mode. Settings shows why macOS dropped the connection. If it stays "Waiting for the tracker…", flip it to wake it. Connection events are logged: `log show --last 1h --predicate 'subsystem == "local.tick"'`. If the tracker lost its pairing (for example after a reset or use with another app), choose **Forget**, remove it in System Settings → Bluetooth, and pair again.

**Launch at login does not stick**
Run the copy in `/Applications` and check System Settings → General → Login Items.

**Start over**
Quit Tick and delete `~/Library/Application Support/Tick` (this loses unsynced changes). The token is in Keychain Access under `local.tick.api-token`.

## Testing against a real server

`LiveServerTests` **creates and deletes time entries**, so use only a throwaway install, seeded with at least one client, 16 or more projects, and at least one billable project.

```sh
TICK_LIVE_URL=http://localhost:18080 TICK_LIVE_TOKEN=… scripts/test.sh --filter LiveServer
```

## Layout

| Path | Contents |
| --- | --- |
| `Sources/TickCore/TimerController.swift` | The only code that starts or stops timers |
| `Sources/TickCore/SyncEngine.swift` | Outbox replay and retries |
| `Sources/TickCore/Reconciler.swift` | Merging and the two-Mac rules |
| `Sources/TickCore/APIClient.swift` | Protocol; `SolidtimeAPIClient` is the real one |
| `Sources/TickCore/TimeularSides.swift` | Side-to-action mapping and flip decisions |
| `Sources/Tick/TimeularTracker.swift` | Bluetooth connection to the Timeular |
| `Sources/Tick/` | Menu, prompts, settings, idle detection |
