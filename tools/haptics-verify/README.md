# haptics-verify

Checks on a real phone that Pulsar haptics were actually felt, using the phone's own motion sensors.
An e2e run (for example with argent) can tap through the app as usual, then pull the capture and fail
when a haptic the SDK reported as played never vibrated, stopped half way or looked nothing like its pattern.

## How it works

1. **Capture (in the SDK, off by default).** Launch the app with `-PulsarSensorCapture YES`. The argument
   lands in `UserDefaults`, so no app code is involved. Pulsar then records the accelerometer and gyroscope
   (~100 Hz on iPhone) and every haptic it plays, with its pattern and the engine's state at that moment,
   to
   `Library/Caches/PulsarSensorCapture/session.log` in the app container.

   ```sh
   # argent: launch-app with launchArgs ["-PulsarSensorCapture", "YES"], or:
   xcrun devicectl device process launch --device <udid> --terminate-existing <bundle id> -PulsarSensorCapture YES
   ```

   **Android (verified on a Pixel 10).** The switch is the `debug.pulsar.sensor_capture`
   system property, read once per app process on a background thread, so relaunch the app after
   changing it. It samples at 200 Hz, the fastest an app gets without the
   `HIGH_SAMPLING_RATE_SENSORS` permission, and writes the same format to
   `Android/data/<package>/files/PulsarSensorCapture/session.log` (or the cache directory without shared
   storage).

   ```sh
   node tools/haptics-verify/src/cli.mjs enable --platform android [--device <serial>]   # adb shell setprop … 1
   ```

   Recording lives entirely in `Diagnostics/` (`diagnostics/` on Android): when the switch is on, `Pulsar`
   hands out recording subclasses of `PatternComposer` and `RealtimeComposer` instead of the plain ones.
   With the switch off nothing in the SDK calls into it. The capture file has one line per record, times
   in seconds since boot: `H {json}` header, `A t x y z` acceleration in g, `G t x y z` rotation rate in
   rad/s, `E {json}` an event (`play`, `play-audio-only`, `stop`, `realtime-*`, `note`). Play events carry
   `hapticsAvailable` and, on iOS, `engineRunning`.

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

## Using it from another project

`skill/verify-haptics/SKILL.md` teaches an agent driving argent how to run the whole check. Copy that
directory into the other project's `.claude/skills/` and replace `<pulsar>` in it with the path to a Pulsar
checkout.

```sh
cp -R <pulsar>/tools/haptics-verify/skill/verify-haptics <project>/.claude/skills/
```

## Signal processing

- At 100 Hz the actuator's vibration (~150–250 Hz) is aliased into wide-band sample-to-sample jitter.
  The first difference of each axis keeps it and drops slow motion, and each axis is normalized by its quiet
  noise. Two views are built from that:
  - **Main axis:** each axis is weighted by how much it responded in this capture. On an iPhone 14 that is
    gyro Z ≈ 60–85 %; the accelerometer barely sees anything. This view suits strong patterns and taps.
  - **All gyro axes, weighted equally:** which axis the actuator shakes depends on sharpness and on taps
    versus sustained vibration, so this view catches soft haptics the main axis misses.

  Each play is judged on the view where it stands out more. The quiet stretches are judged the same way
  (a max statistic), so looking twice doesn't inflate the p-value.
- The expected response is computed from the pattern: intensity over time mapped through the sensors'
  sensitivity floor, which depends on sharpness (see `src/expected.mjs`).
- The actuator latency (40–150 ms, typically 50–70 ms) is found by sliding the expected envelope over the
  measured one. The matched-filter score at that lag is compared with the same pattern placed over up to
  100 quiet stretches of the capture, which gives an empirical p-value (`p`) that the vibration is real.
- `RealtimeComposer` calls are judged too: each `playDiscrete` as a one-tap pattern, and each run of `set`
  calls up to `stop` as a stepped continuous pattern.
- Repeated plays of the same preset are combined (Fisher's method on their p-values). A haptic too soft to
  confirm from one play can still be confirmed as "felt" from several.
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
| `dropped` | nothing felt, and haptics were unavailable or the engine was not running when it played |
| `not-felt` | nothing felt, though the pattern is strong enough to be seen |
| `below-sensitivity` | nothing felt, but the pattern is too soft for the sensors to tell |
| `inconclusive` | nothing felt, but the phone was being moved at the time |
| `quiet` / `false-positive` | for `note("control-silent")` markers: nothing / something vibrated |

## Limits

- Soft haptics are the hard limit on iPhone. Measured over two shuffled runs of 102 soft trials each, with 60
  silent controls (1 false alarm in 60):
  - **Sustained vibration:** found reliably from intensity 0.2 at sharpness 1 and 0.3 at sharpness 0.5.
    At sharpness 0 it is unreliable even at 0.3.
  - **Single taps:** found most of the time only at 0.5 and sharpness 0.
  - **Soft presets:** `Drone` 6/6, `Feather` 5/6, `Breath` 3/6, `Rain` 0/6.

  Repeating a soft haptic and reading the combined verdict helps: Drone and Feather are confirmed in every
  run, Breath in one of two.
- The microphone was tried and doesn't help in an ordinary room. Its 60–700 Hz level barely correlates with
  the gyro's vibration signal (r ≈ 0.05), and room noise sets the false-alarm bar too high. It also needs a
  permission and an Info.plist key, so it is not part of the capture.
- The phone must be still: lying on a desk works best. Handling it adds noise, which shows up as a raised
  threshold or `inconclusive`. Keep ~1 s of quiet before each haptic and some idle time in the run (the
  quiet stretches are the null distribution).
- Ambient vibration and other apps' haptics are not distinguished from Pulsar's.
- The sensitivity floors were measured on one iPhone 14 lying on a desk. Other models need a Sensor Lab run
  (`iOS/PulsarApp`, "Sensor Lab" tab) to check them.
- Android floors were measured on a Pixel 10 lying on a desk (200 Hz, the gyroscope and the accelerometer
  both see the actuator). It is far more sensitive than the iPhone. Over 102 shuffled soft trials with
  30 silent controls (0 false alarms):
  - **Sustained vibration:** found reliably from intensity 0.15 at sharpness 0 and 0.5, and 0.3 at sharpness 1.
  - **Single taps:** found reliably from 0.2, and from 0.1 at sharpness 1.
  - **Soft presets:** `Rain`, `Breath`, `Drone` and `Feather` 3/3 each. The calibration presets are all `played`.

  Weaker actuators, such as timing-only ERMs on budget phones, will be less visible than a Pixel's. Expect
  `not-felt` there for soft haptics until their floors are measured with the Sensor Lab in
  `Android/PulsarApp` ("Sensors" tab).
- Android's `PatternComposer.stop()` stops the vibrator for every pattern, so on Android any `stop` cuts the
  play in progress; on iOS it must come from the same preset.

## Tests

```sh
cd tools/haptics-verify && npm test
```
