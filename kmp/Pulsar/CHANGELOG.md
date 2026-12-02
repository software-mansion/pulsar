# Changelog

All notable changes to the Pulsar Kotlin Multiplatform library are documented here.

## Unreleased

### Fixed

- **iOS: a pattern played while the haptic engine was starting was lost**: the first haptic after launch, after
  `stopHaptics()` or after re-enabling haptics. Such a play now starts once the engine runs, unless it would start more
  than 1 s late, or haptics, its player or the engine start are stopped first.
- **iOS: a pattern parsed while the app was inactive stayed silent until relaunch.** The pattern composer only created
  its players at parse time, which is skipped while the app isn't active (a background launch, or mid-resign), and
  `play()` never retried. `play()` now creates any missing player.
- **iOS: the haptic engine is created and started off the main thread** (#315), so a slow haptic server no longer
  blocks the UI, and the engine is restarted instead of recreated on activation.
