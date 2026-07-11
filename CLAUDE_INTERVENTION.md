# Case Study: AI-Assisted Resolution of a BlueZ HID-over-GATT Failure

**Operator:** Diego Esparza
**AI agent (this document):** Claude Code (Anthropic) — diagnosis, implementation, verification
**Peer agent:** OpenAI Codex — independent adversarial audit (see `CODEX_INTERVENTION.md`)
**Platform:** Kubuntu, kernel 7.0.0-27-generic, BlueZ 5.85, Intel AX210 (8087:0032)
**Device:** Ajazz AK820 Pro keyboard, BLE (HID over GATT), Sonix chipset (0C45:FEFE)
**Date:** 2026-07-09/10

---

## 1. Problem

The keyboard paired and showed `Connected: yes` in BlueZ, but keys were not
registered; when input did work, it died within minutes. A prior debugging
session (with another AI agent) had produced a pairing assistant script and
eight diagnostic logs, but stalled at "a reboot fixes it" — the failure
returned the same day.

The operator provided the logs and the live machine, and required that every
conclusion be backed by observable system state.

## 2. Diagnosis — evidence before hypothesis

Working only from logs and live inspection (no trial-and-error changes):

1. **Separated the layers.** `bluetoothctl` reported the link healthy
   (`Paired/Bonded/Trusted/Connected: yes`), yet `/sys/bus/hid/devices`
   contained no `0C45:FEFE` entry — the kernel input device did not exist.
   The failure was in HID-over-GATT session setup, not pairing. This
   explained the misleading "connected but dead" state (a *zombie session*).

2. **Correlated timestamps.** The kernel journal showed the AK820 uhid
   device created and destroyed five times in one morning; each teardown
   aligned to the minute with a suspend/resume cycle
   (`PM: suspend entry` 12:31/12:53 → uhid churn 12:35/13:05).

3. **Captured the failure signature.** At 13:05:45, thirty seconds after a
   resume, bluetoothd's HoG profile failed every read with ATT error 0x0E:
   `Read Report Reference descriptor failed: Request attribute has
   encountered an unlikely error`, alongside kernel
   `unexpected SMP command 0x0b` (a Security Request during broken
   re-encryption). BlueZ treats this transient firmware error as permanent —
   a known upstream limitation, [bluez/bluez#1911](https://github.com/bluez/bluez/issues/1911).

4. **Falsifiable comparison test.** A deliberate
   `bluetoothctl disconnect` + `connect` produced a session with **zero**
   ATT errors that ran 14 minutes until the next suspend; the keyboard's own
   fast auto-reconnect after resume produced **14** ATT errors and died in
   30 seconds. Conclusion: the firmware only initializes HID correctly on a
   deliberately rebuilt session. A reboot was never necessary — a 5-second
   reconnect achieves the same thing.

## 3. Implementation — iterative, each step verified live

**v1 — targeted fixes.** systemd sleep hook (disconnect before suspend,
reconnect after resume), USB autosuspend disabled for the adapter
(it idled at 2 s), and a no-sudo manual rescue script. Verified: after a
suspend test the input device was recreated 1 second post-resume with no
SMP/ATT errors. The keyboard then failed again outside the suspend path —
the hook alone was insufficient.

**v2 — generic watchdog.** A sandboxed systemd *user* service detecting the
zombie state for **any** paired Bluetooth input device: BlueZ reports
`Connected: yes` + HID service UUID (0x1812/0x1124), but no kernel HID
entry with `HID_UNIQ == MAC`. On detection it rebuilds the session.
Verified live: detected a real zombie at 13:48:04, input restored 13:48:20.

**Security hardening (operator requirement).** The service runs unprivileged
under systemd sandboxing (`ProtectSystem=strict`, no network address
families, `NoNewPrivileges`, syscall filter) — capability surface limited to
BlueZ D-Bus calls and read-only `/sys`. The sandbox was positively verified
with a `systemd-run` probe rather than assumed. Installer staging moved from
fixed `/tmp` names to `mktemp -d` (TOCTOU).

**Distribution.** A single self-contained installer (`bt-hid-setup.sh`):
guided pairing, all fixes, adapter auto-detection, idempotent. All
device-specific data confined to a marked configuration block; the code
itself is device-agnostic.

## 4. Adversarial audit loop

The operator commissioned four independent audit rounds from a second AI
agent (Codex) against the artifacts and the full session transcript. Each
finding was triaged — fixed, or rejected with evidence:

- **Fixed:** recovery consolidated to a single owner (sleep hook reduced to
  pre-suspend disconnect only; watchdog owns all reconnection — no races,
  no detached root processes); per-device retry caps (3) with 10-minute
  cooldown and ignore list; a managed-device reconnect pass (connect-only,
  cannot race the repair pass); adapter resolution via
  `/sys/class/bluetooth/hci0/device` walk-up instead of first-USB-class
  guessing; `root:root` ownership enforced; global `btusb` fallback made
  opt-in; discovery logic corrected so a configured MAC takes precedence
  (case-insensitive) and name-only discovery requires explicit confirmation.
- **Regression caught and repaired:** an audit round showed the pre-only
  hook removed the tested post-resume reconnect path; the managed reconnect
  pass restored it, then was proven live (disconnect at 15:58:55 →
  watchdog reconnected autonomously at 15:59:04; two subsequent firmware
  zombifications repaired in ~14 s each).
- **Rejected with evidence:** an ownership finding (`nobody:nogroup`) was
  shown to be a UID-mapping artifact of the auditor's own sandbox —
  verified `root:root` from a real shell before dismissal.

Codex closed the audit: *"ready for distribution after blanking the
deployment-specific configuration."*

## 5. Outcome

- Keyboard fully functional; every recovery path (suspend, idle drop,
  firmware zombie) self-heals in 15–25 s without user action.
- Root cause documented against an open upstream issue (bluez#1911), with
  the workaround implementing in user space what Windows/macOS stacks do
  internally (tolerate transient HID setup errors and retry).
- A reusable, audited, sandboxed tool: `bt-hid-setup.sh`,
  `ble-hid-watchdog.sh`, `bt-hid-sleep-hook.sh`, `bt-hid-kick.sh`.

## 6. Method — how the operator used the AI

- Demanded evidence over plausibility: every claim tied to journal lines,
  sysfs state, or a live reproduction; "silence" never accepted as success.
- Kept privileged execution human-in-the-loop: the agent prepared
  root-installed artifacts; the operator reviewed and executed sudo steps.
- Set adversarial review as a requirement, ran two AI systems against each
  other, and made the final call on each disputed finding.
- Enforced product constraints the agents did not originate: security
  posture, genericity ("code device-agnostic, data in config"), and
  protecting unrelated bonds (the keyboard's other channels are paired to
  other machines and were never to be touched).

*All timestamps, log excerpts and test results in this document are
reproducible from the session transcript and the system journal of
2026-07-09/10.*
