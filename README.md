# Bluetooth HID Watchdog for Linux

A small, conservative user-space reliability helper for Bluetooth HID devices on Linux.

This project was created after debugging a reproducible issue with an **Ajazz AK820 Pro** Bluetooth keyboard on Kubuntu: the keyboard could appear as paired, trusted, and connected in BlueZ, while Linux did not have a working HID/input device for it. From the user's perspective, the device was "connected" but did not type.

The original case involved an Ajazz AK820 Pro keyboard, but the final watchdog logic is intentionally more generic: it looks for paired and connected Bluetooth HID devices that expose a HID service but do not have a corresponding kernel HID input device, then performs a bounded reconnect to rebuild the session.

## Status

Experimental user-space workaround.

This is **not** an official Ubuntu, Canonical, BlueZ, or kernel component. It is a practical recovery tool for a specific class of Bluetooth HID failures observed on Linux.

Use it only if you understand what it does and can review the shell scripts before running them.

## Problem Summary

Some Bluetooth HID devices can enter a state where:

- BlueZ reports the device as connected.
- The device is paired and trusted.
- The device exposes a HID service.
- No usable keyboard, mouse, or input device exists in the Linux input subsystem.
- Rebooting or manually disconnecting/reconnecting the device restores input temporarily.

This creates a misleading state:

```text
Bluetooth: connected
Input: missing
User experience: device is dead
```

In the original investigation, the problem appeared after suspend/resume cycles and after the keyboard's own idle sleep or fast auto-reconnect behavior.

## What This Project Does

The project provides:

| File | Purpose |
| --- | --- |
| `bt-hid-setup.sh` | One-shot installer and guided setup script. |
| `ble-hid-watchdog.sh` | Generic watchdog that detects connected Bluetooth HID devices without kernel input and reconnects them. |
| `bt-hid-kick.sh` | Manual rescue script for forcing a clean reconnect of a Bluetooth HID device. |
| `CLAUDE_INTERVENTION.md` | Case study of diagnosis, implementation, verification, and security hardening. |
| `CODEX_INTERVENTION.md` | Independent audit notes and review process. |
| `docs/upstream/KDE_BLUEDEVIL_PAIRING_REPORT.md` | Draft upstream report for KDE discovery/pairing coordination. |
| `docs/upstream/AJAZZ_AK820_PRO_LINUX_FIRMWARE_REPORT.md` | Firmware and Linux interoperability request for Ajazz. |

Depending on the final repository layout, additional logs or evidence files may be included under `docs/` or `logs/`.

## How the Watchdog Works

The watchdog runs as a user-level systemd service and periodically checks Bluetooth HID devices.

A device is considered a "zombie session" when all of the following are true:

1. BlueZ reports the device as `Connected: yes`.
2. BlueZ reports the device as `Paired: yes`.
3. The device declares a HID service UUID:
   - BLE HID-over-GATT: `00001812`
   - Classic Bluetooth HID: `00001124`
4. The kernel does **not** expose a matching HID input device with `HID_UNIQ=<device MAC>`.

When this condition is detected, the watchdog:

1. Waits briefly to avoid interrupting a device that is still initializing.
2. Disconnects the device with `bluetoothctl disconnect`.
3. Reconnects the device with `bluetoothctl connect`.
4. Checks again whether the kernel HID input device exists.
5. Applies retry limits and cooldowns to avoid endless reconnect loops.

## Safety Model

The implementation is intentionally conservative:

- It does not run as a persistent root daemon.
- The watchdog runs as a user-level systemd service.
- It only repairs paired and connected Bluetooth HID devices.
- It does not touch devices that are still mid-pairing.
- It supports an ignore list.
- It uses bounded reconnect attempts.
- It applies a cooldown after repeated failures.
- It does not send data to the network.
- It does not read personal files.
- It does not store credentials.
- It does not globally reset the Bluetooth service.
- Privileged changes are limited to installation-time setup and a pre-suspend hook.

The systemd user service is sandboxed with protections such as:

- `NoNewPrivileges=yes`
- `ProtectSystem=strict`
- `ProtectHome=read-only`
- `PrivateTmp=yes`
- `RestrictAddressFamilies=AF_UNIX AF_BLUETOOTH`
- `RestrictNamespaces=yes`
- `LockPersonality=yes`
- `MemoryDenyWriteExecute=yes`
- `ProtectKernelTunables=yes`
- `ProtectKernelModules=yes`
- `ProtectControlGroups=yes`
- `ProtectClock=yes`
- `SystemCallFilter=@system-service`

## Installation

Review the script first:

```bash
less bt-hid-setup.sh
```

Edit the configuration block near the top of `bt-hid-setup.sh`:

```bash
DEVICE_MAC=""
DEVICE_NAME=""
AVOID_MACS=""
```

For the original Ajazz AK820 Pro case, these values were deployment-specific and should not be reused blindly on another system.

Run the setup script as your normal user, not with `sudo`:

```bash
chmod +x bt-hid-setup.sh
./bt-hid-setup.sh
```

The script will ask for `sudo` only when it needs to install system files, such as:

- a pre-suspend hook under `/usr/lib/systemd/system-sleep/`
- a udev rule for the active Bluetooth adapter
- optionally, a global `btusb` fallback only if explicitly accepted

## First-Time Pairing

The setup script can guide first-time pairing.

General advice:

1. Close KDE/GNOME Bluetooth settings before pairing.
2. Put the device into pairing mode.
3. Keep the device awake during the pairing attempt.
4. Use the correct Bluetooth channel if the device supports multiple hosts.
5. Do not pair or remove channels already bonded to other computers.

On KDE Plasma, the installer temporarily pauses the Bluedevil KDED module
during this attended step and restores it afterward. This prevents Plasma
from retaining a competing discovery request. It also removes only cached
records for the selected keyboard that are explicitly `Paired: no`, which
cleans up an earlier canceled attempt without deleting a valid bond.

The pairing command is allowed to finish completely before trust or connect
is requested. A temporary BLE connection or resolved HID service is not
treated as success; the installer requires BlueZ to report `Paired: yes`.

For the Ajazz AK820 Pro, the tested channel procedure was:

```text
Fn+Q -> AK820 5.1-1
Fn+W -> AK820 5.1-2 (preferred/default)
Fn+E -> AK820 5.1-3

Select the intended Bluetooth channel.
Hold the same channel shortcut until its LED blinks fast.
Run the setup pairing flow.
```

The installer recognizes all three advertised names and prefers channel 2
(`Fn+W`).
If another known channel is already paired or is the one detected during
setup, it can adopt that identity instead. BLE addresses are learned during
the live scan rather than treated as permanent channel identifiers. Only the
selected channel is added to the managed reconnect list; managing all three
would make the watchdog
continually chase inactive keyboard slots.

## Manual Recovery

To manually recover a specific device:

```bash
./bt-hid-kick.sh AA:BB:CC:DD:EE:FF
```

Without an argument, the script uses the default configured MAC inside the file:

```bash
./bt-hid-kick.sh
```

The script disconnects and reconnects the target device, then checks whether the kernel HID input entry is back.

## Managed and Ignored Devices

The watchdog uses two optional configuration files:

```text
~/.config/bt-hid-watchdog.managed
~/.config/bt-hid-watchdog.ignore
```

### Managed list

Devices in the managed list may be reconnected when paired but disconnected. This is useful when a pre-suspend hook intentionally disconnects a flaky device before sleep.

Example:

```text
AA:BB:CC:DD:EE:FF
```

### Ignore list

Devices in the ignore list are never repaired or reconnected by the watchdog.

Example:

```text
AA:BB:CC:DD:EE:FF
```

Use this for devices that should never be touched automatically.

## Logs and Diagnostics

Check the watchdog status:

```bash
systemctl --user status ble-hid-watchdog.service
```

Follow the watchdog logs:

```bash
journalctl --user -u ble-hid-watchdog.service -f
```

Check whether a Bluetooth device is connected:

```bash
bluetoothctl info AA:BB:CC:DD:EE:FF
```

Check whether the kernel has a HID input entry for a MAC:

```bash
mac="AA:BB:CC:DD:EE:FF"
lc=$(tr 'A-Z' 'a-z' <<<"$mac")
grep -q "HID_UNIQ=$lc" /sys/bus/hid/devices/*/uevent && echo "HID present" || echo "HID missing"
```

Check input devices:

```bash
grep -Ei 'keyboard|mouse|hid|your-device-name' /proc/bus/input/devices
```

## Uninstall

Disable and remove the user service:

```bash
systemctl --user disable --now ble-hid-watchdog.service
rm -f ~/.config/systemd/user/ble-hid-watchdog.service
systemctl --user daemon-reload
```

Remove user files:

```bash
rm -rf ~/bt-hid-fix
rm -f ~/.config/bt-hid-watchdog.managed
rm -f ~/.config/bt-hid-watchdog.ignore
```

Remove installed system files, if present:

```bash
sudo rm -f /usr/lib/systemd/system-sleep/bt-hid-sleep-hook.sh
sudo rm -f /etc/udev/rules.d/50-bt-hid-no-autosuspend.rules
sudo rm -f /etc/modprobe.d/btusb-no-autosuspend.conf
sudo udevadm control --reload
```

A reboot may be useful after removing adapter power-management changes.

## Known Limitations

- This is a workaround, not a root-cause fix in BlueZ, the kernel, or device firmware.
- It relies on `bluetoothctl` output and Linux sysfs conventions.
- It may need adaptation across distributions or older BlueZ versions.
- The pairing flow is attended and may not handle every authorization timing edge case.
- Some devices may intentionally stay connected without exposing standard HID input.
- The watchdog should not be used as a substitute for upstream bug reporting.

## Original Case Study

The original investigation was performed on Kubuntu with an Ajazz AK820 Pro keyboard. The observed failure was:

```text
BlueZ: paired / trusted / connected
Kernel input: missing
Result: keyboard does not type
Recovery: deliberate disconnect + reconnect
```

The issue became reproducible after suspend/resume and idle reconnect scenarios. A deliberate rebuild of the Bluetooth session restored the HID input device without requiring a full reboot.

The case was investigated with an AI-assisted engineering workflow:

- Claude Code was used for live diagnosis, implementation, and verification.
- OpenAI Codex was used as an independent adversarial reviewer.
- Claims were checked against observable system state.
- Scripts were iterated after security and reliability findings.
- Privileged execution remained human-in-the-loop.

See:

- `CLAUDE_INTERVENTION.md`
- `CODEX_INTERVENTION.md`

## Why This May Be Useful

The underlying user experience is not limited to one keyboard:

```text
The desktop says the Bluetooth device is connected,
but the device does not actually work.
```

A desktop environment, distribution-level diagnostic tool, or upstream Bluetooth component could potentially detect the mismatch between Bluetooth transport state and kernel input state, then offer a safer recovery path or clearer diagnostic message.

This project is a proof of concept for that idea.

## Disclaimer

This project is provided as-is, without warranty.

It was created from a real debugging case and should be reviewed before use. It may disconnect and reconnect Bluetooth HID devices under specific conditions. Do not deploy it blindly on critical systems.

## Author

Diego Esparza  
Chile

This project was created as part of a practical Linux systems engineering investigation involving Bluetooth HID reliability, systemd user services, kernel input diagnostics, and AI-assisted software development.
