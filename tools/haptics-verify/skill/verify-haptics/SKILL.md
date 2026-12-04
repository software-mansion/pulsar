---
name: verify-haptics
description: Check on a physical phone that Pulsar haptics actually vibrated, from the phone's own motion sensors (Pulsar sensor capture + haptics-verify). Use when an e2e flow, QA pass or manual check driven with argent needs proof that a haptic played, stopped early or did not play at all.
---

# Verify haptics on a real device

Pulsar can record the phone's gyroscope and accelerometer together with every haptic it plays.
`haptics-verify` (in the Pulsar repo, `tools/haptics-verify`) pulls that recording and judges each haptic.
Below, `<pulsar>` is a checkout of the Pulsar repo and `<udid>` / `<bundle id>` come from argent `list-devices`
and the app's build settings.

## Requirements

- A physical device. Simulators and emulators have no actuator, so there is nothing to measure.
- The app is built with a Pulsar SDK that contains sensor capture. Until it is in a published release, build
  against local sources (React Native: `USE_LOCAL_PULSAR_IOS=1` then `pod install`; native iOS: the local
  `iOS/Pulsar` Swift package).
- Node 22+.

## Steps

1. **Turn capture on.**
   - iOS: launch with argent `launch-app`, `launchArgs: ["-PulsarSensorCapture", "YES"]`. It is read at launch,
     so relaunch if the app was already running.
   - Android:
     `node <pulsar>/tools/haptics-verify/src/cli.mjs enable --platform android [--device <serial>]`.
     Then relaunch the app (argent `restart-app`): the switch is read once per process.
2. **Keep the phone still,** lying on a desk. Leave ~1 s without haptics before each one and a few idle seconds
   somewhere in the run: the quiet stretches are what the analysis compares against.
3. **Drive the flow with argent as usual** (`gesture-tap`, `run-sequence`, `await-ui-element`, …).
4. **Stop the app on iOS before pulling.** `devicectl` cannot copy a file that is still being written:
   `xcrun devicectl device info processes --device <udid>` finds the pid, then
   `xcrun devicectl device process terminate --device <udid> --pid <pid>`.
5. **Pull and analyze.**

   ```sh
   node <pulsar>/tools/haptics-verify/src/cli.mjs pull --device <udid> --bundle <bundle id> --out capture.log
   node <pulsar>/tools/haptics-verify/src/cli.mjs analyze capture.log --html report.html
   ```

   For Android, add `--platform android` to `pull` and pass the package name as `--bundle`.
   `analyze --json` prints the same result for scripts.
6. **Report the verdict of each haptic** from the table, and send the HTML report when the user wants to see it.

## Reading the result

`analyze` exits with 1 when any haptic is `not-felt`, `dropped`, `partial` or `weak-match`.

| verdict | meaning |
|---|---|
| `played` | vibrated at the right moments, in the expected shape |
| `partial` | stopped before the pattern's end and the app did not call `stop()`; `felt to` says when |
| `weak-match` | something vibrated, but not like the pattern |
| `dropped` | nothing vibrated while haptics were unavailable or the engine was not running: an SDK or app bug |
| `not-felt` | nothing vibrated although the pattern is strong enough to be seen |
| `below-sensitivity` | too soft for the sensors to tell; not a failure |
| `inconclusive` | the phone was moving at the time; rerun with it lying still |

- **`below-sensitivity`:** for a soft haptic, play it a few times in the flow and read the
  "repeated plays combined" lines: `felt` there confirms that it happened.
- **Asserting that nothing vibrated:** for example, haptics disabled in settings. Use `analyze --expect silent`.
- **What it cannot tell:** intensity or sharpness exactly, details shorter than ~30 ms, very soft haptics
  (on iPhone: single taps below ~0.4 and Rain-like patterns; on a Pixel: below ~0.15; weak Android
  actuators are unmeasured), and vibration from other sources. See
  `<pulsar>/tools/haptics-verify/README.md`.
