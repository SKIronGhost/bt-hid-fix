# Bluedevil pairing wizard can fail to release discovery before BLE pairing

## Summary

The Bluedevil pairing wizard can enter BLE pairing while adapter discovery is
still active when another BlueZ client already owns a discovery session. With
an Ajazz AK820 Pro keyboard this produced a temporary connection and complete
GATT service discovery, but no authenticated bond. BlueZ remained at
`Paired: no` / `Bonded: no` and eventually returned
`org.bluez.Error.AuthenticationCanceled`.

Temporarily unloading the Bluedevil KDED module, clearing only the incomplete
device record, and performing discovery plus pairing under one controlled
client allowed pairing to finish immediately. The module was then restored.

## Environment

- Ubuntu 26.04
- Plasma 6.6.6
- BlueZ 5.85
- Linux 7.0.0-29-generic
- Device: Ajazz AK820 Pro, Bluetooth 5.1 keyboard
- BlueZ modalias: `bluetooth:v0C45pFEFEd0132`
- Transport: BLE, random address, HID-over-GATT UUID `00001812`

## Reproduction

1. Open or otherwise trigger Bluetooth discovery through Plasma/Bluedevil.
2. Put the AK820 Pro Bluetooth channel in pairing mode.
3. Start pairing the device.
4. Observe that the device connects and its GATT services resolve.
5. Pairing does not complete; `Paired` and `Bonded` remain false.
6. A concurrent explicit connect attempt returns
   `org.bluez.Error.InProgress`.
7. The original pairing request eventually returns
   `org.bluez.Error.AuthenticationCanceled`.

An important diagnostic observation was that `bluetoothctl scan off` did not
make the adapter's global `Discovering` property false while the Bluedevil
KDED module remained loaded. BlueZ discovery sessions are per-client and the
physical discovery procedure remains active until every client releases its
session.

## Successful recovery

1. Unload only the Bluedevil KDED module.
2. Disconnect and remove the target record after verifying `Paired: no`.
3. Start a fresh live scan and discover the current random BLE address.
4. Stop that discovery session.
5. Call `Pair()` with a `DisplayOnly` agent.
6. Wait for `Pairing successful`; do not issue trust/connect concurrently.
7. Set trust after `Paired: yes` and `Bonded: yes`.
8. Reload the Bluedevil KDED module.

The recovered state was verified in both BlueZ and the kernel input layer:

```text
Paired: yes
Bonded: yes
Trusted: yes
Connected: yes
HID_UNIQ=<matching device address>
AK820 5.1-2 Keyboard
```

The operator confirmed normal typing after recovery.

## Suspected Bluedevil ownership bug

Current `src/wizard/pages/discover.cpp` conditionally starts discovery:

```cpp
if (m_adapter && !m_adapter->isDiscovering()) {
    m_adapter->startDiscovery();
}
```

Later, `DiscoverPage::nextId()` conditionally calls `stopDiscovery()` based on
the same adapter-global property:

```cpp
if (m_adapter && m_adapter->isDiscovering()) {
    m_adapter->stopDiscovery();
}
```

`Adapter1.Discovering` describes the shared physical discovery state, not
whether this wizard process owns a BlueZ discovery session. Therefore:

- if another client is already discovering, the wizard does not acquire its
  own discovery session;
- when leaving the page, it may call `StopDiscovery` without owning a session;
- another client's session can keep physical discovery active during pairing.

The KDED module also exposes `startDiscovering()` and `stopDiscovering()` for
KIO Bluetooth, making concurrent Bluedevil-owned discovery sessions possible.

## Suggested direction

Track discovery ownership in `DiscoverPage` rather than inferring ownership
from `Adapter::isDiscovering()`:

1. Acquire one discovery session for the wizard even when global discovery is
   already active.
2. Record whether that acquisition completed successfully.
3. Release only the wizard-owned session before calling `Device::pair()`.
4. Wait for the stop call to finish before advancing to the pairing page.
5. Release the owned session on cancellation, page destruction, adapter
   replacement, and all error paths.
6. Keep the pairing page pending until `Device::pair()` completes; only then
   set trust or request an explicit connection.

A regression test should simulate an existing discovery session from a
second D-Bus client, open the wizard, select a BLE keyboard, and verify that
the wizard acquires/releases only its own session and does not enter pairing
until its release completes.

## Scope note

This report concerns first-time pairing coordination. A separate observed
state—validly paired and connected HID-over-GATT with no kernel UHID/input
device—belongs lower in the BlueZ/kernel/device-firmware stack and is not
claimed to be caused by Bluedevil.

