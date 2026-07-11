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
