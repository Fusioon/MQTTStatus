# AGENTS.md

Guidance for coding agents working in this repository.

## What this is

MQTTStatus publishes the PC's state to an MQTT broker as a **Home Assistant device**
(MQTT discovery) and accepts commands back from Home Assistant. It is written in
[Beef](https://www.beeflang.org/) and targets **Linux (systemd)** and **Windows**.

It is split into two processes because the system service cannot touch the user's desktop session:

| Project | Runs as | Role |
|---|---|---|
| `MQTTStatus` (root, `src/`) | System service (systemd unit / Windows service) | Owns the MQTT connection, publishes discovery and sensor state, tracks login/lock/shutdown via logind (Linux) or WTS (Windows) |
| `MQTTCompanion` (`MQTTCompanion/`) | Per-user GUI or background app (autostart) | Does session-level work: monitor powersave, workstation lock, media keys (MPRIS), volume (PulseAudio / Core Audio), desktop notifications, monitor DPMS detection |
| `MQTTCommon` (`MQTTCommon/`) | Library used by both | IPC, logging, TOML parser/writer, JSON writer, OS bindings |

The two processes talk over IPC: a Unix domain socket on Linux and a named pipe (`\\.\pipe\FU_MQTTStatus`) on Windows.

## Layout

```
BeefSpace.toml            Workspace: MQTTStatus + MQTTCommon (defines WITH_KDE)
BeefProj.toml             Service project (links paho-mqtt3c from libs/)
src/
  Program.bf              CLI parsing, log rotation, config load, platform dispatch
  Config.bf               TOML config model ([Connection], [Device], [Logging])
  MQTTHandler.bf          Wrapper over paho MQTTClient (connect/retry, publish, delivery tokens)
  MQTTComponents.bf       HA entity types: Sensor, Button, Notify, Text, Number<T>
  PahoMQTT.bf             Raw paho.mqtt.c bindings
  Platforms/PlatformOS.bf Shared main loop, component registration, discovery, IPC dispatch
  Platforms/PlatformLinux.bf / PlatformWin32.bf
assets/systemd.service    Unit template ({0}=exe path, {1}=working dir), embedded via Compiler.ReadText
MQTTCompanion/
  BeefSpace.toml          Separate workspace: MQTTCompanion + ../MQTTCommon
  src/Program.bf          CLI (--install/--uninstall, platform-specific args)
  src/Platform/PlatformOS.bf    Main loop + eClientCommand dispatch
  src/Platform/Linux/     MonitorDPMS (Wayland DPMS protocols), KeychronK4HE (keyboard backlight over VIA raw HID),
                          KWin script installer, path helpers
  src/Platform/Win32/     COM helpers, AudioManager, ToastNotifier
  assets/                 autostart.desktop, KWin script (kwin.main.js, kwin.metadata.json)
MQTTCommon/src/
  IPCManager.bf           IpcServerBase/IpcClientBase + Win32 pipe and Unix socket implementations
  Companion_IPCCommands.bf  The IPC protocol (eClientCommand / eServerCommand)
  Log.bf                  Logging (levels, callbacks, caller path)
  LinuxBindings.bf        sd-bus (libsystemd), PulseAudio, libc bindings
  WindowsBindings.bf      Win32 API bindings
  toml/                   Own TOML implementation (namespace Fusion.TOML)
libs/                     Prebuilt paho-mqtt3c (linux .so, win32 static .lib)
```

## Building

The Beef toolchain is `BeefBuild`, and on this machine it is at `/home/fuison/bin/BeefBuild`.
**There are two workspaces**, so build each one separately:

```sh
# Service (MQTTStatus + MQTTCommon) -> dist/linux64/MQTTStatus_d
BeefBuild -workspace=.

# Companion (MQTTCompanion + MQTTCommon) -> dist/linux64/MQTTCompanion_d
BeefBuild -workspace=MQTTCompanion

# Release
BeefBuild -workspace=. -config=Release
```

- Outputs go to `dist/linux64/` or `dist/win32/`. Intermediates go to `build/`. Both folders are gitignored.
- The Linux service build copies `libs/linux/x64/libpaho-mqtt3c.so.1` next to the binary.
- There is no test suite. Treat "both workspaces compile with no errors" as the minimum check after a change.
- A change to `MQTTCommon` affects both workspaces, so rebuild both.
- Windows builds have not been checked from Linux. Do not claim a Windows change compiles unless it was actually built on Windows.

## Running

Service (`MQTTStatus`):
- `--install`: writes `<exe dir>/MQTTStatus.config.toml`. It keeps the values of any existing config. `--force` overwrites the config with defaults. It then installs the systemd unit at `/etc/systemd/system/MQTTStatus.service` (needs root) or the Windows service.
- `--uninstall`: removes the service.
- `--service`: the flag the service manager starts it with. It turns off timestamps and the file log, because journald takes care of those.
- `--debug`: attaches the debugger log sink.
- Without `--service`, logs rotate in `<exe dir>/logs/` (`MQTTStatus.latest.log`, `.0` to `.9`).

Companion (`MQTTCompanion`):
- `--install` / `--uninstall`: creates or removes the autostart entry (`~/.config/autostart/MQTTCompanion.desktop` on Linux, Run-at-start on Windows).
- Linux: `--ipc-path <dir>` sets the directory that holds `mqttstatus.sock`.

IPC socket location (Linux): the service uses `$RUNTIME_DIRECTORY/mqttstatus.sock`, and systemd sets that directory to `/run/MQTTStatus`. If the variable is unset, both sides fall back to `/tmp/mqttstatus.sock`. That fallback lets you run both processes locally, without systemd.

## Architecture notes

**Service main loop** (`PlatformOS.Run`, [src/Platforms/PlatformOS.bf](src/Platforms/PlatformOS.bf)):
1. Build the MQTT credentials from the config: none, user/password, or `BinaryPwdPath` (raw bytes read from a file).
2. Register the will message: `offline` on `{ClientId}/availability`, retained. Then register the `MQTTComponent`s. `GenerateComponentsString` derives each component's topic as `{ClientId}/{kind}/{camelCaseName}` and writes its HA discovery JSON, which includes `availability_topic`. Build the topic → component subscription map once, at this point, never per connect.
3. On every (re)connect:
   - Renew the subscriptions, including `homeassistant/status`.
   - Publish the discovery config to `homeassistant/device/{ClientId}/config`, retained.
   - Publish `online` to the availability topic, retained.
   - Call `RepublishComponentStates()`, because the broker may have lost every message.
   - Re-query the current state.

   When Home Assistant's birth message (`homeassistant/status` = `online`) arrives, do the same through the `_haBirthReceived` flag. The resend happens on the main loop, because blocking on `WaitToken` inside a paho callback would deadlock.
4. Loop: platform `Update`, drain IPC messages into `HandleServerCommand`, `mqtt.Update` (reconnect with exponential backoff using `RetryDelayStart`/`Max`/`Mult`), then publish the dirty components.
5. Shutdown sets `_running = false`. The loop then runs one final iteration so that a `Shutdown` event (`System State = off`) still gets published. After that it publishes `offline` to the availability topic. It has to, because a clean disconnect does not trigger the will.

**State flow:** OS event → `SendEvent(EPlatformEvent)` → `onEvent` handler sets a `MQTTSensor.Value` → `MarkComponentDirty` → published on the main loop. `MQTTPublishComponent` waits up to 1s for each delivery token and retries up to 4 times.

**Commands from HA:** an MQTT message arrives on a subscribed topic → `component.Receive` → a lambda calls `SendClientCommand(eClientCommand)` → IPC → the companion's `HandleClientCommand`.

**IPC protocol** ([MQTTCommon/src/Companion_IPCCommands.bf](MQTTCommon/src/Companion_IPCCommands.bf)): text lines terminated by `\n`, in the form `cmd|arg|arg`.
- `eClientCommand`: service → companion.
- `eServerCommand`: companion → service. Examples: `audio_volume_changed|N`, `monitor_state|true`.

To add a command:
1. Add the string constant.
2. Add the enum case.
3. Add the matching `TryParse` and `ToMessage` branches.
4. Handle the command on the receiving side. On the companion this usually means a new abstract method in [MQTTCompanion/src/Platform/PlatformOS.bf](MQTTCompanion/src/Platform/PlatformOS.bf), implemented for both Linux and Win32.

**Adding an HA entity:** create it in `PlatformOS.Run` with `AddComponent(.. new MQTTXxx("Display Name"))`. The display name sets the topic and the `unique_id`, so renaming an entity changes its identity in Home Assistant.

**Linux specifics:**
- The service uses the **system** bus through sd-bus: logind `PrepareForShutdown` with an inhibitor lock, and `seat0` ActiveSession for login/logout.
- The companion uses the **user** bus: MPRIS, `org.freedesktop.Notifications`. It also uses PulseAudio for volume and `MonitorDPMS` (KDE `org_kde_kwin_dpms` or wlroots output-power protocol) for monitor on/off.
- Optional libraries expose `IsAvailable`. Code should degrade gracefully when one is missing, not fail.
- `KeychronK4HE` turns the keyboard's RGB Matrix brightness to 0 when the monitors turn off and restores it when they come back on. It does this from the `MonitorDPMS.sOnMonitorPowerChange` handler in the companion.
  - It finds the device by scanning `/sys/class/hidraw` for vendor `3434`, product `0e40` (or `d030`, the Keychron Link receiver), plus a report descriptor that starts with usage page `0xFF60`. It opens the device for each operation.
  - VIA commands are `0x07` (set) and `0x08` (get), on channel 3 (RGB Matrix), value 1 (brightness).
  - Never send VIA save (`0x09`). That writes EEPROM.
  - The firmware's brightness rescaling loses 1 per write. `RestoreBrightness` corrects for that, so don't simplify it to a single write.
- The KWin script path (`WITH_KDE`) is the older way of detecting monitor power. Its own comments say the output power events stopped working after Plasma 6.6.

## Beef conventions used here

- Files indent with **tabs**. Use file-scoped `namespace X;`.
- Wrap whole platform-specific files in `#if BF_PLATFORM_LINUX` / `#if BF_PLATFORM_WINDOWS` ... `#endif`. Keep shared code free of OS calls.
- Memory is manual:
  - Use `scope` for stack and local lifetimes, `append` for members allocated inline, and `new` together with a `~ delete _` destructor on the field.
  - `ClearAndDeleteItems!` and `DeleteKeysAndValues!` free containers that own their items.
  - Every `new` needs a matching delete. Debug builds report leaks.
- Report errors with `Result<T>` / `Result<T, E>` together with `Try!`, `case .Err(let err)`, or `.IgnoreError()`. Log failures with `Log.Error(scope $"... ({err})")`. Do not use exceptions.
- Lock shared state with `System.Threading.Monitor` (`using (_monitor.Enter())`). Callbacks from paho run on its own thread, so anything they touch needs that protection.
- Write FFI with `[CLink]` / `[Import("lib.so"), LinkName("sym")]` `static extern`. Put new bindings in `LinuxBindings.bf` / `WindowsBindings.bf`, not in feature files.
- Embed assets at compile time with `Compiler.ReadText("assets/...")` and fill in the `{0}`/`{1}` placeholders with `AppendF`.

## Gotchas

- **`.gitignore` contains `*.toml`.** Tracked `BeefProj.toml` and `BeefSpace.toml` files still update normally, but git ignores any *new* `.toml` file, such as the project file for a new Beef project. Add those with `git add -f`.
- `*.config.toml` files next to the binaries hold real broker credentials. Never commit them, print them, or copy them into docs or tests.
- `BeefSpace_User.toml`, `recovery/`, `build/` and `dist/` are local IDE or build state. Do not edit or commit them.
- **The Win32 IPC side lags behind the Linux refactor.** `Win32_IPCServer` and `Win32_IPCClient` in `IPCManager.bf` still override an `Update()` method that the base classes have commented out, and they do not implement `ReadWait`. Expect the Windows build to need fixing before it compiles.
- `README.md` still calls the project a "Win32 service". Linux is now the more active target.
