# Codex Intervention: Bluetooth HID Reliability on Linux

## Purpose

This document records how Codex was used as an independent engineering tool during the diagnosis and remediation of a Bluetooth HID failure on Kubuntu. It focuses only on Codex's contribution: guided diagnostics, evidence interpretation, script development, security review, and iterative audit of the final implementation.

The affected device was an Ajazz AK820 Bluetooth keyboard. It could pair and appear connected in BlueZ while producing no keyboard input, and it sometimes disconnected after a short period or after suspend/resume. A Razer Bluetooth mouse continued to work, providing a useful control device during testing.

## Initial Investigation

Codex first helped build a Bash terminal assistant for controlled pairing and diagnosis. The assistant:

- checked `bluetooth.service`, `rfkill`, adapter power, and controller state;
- prompted before discovery and identified the intended keyboard channel by name and MAC;
- stopped discovery before pairing to reduce interference from KDE/Bluedevil;
- handled removal, pairing, trust, connection, and authorization steps;
- preserved the working mouse and avoided global Bluetooth resets;
- collected timestamped logs and produced a final state summary;
- distinguished authentication, availability, operation-in-progress, and connection failures.

Repeated tests exposed weaknesses in simple scripted pairing. The keyboard's pairing window lasted approximately 30 seconds, authorization requests could arrive after an apparent pairing failure, and timer-driven `yes` responses could be delivered outside the agent prompt. Codex adjusted the workflow to announce every retry, request pairing mode immediately before an attempt, and capture the complete BlueZ interaction for later analysis.

## Key Diagnostic Finding

The decisive observation was that Bluetooth transport state and Linux input state were different:

- BlueZ reported `Paired: yes`, `Bonded: yes`, `Trusted: yes`, and `Connected: yes`.
- The device advertised the HID-over-GATT UUID `00001812`.
- No AK820 input device appeared in `/proc/bus/input/devices` or under the expected `uhid` path.
- `btmon` showed ATT notifications from the keyboard, proving that BLE traffic was reaching the host.
- Kernel logs included `unexpected SMP command 0x0b` and repeated continuation-frame warnings.

Codex therefore rejected the earlier assumption that pairing or trust was the final problem. The failure was narrowed to HID-over-GATT service initialization: BlueZ could retain a connected BLE link without Linux creating a usable input device.

A reboot initially restored operation. Subsequent controlled testing established a faster recovery criterion: a successful repair must recreate the kernel HID/input entry, not merely return `Connected: yes`.

## Transition to Independent Audit

After CC developed an automated reliability service, Codex was asked to audit it for security and possible impact on critical services. Codex inspected the self-contained installer, generated scripts, systemd unit, sleep hook, udev rule, modprobe configuration, permissions, journal output, and the complete 911 KB JSONL transcript of the earlier investigation.

Reading the transcript was important. It confirmed that the workaround was evidence-based: the connected-without-input state had been observed directly, and a deliberate disconnect/reconnect had recreated the missing HID device. It also showed which design choices were proven and which had been generalized beyond the original keyboard.

## Audit Findings and Iteration

Codex performed several adversarial review rounds. The principal findings were:

1. The first generic watchdog could disconnect any Bluetooth HID device indefinitely if `HID_UNIQ` detection produced a false negative.
2. The watchdog and post-resume sleep hook could issue competing reconnect operations.
3. The sleep hook detached a root process after resume instead of using one coordinated recovery owner.
4. Reconnection attempts lacked a cap and cooldown.
5. A global `btusb` autosuspend option affected more hardware than the demonstrated problem required.
6. Adapter discovery initially selected the first USB Bluetooth-class device instead of resolving the active `hci0` controller.
7. A user service incorrectly implied ordering against a system-level Bluetooth target.
8. Pairing authorization remained timer-driven and was documented as an attended limitation.
9. Installed privileged files required explicit ownership and migration cleanup.
10. A pre-only sleep hook exposed a functional gap because the watchdog originally inspected only connected devices.
11. Generic device discovery could select an unrelated device when configuration fields were empty, silently adopt a name match, or fail to let a configured MAC disambiguate duplicate names.

For each round, CC revised the implementation and Codex re-read the actual files rather than accepting a summary of the changes. The final design was verified to include:

- one recovery owner: a sandboxed systemd user service;
- Pass A for connected HID zombie-session repair;
- Pass B for reconnecting explicitly managed, paired devices that are disconnected;
- three attempts followed by a ten-minute per-device cooldown;
- bounded `bluetoothctl connect` calls using `timeout`;
- managed and ignore lists under `~/.config`;
- a pre-suspend-only root hook with no detached process;
- active-adapter resolution by walking sysfs from `/sys/class/bluetooth/hci0/device`;
- an adapter-specific udev power rule, with global fallback requiring explicit consent;
- a hardened service using `NoNewPrivileges`, read-only filesystem protections, restricted address families, namespace restrictions, and a syscall filter;
- exact, case-insensitive MAC selection taking precedence over name discovery;
- explicit confirmation for name-only discovery and rejection of ambiguous matches;
- case-insensitive avoid-list handling and canonical MAC adoption.

Journal evidence also confirmed both final recovery paths: the service reconnected a deliberately disconnected managed keyboard, then detected and repaired later connected-without-HID sessions.

## Codex's Role

Codex was used in three distinct capacities:

- **Diagnostic assistant:** converted raw BlueZ, kernel, `btmon`, sysfs, and input-subsystem evidence into testable hypotheses.
- **Implementation assistant:** developed the original safe pairing and logging workflow and refined it in response to observed timing and authorization behavior.
- **Independent reviewer:** challenged the automation's scope, privilege boundaries, retry behavior, portability, migration, and device-selection logic across multiple audit rounds.

The process did not treat AI output as authoritative. Claims were checked against live system state, scripts were syntax-validated, recovery behavior was read from the journal, and each proposed correction was audited again in the resulting source.

## Outcome

The investigation progressed from an unreliable device-specific pairing attempt to a bounded and observable Bluetooth HID reliability service. Codex's final code audit found no remaining discovery defect or security regression. The implementation was considered ready for broader distribution after removing deployment-specific values and adding user documentation.

The remaining validation at the close of Codex's intervention was a final suspend/resume test of the installed architecture. This was intentionally kept separate from code-audit completion: source correctness and security had been reviewed, while full lifecycle behavior still required physical-device testing by the operator.

This intervention demonstrates a disciplined use of AI for Linux systems engineering: collect evidence, separate transport state from subsystem state, test recovery criteria, introduce automation conservatively, commission an independent review, and iterate until both behavior and operational risk are understood.

## Reproduced Clean-Pairing Recovery

A later attended test reproduced a distinct first-pairing failure. BlueZ
connected to the keyboard and resolved its complete GATT hierarchy, including
the HID service, but continued to report `Paired: no` and `Bonded: no`. Manual
`trust` and `connect` commands were issued while the original pairing request
was still active, producing `org.bluez.Error.InProgress`; the request later
ended with `org.bluez.Error.AuthenticationCanceled`.

Live inspection also showed `Discovering: yes` immediately after an attempted
`scan off`. KDE's Bluedevil KDED module retained a discovery request, so a new
`bluetoothctl` process did not have sole control of the discovery lifecycle.
The successful recovery was:

1. Temporarily unload only the Bluedevil KDED module, leaving Plasma and other
   Bluetooth devices running.
2. Disconnect and remove the target's incomplete local record only after
   confirming that it was not paired.
3. Put the selected keyboard channel into fast-blinking pairing mode.
4. Discover its current random BLE address during a live scan.
5. Stop discovery before starting authentication.
6. Run `pair` with a `DisplayOnly` agent and wait for the terminal result.
7. Apply trust only after BlueZ emits `Pairing successful` and reports both
   `Paired: yes` and `Bonded: yes`.
8. Restore Bluedevil and verify the kernel input layer, not just BlueZ state.

The validation succeeded at both layers. BlueZ reported paired, bonded,
trusted, and connected; `/sys/bus/hid/devices` contained a matching
`HID_UNIQ`; and `/proc/bus/input/devices` exposed the keyboard and its
associated HID input collections. The operator then confirmed normal typing
from the recovered keyboard.

This result changed the installer in three ways: it now coordinates with
Bluedevil during attended pairing, clears only provably incomplete local
records, and never treats connection or service resolution as proof that
pairing succeeded. It waits for authenticated bond state before issuing trust
or connect operations and restores the desktop integration on every exit.
