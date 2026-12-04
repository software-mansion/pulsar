# Changelog

All notable changes to the Pulsar iOS SDK are documented here.

## Unreleased

### Added

- **Sensor capture for checking on a real device that haptics were felt.** Launched with `-PulsarSensorCapture YES`,
  Pulsar records the accelerometer, the gyroscope and every haptic it plays to
  `Library/Caches/PulsarSensorCapture/session.log`; `tools/haptics-verify` pulls and analyzes it. Off by default.
- **`SeekablePatternPlayer`** (`Pulsar.getSeekablePatternPlayer()`) plays a pattern in time with another clock, such
  as a video's: it parses once, starts at a host time, and seeks, resumes or changes rate in place. Its continuous layer
  isn't cut off at 30 s.

### Changed

- `PatternData`, `ContinuousPattern`, `ValuePoint` and `DiscretePoint` are now `final` and `Sendable`, so they can no
  longer be subclassed.

### Fixed

- **A pattern parsed while haptics couldn't play stayed silent until it was parsed again.** `PatternComposer` only
  created its players at parse time, which is skipped while the app isn't active (a background launch, or mid-resign)
  or haptics are disabled, and `play()` never retried, so presets first used then stayed silent for good. `play()` now
  creates any missing player.
- The haptic engine is created and started off the main thread, so a slow haptic server no longer hangs the app on
  the first haptic or when it becomes active (#302). Haptics requested while the engine is starting are dropped. A
  pattern's sound is registered once the engine runs, on its next play, so patterns with sound don't wait either.
- An engine that fails to be created is retried only when the app becomes active again, the engine resets or haptics
  are re-enabled, instead of on every haptic. An existing engine that fails to restart is replaced with a new one.
- The engine is restarted, not recreated, when the app becomes active and after an engine reset, and sounds are
  registered again after a reset.
- React Native: parsing a pattern no longer crashes with `EXC_BAD_ACCESS` in the engine wrapper's player registry
  (#305). Synchronous methods run on the JavaScript thread, so `PatternComposer` now prepares a pattern there
  (`prepare` / `prepareWithSound`, safe on any thread) and creates its players on the main thread (`apply`), without
  blocking either thread. The rest of `PatternComposer` and `HapticEngineWrapper` are main-thread only, and the
  wrapper now asserts it in debug builds.

### Changed (CocoaPods only — breaking)

- **The CocoaPod is renamed `Pulsar-haptics` → `PulsarHaptics`**, and its module is
  now `PulsarHaptics` (the pod no longer overrides `module_name`). Pod name and
  module name now agree, which is what makes the pod build under **all** CocoaPods
  linkage modes — including `use_frameworks!` (`:linkage => :static` and
  `:dynamic`), where the previous `Pulsar-haptics` pod with a `module_name = 'Pulsar'`
  override failed to compile (`'Pulsar-Swift.h' file not found`).

  **Migration (CocoaPods):**
  - `pod 'Pulsar-haptics'` → `pod 'PulsarHaptics'`
  - `import Pulsar_haptics` (or `import Pulsar`) → `import PulsarHaptics`

  This is a compile-time change only; the public API is unchanged (`Pulsar()`,
  `getPresets()`, …). **Swift Package Manager is unaffected** — it still exposes the
  module as `Pulsar`, so SPM users keep `import Pulsar`.
