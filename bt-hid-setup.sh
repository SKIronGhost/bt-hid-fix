#!/bin/bash
# ==========================================================================
# bt-hid-setup.sh — Bluetooth HID reliability service for Linux
#
# Recreates what Windows/macOS do internally for Bluetooth input devices
# whose firmware botches fast reconnects: the device stays "Connected: yes"
# in BlueZ but stops sending input, because it answers ATT 0x0E "Unlikely
# Error" to HID-over-GATT reads and BlueZ treats that transient error as
# permanent (https://github.com/bluez/bluez/issues/1911).
#
# What it installs on a clean system:
#   1. Generic HID watchdog (sandboxed systemd user service):
#        Pass A: repairs ANY paired Bluetooth input device stuck in the
#                connected-without-input state (disconnect+connect).
#        Pass B: reconnects devices listed in ~/.config/bt-hid-watchdog.managed
#                that are paired but disconnected (connect only, no repair).
#      Safety: 3 attempts then 10 min cooldown per device, per pass;
#      ignore list at ~/.config/bt-hid-watchdog.ignore.
#   2. Pre-suspend hook: cleanly disconnects the configured device(s)
#      before sleep. ALL recovery is owned by the watchdog.
#   3. USB autosuspend off for the ACTIVE Bluetooth adapter only (udev rule
#      for its VID:PID, resolved from hci0; global btusb option only as
#      fallback if the adapter cannot be identified).
#   4. Manual rescue script bt-hid-kick.sh.
# Plus: guided first-time pairing for the configured device.
#
# Usage: edit the CONFIGURATION block, then run as your NORMAL user (not
# root); it asks for sudo when needed. Idempotent: safe to re-run.
# ==========================================================================
set -u

# ========================= CONFIGURATION (edit me) ========================
# NOTE: the values below are ONE deployment's data (an Ajazz AK820 Pro).
# If you publish or share this script, blank them and keep only the comments.
#
# Leave empty for discovery. The AK820 may reuse or change random BLE
# addresses across resets/channels, so a previously observed MAC is not a
# reliable channel identifier.
DEVICE_MAC=""

# Known advertised channel names, in preference order.
# Format: advertised name|shortcut. Channel 2 (Fn+W) is preferred.
DEVICE_CHANNELS="AK820 5.1-2|Fn+W
AK820 5.1-1|Fn+Q
AK820 5.1-3|Fn+E"

# Advertised Bluetooth name of your device (used to find it while scanning).
DEVICE_NAME="AK820 5.1-2"

# Optional: MACs that must NEVER be paired from this machine, for example
# channels that are bonded to other computers. Do not list a DEVICE_CHANNELS
# entry here if this computer is allowed to use it.
# Space-separated; leave empty if not needed.
AVOID_MACS=""

# Pairing instructions shown when the device is not paired yet.
# Edit for your device's pairing procedure.
PAIRING_HELP="    1. Put the device in Bluetooth pairing mode for THIS computer's
       channel (AK820: Fn+Q = 5.1-1, Fn+W = 5.1-2 [preferred],
       Fn+E = 5.1-3; HOLD the selected shortcut until its light blinks fast).
    2. IMPORTANT: close any Bluetooth settings window (KDE/GNOME) first —
       a GUI scanning at the same time breaks pairing."
# ==========================================================================

FIXDIR="$HOME/bt-hid-fix"
USERUNIT_DIR="$HOME/.config/systemd/user"
MANAGED_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/bt-hid-watchdog.managed"

ok()   { printf '  [OK] %s\n' "$1"; }
info() { printf '  [..] %s\n' "$1"; }
warn() { printf '  [!!] %s\n' "$1"; }
die()  { printf '  [XX] %s\n' "$1"; exit 1; }

device_paired()    { [ -n "$DEVICE_MAC" ] && bluetoothctl info "$DEVICE_MAC" 2>/dev/null | grep -q "Paired: yes"; }
device_connected() { bluetoothctl info "$DEVICE_MAC" 2>/dev/null | grep -q "Connected: yes"; }
hid_present() {
    local mac_lc
    mac_lc=$(tr 'A-Z' 'a-z' <<<"$DEVICE_MAC")
    grep -q "HID_UNIQ=$mac_lc" /sys/bus/hid/devices/*/uevent 2>/dev/null
}

# KDE's Bluedevil module may keep a discovery client open even after
# `bluetoothctl scan off`.  Temporarily unloading only that KDED module keeps
# Plasma running while giving the attended pairing flow sole ownership of
# discovery.  Always restore it on exit if this script unloaded it.
BLUDEVIL_PAUSED=0
resume_bluedevil() {
    if [ "$BLUDEVIL_PAUSED" -eq 1 ]; then
        qdbus6 org.kde.kded6 /kded org.kde.kded6.loadModule bluedevil >/dev/null 2>&1 || true
        BLUDEVIL_PAUSED=0
    fi
}
pause_bluedevil() {
    command -v qdbus6 >/dev/null 2>&1 || return 0
    if qdbus6 org.kde.kded6 /kded org.kde.kded6.loadedModules 2>/dev/null | grep -qxF bluedevil; then
        if qdbus6 org.kde.kded6 /kded org.kde.kded6.unloadModule bluedevil >/dev/null 2>&1; then
            BLUDEVIL_PAUSED=1
            trap resume_bluedevil EXIT
            info "temporarily paused KDE Bluedevil during pairing"
            sleep 1
        fi
    fi
}

[ "$(id -u)" -eq 0 ] && die "Run this as your normal user, not root/sudo. It will ask for sudo when needed."
[ -n "$DEVICE_NAME" ] || [ -n "$DEVICE_MAC" ] || die "Edit the CONFIGURATION block: set DEVICE_NAME and/or DEVICE_MAC."

echo "== 1/5 Bluetooth stack checks =="
command -v bluetoothctl >/dev/null || die "bluetoothctl not found. Install the 'bluez' package first."
systemctl is-active -q bluetooth || { info "starting bluetooth.service"; sudo systemctl enable --now bluetooth || die "could not start bluetooth.service"; }
ok "bluetooth.service active"
if command -v rfkill >/dev/null && rfkill list bluetooth | grep -q "blocked: yes"; then
    info "unblocking rfkill"
    sudo rfkill unblock bluetooth
fi
bluetoothctl power on >/dev/null 2>&1
ok "adapter powered"

# Prefer an already-paired Fn+W identity, then Q/E. Match by advertised name;
# the address itself is learned dynamically from BlueZ.
if [ -z "$DEVICE_MAC" ] && [ -n "$DEVICE_CHANNELS" ]; then
    while IFS='|' read -r channel_name channel_key; do
        [ -n "$channel_name" ] || continue
        channel_mac=$(bluetoothctl devices Paired 2>/dev/null | awk -v n="$channel_name" 'index($0, " " n) == length($0) - length(n) {print $2; exit}')
        if [ -n "$channel_mac" ]; then
            DEVICE_MAC="$channel_mac"
            DEVICE_NAME="$channel_name"
            info "using paired AK820 channel $channel_key: $channel_name ($channel_mac)"
            break
        fi
    done <<< "$DEVICE_CHANNELS"
fi

echo
echo "== 2/5 Pairing =="
if device_paired; then
    ok "device already paired ($DEVICE_MAC), skipping pairing"
else
    pause_bluedevil
    # Clear cached, half-created AK820 records left by a canceled attempt.
    # Never remove a record that already has a local authenticated bond.
    while read -r _ stale_mac stale_name; do
        [ -n "$stale_mac" ] || continue
        known=0
        if [ -n "$DEVICE_CHANNELS" ]; then
            while IFS='|' read -r channel_name channel_key; do
                [ "$stale_name" = "$channel_name" ] && known=1
            done <<< "$DEVICE_CHANNELS"
        elif [ -n "$DEVICE_MAC" ] && [ "${stale_mac^^}" = "${DEVICE_MAC^^}" ]; then
            known=1
        elif [ -n "$DEVICE_NAME" ] && [ "$stale_name" = "$DEVICE_NAME" ]; then
            known=1
        fi
        if [ "$known" -eq 1 ] && ! bluetoothctl info "$stale_mac" 2>/dev/null | grep -q "Paired: yes"; then
            bluetoothctl disconnect "$stale_mac" >/dev/null 2>&1 || true
            bluetoothctl remove "$stale_mac" >/dev/null 2>&1 || true
            info "removed incomplete local pairing state for $stale_name ($stale_mac)"
        fi
    done < <(bluetoothctl devices 2>/dev/null)

    bluetoothctl scan off >/dev/null 2>&1 || true
    echo "  The device is not paired yet. Prepare it:"
    echo "$PAIRING_HELP"
    read -rp "  Press Enter when the device is in pairing mode... " _

    if [ -n "$DEVICE_CHANNELS" ]; then
        info "scanning 20s for a known AK820 channel (preferred: Fn+W)..."
    elif [ -n "$DEVICE_MAC" ]; then
        info "scanning 20s for configured MAC $DEVICE_MAC..."
    else
        info "scanning 20s for '$DEVICE_NAME'..."
    fi
    SCAN_OUTPUT=$(bluetoothctl --timeout 20 scan on 2>&1)
    # bluetoothctl prints cached devices before discovery begins. Only this
    # live section proves that a channel advertised during the current scan.
    SCAN_LIVE=$(awk '/Discovery started/{live=1} live' <<< "$SCAN_OUTPUT")

    # A configured MAC is declared intent and takes precedence: exact,
    # case-insensitive match. Only without a MAC do we discover by name —
    # never with an empty pattern, which would match every visible device.
    if [ -n "$DEVICE_CHANNELS" ]; then
        MATCHES=""
        while IFS='|' read -r channel_name channel_key; do
            [ -n "$channel_name" ] || continue
            live_line=$(grep -iF " $channel_name" <<< "$SCAN_LIVE" | tail -n 1)
            if [ -n "$live_line" ]; then
                MATCHES=$(awk '{for (i=1; i<=NF; i++) if ($i == "Device") {print $(i+1); exit}}' <<< "$live_line")
                DEVICE_NAME="$channel_name"
                break
            fi
        done <<< "$DEVICE_CHANNELS"
    elif [ -n "$DEVICE_MAC" ]; then
        MATCHES=$(bluetoothctl devices | awk -v m="$DEVICE_MAC" 'toupper($2) == toupper(m) {print $2}')
    else
        MATCHES=$(bluetoothctl devices | grep -F "$DEVICE_NAME" | awk '{print $2}')
    fi
    if [ -z "$MATCHES" ]; then
        warn "No known AK820 channel advertised during the live scan."
        warn "Cached BlueZ entries are ignored; hold Fn+Q, Fn+W, or Fn+E until its LED blinks fast."
        die "The selected channel is not in pairing mode; no pairing was attempted."
    fi
    if [ "$(wc -l <<<"$MATCHES")" -gt 1 ]; then
        warn "Multiple devices matched '$DEVICE_NAME':"
        bluetoothctl devices | grep -F "$DEVICE_NAME" | sed 's/^/    /'
        die "Ambiguous match. Set DEVICE_MAC in the CONFIGURATION block to the right one and rerun."
    fi
    FOUND=$MATCHES
    FOUND_NAME=$(bluetoothctl devices | grep -F "$FOUND" | cut -d' ' -f3-)
    for bad in $AVOID_MACS; do
        [ "${FOUND^^}" = "${bad^^}" ] && die "Detected $FOUND, which is in AVOID_MACS (bonded to another computer). Select the right channel on the device and retry."
    done
    if [ -z "$DEVICE_MAC" ]; then
        # Discovered by name alone: always confirm before pairing anything.
        read -rp "  Found '$FOUND_NAME' at $FOUND. Pair this device? [y/N]: " ans
        [ "${ans,,}" = "y" ] || die "Aborted. Nothing was paired."
    elif [ -n "$DEVICE_NAME" ] && [ "$FOUND_NAME" != "$DEVICE_NAME" ]; then
        # MAC selected the device; the name mismatch is informative only.
        warn "note: the device at $FOUND advertises '$FOUND_NAME', not '$DEVICE_NAME'"
    fi
    DEVICE_MAC="$FOUND"   # adopt BlueZ's canonical (uppercase) form
    ok "target device: $FOUND_NAME ($DEVICE_MAC)"

    if bluetoothctl show | grep -q "Discovering: yes"; then
        warn "Bluetooth discovery is still active (usually bluedevil-wizard/KDE)."
        die "Close the KDE Bluetooth add-device window and rerun; pairing while discovery is active is unreliable."
    fi

    info "pairing interactively with a DisplayOnly agent"
    info "if BlueZ displays a passkey, type it on the AK820 and press Enter on the AK820"
    bluetoothctl pairable on >/dev/null 2>&1
    bluetoothctl --agent DisplayOnly pair "$DEVICE_MAC"
    device_paired || die "Pairing did not create an authenticated bond (Paired/Bonded is still no)."
    bluetoothctl trust "$DEVICE_MAC" >/dev/null 2>&1
    bluetoothctl connect "$DEVICE_MAC" >/dev/null 2>&1 || true
    resume_bluedevil
    trap - EXIT
    ok "paired and trusted"
fi
bluetoothctl trust "$DEVICE_MAC" >/dev/null 2>&1

echo
echo "== 3/5 Installing system fixes (needs sudo) =="

# Stage in a private mktemp dir (mode 700): no fixed /tmp names, no races.
STAGE=$(mktemp -d) || die "mktemp failed"
trap 'rm -rf "$STAGE"' EXIT

# --- 3a. pre-suspend hook (ALL recovery belongs to the watchdog) ---
cat > "$STAGE/bt-hid-sleep-hook.sh" <<HOOK
#!/bin/bash
# Disconnect flaky Bluetooth HID devices cleanly BEFORE suspend so their
# firmware never faces the broken fast re-encryption path on resume.
# Recovery (including post-resume reconnect) is owned by the user-level
# ble-hid-watchdog.service: single repairer, no races, no detached processes.
MACS="$DEVICE_MAC"
case "\$1" in
    pre)
        for m in \$MACS; do
            /usr/bin/bluetoothctl disconnect "\$m" >/dev/null 2>&1 || true
        done
        ;;
esac
exit 0
HOOK
sudo install -m 755 -o root -g root "$STAGE/bt-hid-sleep-hook.sh" /usr/lib/systemd/system-sleep/bt-hid-sleep-hook.sh
ok "sleep hook -> /usr/lib/systemd/system-sleep/bt-hid-sleep-hook.sh"

# --- 3b. USB autosuspend off, scoped to the ACTIVE adapter ---
# Resolve the USB device behind hci0 (walk up from the controller's sysfs
# node until we find idVendor/idProduct) instead of guessing by class.
BT_DEV=""
d=$(readlink -f /sys/class/bluetooth/hci0/device 2>/dev/null)
while [ -n "$d" ] && [ "$d" != "/" ]; do
    if [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ]; then BT_DEV="$d"; break; fi
    d=$(dirname "$d")
done
if [ -n "$BT_DEV" ]; then
    VID=$(cat "$BT_DEV/idVendor"); PID=$(cat "$BT_DEV/idProduct")
    printf 'ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="%s", ATTR{idProduct}=="%s", TEST=="power/control", ATTR{power/control}="on"\n' "$VID" "$PID" > "$STAGE/50-bt-hid-no-autosuspend.rules"
    sudo install -m 644 -o root -g root "$STAGE/50-bt-hid-no-autosuspend.rules" /etc/udev/rules.d/50-bt-hid-no-autosuspend.rules
    sudo udevadm control --reload
    echo on | sudo tee "$BT_DEV/power/control" >/dev/null
    ok "USB autosuspend off for active adapter $VID:$PID (udev rule + applied now)"
else
    # Adapter not identifiable (UART/PCIe/virtual controller, or no hci0).
    # A global btusb option would affect unrelated adapters and may not even
    # apply to this controller, so it is strictly opt-in.
    warn "could not resolve hci0 to a USB adapter; skipping the power workaround."
    warn "Optional blunt fallback: disable autosuspend for ALL btusb adapters."
    read -rp "  Install the global btusb fallback anyway? [y/N]: " ans
    if [ "${ans,,}" = "y" ]; then
        printf 'options btusb enable_autosuspend=0\n' > "$STAGE/btusb-no-autosuspend.conf"
        sudo install -m 644 -o root -g root "$STAGE/btusb-no-autosuspend.conf" /etc/modprobe.d/btusb-no-autosuspend.conf
        ok "global btusb fallback installed (takes effect next boot)"
    else
        info "power workaround skipped; the watchdog still protects the device"
    fi
fi

echo
echo "== 4/5 Installing watchdog (user service, no sudo) =="
mkdir -p "$FIXDIR" "$USERUNIT_DIR" "$(dirname "$MANAGED_FILE")"

# Register the device as managed (reconnected by Pass B when paired but
# disconnected, e.g. after the pre-suspend hook).
touch "$MANAGED_FILE"
# Remove stale identities for this same three-channel keyboard, including the
# earlier incorrect deployment value. Managing more than one slot would make
# the watchdog repeatedly connect channels that are not currently selected.
for stale_mac in DC:56:10:AF:6D:85 DC:57:10:AF:6D:85 DC:57:14:AF:6D:85 DC:58:15:AF:6D:85; do
    sed -i "\\|^${stale_mac}$|Id" "$MANAGED_FILE"
done
grep -qixF "$DEVICE_MAC" "$MANAGED_FILE" || printf '%s\n' "$DEVICE_MAC" >> "$MANAGED_FILE"
ok "managed device list: $MANAGED_FILE"

# Quoted heredoc, nothing substituted - the watchdog is fully generic.
cat > "$FIXDIR/ble-hid-watchdog.sh" <<'WD'
#!/bin/bash
# Generic Bluetooth HID watchdog.
# Pass A: for every paired+connected device declaring a HID service (BLE
#   HOGP 0x1812 or classic 0x1124), verify the kernel has an input device
#   (HID_UNIQ == MAC). If not: zombie session - rebuild it.
#   Background: bluez/bluez#1911 (transient ATT 0x0E treated as permanent).
# Pass B: MACs in $MANAGED_FILE that are paired but disconnected get a
#   plain connect (covers the pre-suspend hook's disconnect).
# Safety: max 3 attempts then 10 min cooldown per device; ignore list.

IGNORE_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/bt-hid-watchdog.ignore"
MANAGED_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/bt-hid-watchdog.managed"
MAX_ATTEMPTS=3
COOLDOWN_SECS=600

hid_in_kernel() {
    local mac_lc
    mac_lc=$(tr 'A-Z' 'a-z' <<<"$1")
    grep -q "HID_UNIQ=$mac_lc" /sys/bus/hid/devices/*/uevent 2>/dev/null
}

is_zombie() {
    local info
    info=$(bluetoothctl info "$1" 2>/dev/null) || return 1
    grep -q "Connected: yes" <<<"$info" || return 1
    grep -q "Paired: yes" <<<"$info" || return 1   # never touch mid-pairing devices
    grep -qiE "00001812|00001124" <<<"$info" || return 1
    ! hid_in_kernel "$1"
}

is_ignored() {
    [ -f "$IGNORE_FILE" ] && grep -qixF "$1" "$IGNORE_FILE"
}

declare -A attempts cooldown_until

echo "Bluetooth HID watchdog started (repair: any paired HID device; reconnect: MACs in $MANAGED_FILE; max $MAX_ATTEMPTS attempts then ${COOLDOWN_SECS}s cooldown; ignore: $IGNORE_FILE)"
while true; do
    sleep 10
    now=$(date +%s)

    # --- Pass A: repair zombie sessions (connected, no HID input) ---
    for mac in $(bluetoothctl devices Connected 2>/dev/null | awk '{print $2}'); do
        is_ignored "$mac" && continue
        [ "${cooldown_until[$mac]:-0}" -gt "$now" ] && continue
        if ! is_zombie "$mac"; then
            attempts[$mac]=0
            continue
        fi
        sleep 5   # grace period: healthy connections finish setup in seconds
        is_zombie "$mac" || continue
        name=$(bluetoothctl info "$mac" 2>/dev/null | sed -n 's/^[[:space:]]*Name: //p')
        attempts[$mac]=$(( ${attempts[$mac]:-0} + 1 ))
        if [ "${attempts[$mac]}" -gt "$MAX_ATTEMPTS" ]; then
            echo "backing off: $mac ($name) still broken after $MAX_ATTEMPTS repairs; pausing ${COOLDOWN_SECS}s (add its MAC to $IGNORE_FILE to silence permanently)"
            cooldown_until[$mac]=$(( now + COOLDOWN_SECS ))
            attempts[$mac]=0
            continue
        fi
        echo "zombie session: $mac ($name) connected without HID input - reconnecting (attempt ${attempts[$mac]}/$MAX_ATTEMPTS)"
        bluetoothctl disconnect "$mac" >/dev/null 2>&1
        sleep 2
        timeout 20 bluetoothctl connect "$mac" >/dev/null 2>&1
        sleep 8
        if hid_in_kernel "$mac"; then
            echo "recovered: $mac ($name) HID input is back"
            attempts[$mac]=0
        else
            echo "$mac ($name) still without HID input"
        fi
    done

    # --- Pass B: reconnect managed devices left disconnected ---
    [ -f "$MANAGED_FILE" ] || continue
    while read -r m; do
        m=${m%%#*}
        m=$(tr -d '[:space:]' <<<"$m")
        [ -z "$m" ] && continue
        is_ignored "$m" && continue
        key="connect:$m"
        [ "${cooldown_until[$key]:-0}" -gt "$now" ] && continue
        minfo=$(bluetoothctl info "$m" 2>/dev/null) || continue
        grep -q "Paired: yes" <<<"$minfo" || continue
        if grep -q "Connected: yes" <<<"$minfo"; then
            attempts[$key]=0
            continue
        fi
        attempts[$key]=$(( ${attempts[$key]:-0} + 1 ))
        if [ "${attempts[$key]}" -gt "$MAX_ATTEMPTS" ]; then
            echo "backing off: managed device $m stays disconnected after $MAX_ATTEMPTS connect attempts (off/out of range?); pausing ${COOLDOWN_SECS}s"
            cooldown_until[$key]=$(( now + COOLDOWN_SECS ))
            attempts[$key]=0
            continue
        fi
        echo "managed device $m is disconnected - connecting (attempt ${attempts[$key]}/$MAX_ATTEMPTS)"
        timeout 20 bluetoothctl connect "$m" >/dev/null 2>&1
        sleep 3
        if bluetoothctl info "$m" 2>/dev/null | grep -q "Connected: yes"; then
            echo "connected: managed device $m"
            attempts[$key]=0
        fi
    done < "$MANAGED_FILE"
done
WD
chmod 755 "$FIXDIR/ble-hid-watchdog.sh"

cat > "$FIXDIR/bt-hid-kick.sh" <<KICK
#!/bin/bash
# Manual rescue: force a clean reconnect of a Bluetooth HID device.
# Usage: bt-hid-kick.sh [MAC]   (default: the configured device)
TARGET="\${1:-$DEVICE_MAC}"
bluetoothctl disconnect "\$TARGET"
sleep 2
bluetoothctl connect "\$TARGET"
sleep 5
lc=\$(tr 'A-Z' 'a-z' <<<"\$TARGET")
if grep -q "HID_UNIQ=\$lc" /sys/bus/hid/devices/*/uevent 2>/dev/null; then
    echo "[OK] HID input device is back for \$TARGET. Try it."
else
    echo "[FAIL] Still no HID device for \$TARGET. Wake the device and run this again."
fi
KICK
chmod 755 "$FIXDIR/bt-hid-kick.sh"

cat > "$USERUNIT_DIR/ble-hid-watchdog.service" <<UNIT
[Unit]
Description=Generic Bluetooth HID watchdog (repairs connected-without-input devices)
# No After=bluetooth.target: that target belongs to the system manager, not
# the user manager. The script tolerates BlueZ being absent and retries.

[Service]
ExecStart=$FIXDIR/ble-hid-watchdog.sh
Restart=always
RestartSec=5
TimeoutStopSec=5

# Sandboxing: only D-Bus access to BlueZ and read-only /sys are needed.
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=yes
RestrictAddressFamilies=AF_UNIX AF_BLUETOOTH
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
SystemCallFilter=@system-service

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable --now ble-hid-watchdog.service
systemctl --user restart ble-hid-watchdog.service
ok "watchdog enabled and running (journalctl --user -u ble-hid-watchdog -f to watch)"

echo
echo "== 5/5 Connect and verify =="
if ! device_connected; then
    info "connecting..."
    bluetoothctl connect "$DEVICE_MAC" >/dev/null 2>&1
fi
info "waiting up to 30s for the kernel input device (press a key to wake the device)..."
for _ in $(seq 1 15); do
    hid_present && break
    sleep 2
done
if hid_present; then
    ok "input device present for $DEVICE_MAC"
    echo
    echo "  ALL DONE. Use the device to confirm it sends input."
else
    warn "no input device yet. The watchdog will keep trying automatically."
    warn "If it stays dead: wake the device and run $FIXDIR/bt-hid-kick.sh"
fi

echo
echo "  Installed:"
echo "    - watchdog:   ble-hid-watchdog.service (user, generic, sandboxed, with backoff)"
echo "    - sleep hook: /usr/lib/systemd/system-sleep/bt-hid-sleep-hook.sh (pre-disconnect only)"
echo "    - power:      udev rule for the active adapter (global btusb option only as fallback)"
echo "    - rescue:     $FIXDIR/bt-hid-kick.sh [MAC]"
echo "    - config:     $MANAGED_FILE (reconnect list), ~/.config/bt-hid-watchdog.ignore (never touch)"
