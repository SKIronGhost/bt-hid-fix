#!/bin/bash
# Manual rescue: force a clean reconnect of a Bluetooth HID device.
# Usage: bt-hid-kick.sh [MAC]   (default: the configured keyboard)
TARGET="${1:-DC:57:10:AF:6D:85}"
bluetoothctl disconnect "$TARGET"
sleep 2
bluetoothctl connect "$TARGET"
sleep 5
lc=$(tr 'A-Z' 'a-z' <<<"$TARGET")
if grep -q "HID_UNIQ=$lc" /sys/bus/hid/devices/*/uevent 2>/dev/null; then
    echo "[OK] HID input device is back for $TARGET. Try it."
else
    echo "[FAIL] Still no HID device for $TARGET. Wake the device and run this again."
fi
