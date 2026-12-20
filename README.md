# MQTTStatus

Publishes your PC's state to an MQTT broker as a [Home Assistant](https://www.home-assistant.io/) device and lets Home Assistant control it.
It works on **Linux** (systemd) and **Windows**. Home Assistant finds the device on its own through [MQTT discovery](https://www.home-assistant.io/integrations/mqtt/#mqtt-discovery), so you don't need to write any YAML.

## Features

**Sensors**
- **System State**: `on` / `off`. Set to `off` on shutdown when `ShutdownOnExit` is enabled. Once the service stops, the device goes unavailable (see [Availability](#availability)), so Home Assistant then shows `unavailable` instead.
- **Current User**: the logged-in user's name, `locked`, or `none`.
- **Monitor State**: `on` / `off`. Follows the display power saver (DPMS).
- **Volume**: the current output volume, 0–100. You can also set it from Home Assistant.

**Controls**
- Monitor Powersave: turns the displays off.
- Lock Workstation.
- Media Next, Media Prev, and Media Stop. On Linux these go through MPRIS.
- Toggle Mute.
- Notifications: shows a desktop notification.

## How it works

MQTTStatus runs as two programs:

| Program | Runs as | Does |
|---|---|---|
| `MQTTStatus` | System service | Holds the MQTT connection and tracks power and login state |
| `MQTTCompanion` | Background app in the user's session | Controls monitors, locking, media, audio and notifications, and reports monitor and volume changes |

The two talk over a local IPC channel: a Unix socket on Linux and a named pipe on Windows.
The service runs and publishes state without the companion, but the session features need the companion to be running.

### Platform support

| | Linux | Windows |
|---|---|---|
| Power / shutdown | logind | Service control events |
| Login / logout | logind | WTS session events |
| Lock / unlock | — | WTS session events |
| Monitor state | Wayland: KDE Plasma (KWin) and wlroots compositors (Sway, Hyprland, …) | Power setting notifications |
| Volume | PulseAudio / PipeWire-Pulse | Core Audio |
| Media keys | MPRIS (D-Bus) | Media key input |
| Notifications | `org.freedesktop.Notifications` | Toast notifications |

Linux monitor detection does not support GNOME or X11 sessions.

### Keyboard backlight (Linux, Keychron K4 HE)

When the monitors turn off, the companion switches off the RGB backlight of a connected **Keychron K4 HE**. When the monitors come back on, it restores the previous brightness.
- The driver uses the keyboard's VIA raw HID interface. It works over USB and through the Keychron Link 2.4 GHz receiver.
- Nothing is saved to the keyboard. If the companion exits while the backlight is off, it switches the backlight back on first.
- If you turn the backlight on yourself while the monitors are off, the companion leaves it on.

Your user needs read/write access to the keyboard's `hidraw` device. Add a udev rule, for example `/etc/udev/rules.d/99-keychron.rules`:

```
KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3434", ATTRS{idProduct}=="0e40", MODE="0660", TAG+="uaccess"
KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3434", ATTRS{idProduct}=="d030", MODE="0660", TAG+="uaccess"
```

Then run `sudo udevadm control --reload && sudo udevadm trigger` and replug the keyboard.

## Installation

### Linux

```sh
# 1. Create the config next to the binary and install the systemd unit (needs root)
sudo ./MQTTStatus --install
#    then edit MQTTStatus.config.toml (see "Configuration" below)

# 2. Enable and start the service
sudo systemctl daemon-reload
sudo systemctl enable --now MQTTStatus

# 3. As your desktop user: add the companion to autostart, then start it
./MQTTCompanion --install
./MQTTCompanion --ipc-path /run/MQTTStatus
```

The unit runs as a `DynamicUser` and creates its IPC socket at `/run/MQTTStatus/mqttstatus.sock`. Members of the `users` group can open it.
To read the service logs, run `journalctl -u MQTTStatus`.

`--uninstall` removes the unit or the autostart entry, depending on which program you run it with.

### Windows

1. From an elevated prompt, run `MQTTStatus_x64.exe --install`. This creates the config next to the exe and registers the Windows service.
2. Edit `MQTTStatus_x64.exe.config.toml`, then start the service.
3. As your user, run `MQTTCompanion.exe --install` to add it to the "Run at startup" list, then start it.

### Command-line options

| Program | Option | Effect |
|---|---|---|
| MQTTStatus | `--install` | Writes the config (keeps existing values) and installs the service |
| MQTTStatus | `--force` | With `--install`: overwrites the config with default values |
| MQTTStatus | `--uninstall` | Removes the service |
| MQTTStatus | `--debug` | Adds extra (debugger) log output |
| MQTTStatus | `--service` | Used by the service manager. Disables the file log |
| MQTTCompanion | `--install` / `--uninstall` | Adds or removes the companion from autostart |
| MQTTCompanion | `--ipc-path <dir>` | Linux: the directory that contains `mqttstatus.sock` (default: `/tmp`) |

When MQTTStatus runs without `--service`, it writes logs to `logs/` next to the executable. It keeps the last 10 runs.

## Configuration

The config file is TOML and lives next to the executable: `MQTTStatus.config.toml` on Linux, `MQTTStatus_x64.exe.config.toml` on Windows.

```toml
[Connection]
Address = "mqtt://192.168.1.10:1883"
Username = "user"
Password = "secret"
# BinaryPwdPath = "/path/to/password.bin"   # optional: read the password as raw bytes from a file
RetryDelayStart = 2000     # ms before the first reconnect attempt
RetryDelayMax = 45000      # upper bound for the reconnect delay, ms
RetryDelayMult = 1.5       # backoff multiplier

[Device]
ClientId = "MY_PC"         # MQTT client id; also the topic prefix and HA device identifier
DeviceName = "My PC"       # name shown in Home Assistant
ShutdownOnExit = false     # publish System State = off when the service stops

[Logging]
LogLevel = 0               # 0 Trace, 1 Info, 2 Success, 3 Warning, 4 Error, 5 Fatal
LogCallerPathMinLevel = 4  # include source location for messages at this level or above
```

If both `Username` and `Password` are empty, MQTTStatus connects without authentication.

### Topics

- Discovery: `homeassistant/device/<ClientId>/config`
- Entities: `<ClientId>/<kind>/<name>`. For example, the Monitor State sensor publishes to `<ClientId>/sensor/monitor_State` and the Lock Workstation button listens on `<ClientId>/button/lock_Workstation`.
- The Volume entity has two topics: it publishes to `<ClientId>/number/volume/get` and listens on `<ClientId>/number/volume/set`.
- Availability: `<ClientId>/availability`, either `online` or `offline`. This message is retained.

### Availability

Every entity is tied to `<ClientId>/availability`. When this topic says `offline`, Home Assistant shows all of the device's entities as **unavailable**.

| Event | What happens |
|---|---|
| Service connects or reconnects | Publishes `online` |
| Service stops cleanly | Publishes `offline` before it disconnects |
| Crash, power loss or network failure | The broker publishes `offline` itself. The service registers this as its MQTT "last will" message |

If you have automations that check for System State `off`, also check for the `unavailable` state.

### Home Assistant and broker restarts

The discovery config is retained, so Home Assistant finds the device again after it restarts.
MQTTStatus also listens on `homeassistant/status`. When Home Assistant reports `online`, MQTTStatus sends the discovery config, availability and all current states again.

## Building

You need the [Beef](https://www.beeflang.org/#releases) toolchain.
Prebuilt [paho.mqtt.c](https://github.com/eclipse-paho/paho.mqtt.c) libraries are in `libs/`.

The service and the companion are separate Beef workspaces, so build each one:

```sh
BeefBuild -workspace=.                 -config=Release   # MQTTStatus
BeefBuild -workspace=MQTTCompanion     -config=Release   # MQTTCompanion
```

The binaries end up in `dist/linux64/` or `dist/win32/`.

On Linux, the binaries load these libraries at runtime: `libsystemd`, `libpulse` and `libwayland-client`. If PulseAudio or Wayland is missing, the matching features turn off.

## Dependencies

- [paho.mqtt.c](https://github.com/eclipse-paho/paho.mqtt.c)
- [Beef](https://www.beeflang.org/#releases)

### Written in [BeefLang](https://www.beeflang.org/)
