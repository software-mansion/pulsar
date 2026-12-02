# haptics-verify

Checks on a real phone that Pulsar haptics were actually felt, using the phone's own motion sensors.
An e2e run (for example with argent) can tap through the app as usual, then pull the capture and fail
when a haptic the SDK reported as played never vibrated, stopped half way or looked nothing like its pattern.

## How it works

1. **Capture (in the SDK, off by default).** Launch the app with `-PulsarSensorCapture YES`. The argument
   lands in `UserDefaults`, so no app code is involved. Pulsar then records the accelerometer and gyroscope
   (~100 Hz on iPhone) and every haptic it plays, with its pattern and what the engine did
   (`player-started`, `player-missing`, `engine-stopped`, …), to
   `Library/Caches/PulsarSensorCapture/session.log` in the app container.

   ```sh
   # argent: launch-app with launchArgs ["-PulsarSensorCapture", "YES"], or:
   xcrun devicectl device process launch --device <udid> --terminate-existing <bundle id> -PulsarSensorCapture YES
   ```

   **Android (proof of concept, not yet run on a device).** The switch is the `debug.pulsar.sensor_capture`
   system property. The SDK re-reads it in the background at most every 2 s while haptics play, so it can
   be turned on and off without relaunching. It samples at 200 Hz, the fastest an app gets without the
   `HIGH_SAMPLING_RATE_SENSORS` permission, and writes the same format to
   `Android/data/<package>/files/PulsarSensorCapture/session.log` (or the cache directory without shared
   storage).

   ```sh
   node tools/haptics-verify/src/cli.mjs enable --platform android [--device <serial>]   # adb shell setprop … 1
   ```

2. **Pull** the capture over USB:

   ```sh
   node tools/haptics-verify/src/cli.mjs pull --device <udid> --bundle <bundle id> --out capture.log
   node tools/haptics-verify/src/cli.mjs pull --platform android --bundle <package> --out capture.log
   ```

3. **Analyze**:

   ```sh
   node tools/haptics-verify/src/cli.mjs analyze capture.log --html report.html   # table + chart per haptic
   node tools/haptics-verify/src/cli.mjs analyze capture.log --json               # for scripts
   ```

   Exit code 1 when any haptic is `not-felt`, `dropped`, `partial`, `weak-match`, or a silent control is a
   `false-positive`. `--expect silent` inverts the check, for asserting that nothing vibrated.

## Signal processing

- At 100 Hz the actuator's vibration (~150–250 Hz) is aliased into wide-band sample-to-sample jitter.
  The first difference of each axis keeps it and drops slow motion; each axis is normalized by its quiet
  noise and weighted by how much it responded in this capture (on an iPhone 14 that picks gyro Z ≈ 60–80 %,
  gyro Y the rest; the accelerometer barely sees it).
- The expected response is computed from the pattern: intensity over time mapped through the sensors'
  sensitivity floor, which depends on sharpness (see `src/expected.mjs`).
- The actuator latency (40–150 ms, typically 50–70 ms) is found by sliding the expected envelope over the
  measured one; the matched-filter score at that lag is compared with the same pattern placed over
  ~60 quiet stretches of the capture, which gives an empirical p-value (`p`) that the vibration is real.
- Shape similarity is the Pearson correlation (`corr`) and the share of the pattern's strong 50 ms segments
  that were felt (`cover`). A run of missed strong segments at the end, worth ≥ 20 % of the pattern and
  ≥ 150 ms long, is reported as `partial` with the time it was felt until; an app-initiated `stop()` cuts the
  expected envelope instead, so it is not a failure.

## Verdicts

| verdict | meaning |
|---|---|
| `played` | vibration at the right moments (p ≤ 0.05) and similar shape |
| `partial` | felt, but the end of the pattern is missing and the app did not stop it |
| `weak-match` | something vibrated, but not like the pattern |
| `dropped` | nothing felt and the SDK logged a failure (`player-missing`, …) |
| `not-felt` | nothing felt, though the pattern is strong enough to be seen |
| `below-sensitivity` | nothing felt, but the pattern is too soft for the sensors to tell |
| `inconclusive` | nothing felt, but the phone was being moved at the time |
| `quiet` / `false-positive` | for `note("control-silent")` markers: nothing / something vibrated |

## Limits

- Soft patterns are invisible: below roughly 0.4 intensity at sharpness 0, 0.2 at sharpness 0.5 and 0.15 at
  sharpness 1 (continuous), and 0.45 for transients. On the iPhone 14 `Rain`, `Breath` and sometimes `Drone`
  are below that.
- The phone must be still: lying on a desk works best. Handling it adds noise, which shows up as a raised
  threshold or `inconclusive`. Keep ~1 s of quiet before each haptic and some idle time in the run (the
  quiet stretches are the null distribution).
- Ambient vibration and other apps' haptics are not distinguished from Pulsar's.
- The sensitivity floors were measured on one iPhone 14 lying on a desk. Other models need a Sensor Lab run
  (`iOS/PulsarApp`, "Sensor Lab" tab) to check them.
- Android is uncalibrated: the floors in `src/expected.mjs` are the iPhone's, sharpness means something
  different there, and weak actuators (timing-only ERMs) are slow and coarse. The analyzer only widens the
  latency search to 250 ms for `platform: android`. Expect `below-sensitivity` and `weak-match` to need
  per-device tuning, and an Android Sensor Lab to measure it.

## Tests

```sh
cd tools/haptics-verify && npm test
```
