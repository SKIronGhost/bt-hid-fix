# Ajazz AK820 Pro Bluetooth HID interoperability report and firmware request

## Request

Please provide one or more of the following for the Ajazz AK820 Pro:

1. A firmware update that improves standards-compliant BLE pairing,
   encryption, HID-over-GATT initialization, reconnect, idle wake, and
   suspend/resume behavior.
2. A firmware image and documented, platform-independent update procedure.
3. The USB/DFU update protocol or a supported Linux firmware updater.
4. Engineering documentation for the BLE services and vendor service
   `0000fee0-0000-1000-8000-00805f9b34fb`, sufficient for the Linux community
   to reproduce and diagnose initialization safely.
5. An engineering contact who can review BlueZ `btmon`, bluetoothd, kernel,
   GATT, and HID report-map evidence.

The goal is not to request proprietary keyboard configuration software. It is
to make the standard Bluetooth keyboard function reliable on Linux and to
provide a safe way to update or validate its firmware.

## Product and host

- Product: Ajazz AK820 Pro tri-mode keyboard
- Advertised BLE channel name: `AK820 5.1-2`
- Bluetooth mode: 5.1 BLE HID-over-GATT
- BlueZ modalias: `bluetooth:v0C45pFEFEd0132`
- HID vendor/product: `0C45:FEFE`, version `0132`
- Host test environment: Ubuntu 26.04, Linux 7.0.0-29-generic,
  BlueZ 5.85, Plasma 6.6.6

## Failure mode A: connected but not bonded

During first pairing, the keyboard accepted a BLE connection and exposed its
complete GATT hierarchy, including:

- Generic Access and Generic Attribute
- Device Information
- Battery Service
- Scan Parameters
- Human Interface Device (`00001812`)
- vendor service (`0000fee0`)

Despite this, BlueZ remained at:

```text
Paired: no
Bonded: no
Connected: yes
ServicesResolved: yes
```

The operation later ended with
`org.bluez.Error.AuthenticationCanceled`. Host-side discovery coordination
was a contributing factor and has been isolated separately for KDE, but the
keyboard's ability to remain connected and serve HID attributes without
completing a durable bond makes recovery fragile.

## Failure mode B: valid BLE link without a Linux input device

In earlier controlled tests, BlueZ reported all of the following:

```text
Paired: yes
Bonded: yes
Trusted: yes
Connected: yes
UUID: Human Interface Device (00001812...)
```

However, Linux had no matching UHID/input device and the keyboard produced no
input. `btmon` still observed ATT notifications, proving BLE traffic reached
the host. Kernel diagnostics included unexpected SMP and continuation-frame
messages. Other Bluetooth input hardware continued working, isolating the
failure to this keyboard/session rather than the adapter generally.

A bounded disconnect/reconnect recreated the UHID device and restored input.
The reliable success criterion was the presence of a matching `HID_UNIQ` in
`/sys/bus/hid/devices` and an AK820 keyboard entry in
`/proc/bus/input/devices`, not merely `Connected: yes`.

## Failure mode C: reconnect and power-state transitions

The connected-without-input state was observed after idle/fast reconnect and
around suspend/resume. A clean disconnect before suspend plus a bounded
reconnect after resume reduced the problem. This suggests a timing or state
restoration defect around BLE encryption and HID-over-GATT initialization.

## Confirmed successful pairing

A clean pairing attempt produced, in order:

```text
Connected: yes
Bonded: yes
ServicesResolved: yes
Paired: yes
Pairing successful
```

After reconnect and service resolution, Linux created the expected UHID
device and keyboard, mouse, and auxiliary input collections. The keyboard
then typed normally. This confirms that the hardware can interoperate with
Linux, but reliability depends on avoiding or recovering the firmware state
described above.

## Information requested from Ajazz engineering

- Latest AK820 Pro keyboard firmware version and changelog.
- Whether firmware `0132` is current and how that value maps to Ajazz's
  published firmware versions.
- BLE controller/SoC and firmware build identifier.
- Known fixes for SMP, encryption restart, HID report-map reads, CCC
  subscription, idle wake, and host switching.
- Whether the vendor `FEE0/FEE1` service participates in initialization or
  firmware update.
- Official firmware recovery method if an update fails.
- Permission to redistribute a firmware updater or protocol documentation in
  an open-source Linux compatibility project.

## Available evidence

The project maintainers can provide sanitized captures on request:

- full `bluetoothctl` pairing transcript;
- `btmon` trace covering SMP, ATT, encryption, and HID notifications;
- bluetoothd and kernel journal excerpts;
- GATT service/characteristic inventory and HID report map;
- sysfs and `/proc/bus/input/devices` state before and after recovery;
- exact reproduction and bounded recovery scripts.

## Contact route

Ajazz's official site publishes `support@a-jazz.com` as its support mailbox.
The report should be sent there with a link to the public reproduction
repository and the sanitized evidence bundle. No firmware should be flashed
until Ajazz confirms that it matches the exact hardware/region variant and
provides a recovery procedure.

