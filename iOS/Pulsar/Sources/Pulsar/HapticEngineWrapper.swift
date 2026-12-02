import Foundation
import CoreHaptics
import SwiftUI

/// Must be used on the main thread, except `isHapticsSupported()`, which is safe from any thread.
/// Hosts that receive calls on another thread (such as synchronous React Native methods, which run
/// on the JavaScript thread) hop to the main queue before calling in.
public final class HapticEngineWrapper: @unchecked Sendable {
  // `@unchecked Sendable` is justified: all mutable state is touched only on
  // the main thread (see `setupEngineHandlers()` comment for details). The
  // conformance lets us capture `self` into the main-actor closures used to
  // serialize CoreHaptics callbacks back onto the main thread.
  private var engine: CHHapticEngine?
  private var initialized = false
  private(set) var isHapticsEnabled = true
  private var isAppActiveCache = false
  private var appLifecycleTrackingBootstrapped = false
  private var playerRegistry: [Int: CHHapticPatternPlayer] = [:]
  private var playerCreationOrder: [Int] = []
  private let playerLimit = 20
  private var nextPlayerId = 0
  private var cachedRealtimePlayer: CHHapticAdvancedPatternPlayer?
  // `CHHapticEngine()` and `start()` can block for seconds (e.g. when the haptic
  // server is slow to answer), so they run on this queue instead of the main thread.
  private let engineQueue = DispatchQueue(label: "com.swmansion.pulsar.engine", qos: .userInitiated)
  // The start in flight, if any. Cleared on shutdown, so that a start which finishes
  // afterwards is discarded.
  private var pendingStart: PendingEngineStart?
  // Set by a stop while starting: the engine is kept, but stopped once the start finishes,
  // unless haptics are requested again before that.
  private var isPendingStartCancelled = false
  // Devices that fail to create an engine tend to fail every time, so a failed creation is
  // retried only after something changes: activation, an engine reset or re-enabling haptics.
  private var startFailed = false
  // Bumped whenever audio resources registered earlier stop being valid (a new engine or a reset).
  private(set) var engineGeneration = 0
  // Hardware support can't change while the app runs, so CoreHaptics is asked once rather
  // than on every haptic. Immutable, so synchronous host methods can read it from any thread.
  private let supportsHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
  private var installedEngineID = 0
  // Plays requested while the engine starts, started once it runs. Stopping haptics, the
  // player or a failed start drops them.
  private var queuedPlays: [QueuedPlay] = []
  // A queued play that would start later than this after it was requested is dropped instead:
  // a haptic that lags its trigger by more than this no longer reads as feedback for it.
  var maxQueuedPlayDelay: TimeInterval = 1

  public init() {}

  deinit {
    if !initialized { return }
    engine?.stop()
  }
}

// MARK: - Public API

public extension HapticEngineWrapper {

  func enableHaptics(_ state: Bool) {
    assertMainThread()
    guard isHapticsEnabled != state else { return }

    isHapticsEnabled = state

    if !isHapticsEnabled {
      stopHaptics()
    } else {
      bootstrapAppLifecycleTrackingIfNeeded()
      startFailed = false
      startEngine()
    }
  }

  func stopHaptics() {
    assertMainThread()
    clearPlayerState(stopPlayers: true)
    engine?.stop()
    initialized = false
    isPendingStartCancelled = true
  }

  func shutDownEngine() {
    assertMainThread()
    stopHaptics()
    engine = nil
    pendingStart = nil
  }

  func createPlayer(pattern: CHHapticPattern?) -> Int? {
    assertMainThread()
    bootstrapAppLifecycleTrackingIfNeeded()
    guard canPlayHaptics() else { return nil }

    startEngine()
    // While the engine is still starting, hand out an id without a player.
    // `playPlayer(id:pattern:)` builds the player from the pattern once the engine runs.
    guard initialized else { return reservePlayerId() }
    guard let player = buildPatternPlayer(pattern: pattern) else { return nil }

    return registerPlayer(player)
  }

  /// Returns `nil` without waiting while the engine is still starting.
  /// The id is valid only while `engineGeneration` stays the same.
  func registerAudioResource(url: URL) -> CHHapticAudioResourceID? {
    assertMainThread()
    bootstrapAppLifecycleTrackingIfNeeded()
    guard canPlayHaptics() else { return nil }

    startEngine()
    do {
      return try runningEngine?.registerAudioResource(url, options: [:])
    } catch {
      print("Error registering audio resource: \(error.localizedDescription)")
      return nil
    }
  }

  func unregisterAudioResource(_ id: CHHapticAudioResourceID) {
    assertMainThread()
    do {
      try engine?.unregisterAudioResource(id)
    } catch {
      print("Error unregistering audio resource: \(error.localizedDescription)")
    }
  }

  func getRealtimePlayer() -> CHHapticAdvancedPatternPlayer? {
    assertMainThread()
    bootstrapAppLifecycleTrackingIfNeeded()
    guard canPlayHaptics() else { return nil }

    startEngine()
    if let player = cachedRealtimePlayer {
      return player
    }

    let player = makeRealtimePlayer()
    cachedRealtimePlayer = player
    return player
  }

  func playPlayer(id: Int, pattern: CHHapticPattern? = nil) {
    assertMainThread()
    bootstrapAppLifecycleTrackingIfNeeded()
    guard canPlayHaptics() else { return }

    if let player = playerRegistry[id] {
      startPlayer(player, errorPrefix: "Error starting player")
      return
    }

    guard let pattern else { return }

    startEngine()
    guard initialized else {
      queuePlayUntilEngineStarts(id: id, pattern: pattern)
      return
    }
    guard let player = buildPatternPlayer(pattern: pattern) else { return }

    registerRecreatedPlayer(player, for: id)
    startPlayer(player, errorPrefix: "Error starting recreated player")
  }

  func stopPlayer(id: Int) {
    assertMainThread()
    dropQueuedPlay(id: id)
    guard let player = playerRegistry[id] else { return }
    stopPlayer(player, errorPrefix: "Error stopping player")
    unregisterPlayer(id)
  }

  func removePlayer(id: Int) {
    assertMainThread()
    dropQueuedPlay(id: id)
    if let player = playerRegistry[id] {
      try? player.stop(atTime: 0)
    }

    unregisterPlayer(id)
  }
}

// MARK: - Internal State

extension HapticEngineWrapper {

  func updatePlaybackAvailability(for state: UIApplication.State) {
    isAppActiveCache = state == .active
  }

  var isEngineRunning: Bool {
    initialized
  }

  /// Starts the engine in the background unless it is running or starting already.
  func prepareEngine() {
    assertMainThread()
    bootstrapAppLifecycleTrackingIfNeeded()
    startEngine()
  }

  func canPlayHaptics() -> Bool {
    isHapticsEnabled && isAppActive() && isHapticsSupported()
  }

  func isAppActive() -> Bool {
    return isAppActiveCache
  }

  func isHapticsSupported() -> Bool {
    supportsHaptics
  }
}

// MARK: - Threading

private extension HapticEngineWrapper {

  func assertMainThread(_ function: StaticString = #function) {
    assert(Thread.isMainThread, "HapticEngineWrapper.\(function) must be called on the main thread")
  }
}

// MARK: - App Lifecycle

private extension HapticEngineWrapper {

  func registerAppLifecycleObservers() {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(appWillResignActive),
      name: UIApplication.willResignActiveNotification,
      object: nil
    )
  }

  @objc func appDidEnterBackground() {
    updatePlaybackAvailability(for: .background)
    suspendHaptics()
  }

  @objc func appWillEnterForeground() {
    // UIApplication lifecycle notifications are posted on the main thread.
    let state = MainActor.assumeIsolated { UIApplication.shared.applicationState }
    updatePlaybackAvailability(for: state)
  }

  @objc func appDidBecomeActive() {
    updatePlaybackAvailability(for: .active)
    // Restart the existing engine: creating a new one can block for seconds.
    startFailed = false
    startEngine()
  }

  @objc func appWillResignActive() {
    updatePlaybackAvailability(for: .inactive)
    suspendHaptics()
  }

  func suspendHaptics() {
    stopHaptics()
  }
}

// MARK: - Engine Lifecycle

private extension HapticEngineWrapper {

  var runningEngine: CHHapticEngine? {
    initialized ? engine : nil
  }

  func startEngine() {
    guard !initialized, !startFailed, canPlayHaptics() else { return }
    isPendingStartCancelled = false
    guard pendingStart == nil else { return }

    let start = PendingEngineStart(engine: engine)
    pendingStart = start
    engineQueue.async { [weak self] in
      start.run()
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          start.stopStartedEngine()
          return
        }
        self.finishStartingEngine(start)
      }
    }
  }

  func finishStartingEngine(_ start: PendingEngineStart) {
    guard start === pendingStart, let result = start.result else {
      start.stopStartedEngine()
      return
    }

    pendingStart = nil
    switch result {
    case .success(let started):
      if started !== engine {
        engine = started
        engineGeneration += 1
        setupEngineHandlers()
      }
      if isPendingStartCancelled {
        started.stop()
      } else {
        initialized = true
        startQueuedPlays()
      }
    case .failure(let error):
      print("Error starting engine: \(error.localizedDescription)")
      engine = nil
      if start.createsEngine {
        startFailed = true
        queuedPlays.removeAll()
      } else if !isPendingStartCancelled {
        // The system may have destroyed the engine that failed to restart, so try a new one.
        startEngine()
      }
    }
  }

  func bootstrapAppLifecycleTrackingIfNeeded() {
    guard !appLifecycleTrackingBootstrapped else { return }
    appLifecycleTrackingBootstrapped = true
    seedAppActiveCache()
    registerAppLifecycleObservers()
  }

  func seedAppActiveCache() {
    let read = { MainActor.assumeIsolated { UIApplication.shared.applicationState == .active } }
    isAppActiveCache = Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
  }

  func setupEngineHandlers() {
    // CoreHaptics invokes these handlers from an internal background queue.
    // All other state in this object (engine, initialized, playerRegistry,
    // playerCreationOrder, cachedRealtimePlayer) is read & written from the
    // main thread — public methods run on the RN module's main methodQueue,
    // and UIApplication.* notifications post on main. Hop the handler bodies
    // to main so that all mutations of shared state remain serialized on a
    // single thread; otherwise the BG handler can race with a main-thread
    // call into createPlayer / playPlayer / stopHaptics and crash on a
    // concurrent Dictionary mutation.
    //
    // Use `DispatchQueue.main.async` rather than `Task { @MainActor }` so the
    // handler bodies stay strictly ordered FIFO with the rest of the main
    // queue's work (e.g. RN bridge calls dispatched on `main` from
    // `Haptics.mm`). Capturing `self` into the GCD closure is allowed under
    // Swift 6 because the class is `@unchecked Sendable`; no actor hop is
    // needed because the stored properties touched here are non-isolated.
    //
    // Handlers of an engine that has since been dropped or replaced are ignored.
    installedEngineID += 1
    let engineID = installedEngineID

    engine?.stoppedHandler = { [weak self] _ in
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isInstalledEngine(engineID) else { return }
        self.initialized = false
        self.clearPlayerState(stopPlayers: false)
      }
    }

    // After a reset, players and audio resources are gone, but the engine itself
    // can be started again, which avoids creating a new one.
    engine?.resetHandler = { [weak self] in
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isInstalledEngine(engineID) else { return }
        self.initialized = false
        self.clearPlayerState(stopPlayers: false)
        self.engineGeneration += 1
        self.startFailed = false
        self.startEngine()
      }
    }
  }

  func isInstalledEngine(_ engineID: Int) -> Bool {
    engine != nil && installedEngineID == engineID
  }
}

// MARK: - Player Management

private extension HapticEngineWrapper {

  func buildPatternPlayer(pattern: CHHapticPattern?) -> CHHapticPatternPlayer? {
    do {
      return try runningEngine?.makePlayer(with: pattern ?? CHHapticPattern(events: [], parameters: []))
    } catch {
      print("Error making pattern: \(error.localizedDescription)")
      return nil
    }
  }

  func makeRealtimePlayer() -> CHHapticAdvancedPatternPlayer? {
    let intensityParam = CHHapticEventParameter(parameterID: .hapticIntensity, value: 1)
    let sharpnessParam = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0)
    let event = CHHapticEvent(
      eventType: .hapticContinuous,
      parameters: [intensityParam, sharpnessParam],
      relativeTime: 0,
      duration: 100
    )

    do {
      let pattern = try CHHapticPattern(events: [event], parameters: [])
      return try runningEngine?.makeAdvancedPlayer(with: pattern)
    } catch {
      print("Error creating realtime player: \(error.localizedDescription)")
      return nil
    }
  }

  func clearPlayerState(stopPlayers: Bool) {
    if stopPlayers {
      stopAllRegisteredPlayers()
      try? cachedRealtimePlayer?.stop(atTime: 0)
    }

    playerRegistry.removeAll()
    playerCreationOrder.removeAll()
    cachedRealtimePlayer = nil
    queuedPlays.removeAll()
  }

  func stopAllRegisteredPlayers() {
    for player in playerRegistry.values {
      try? player.stop(atTime: 0)
    }
  }

  func registerPlayer(_ player: CHHapticPatternPlayer) -> Int {
    evictOldestPlayerIfNeeded()

    let id = reservePlayerId()
    playerRegistry[id] = player
    playerCreationOrder.append(id)
    return id
  }

  func reservePlayerId() -> Int {
    let id = nextPlayerId
    nextPlayerId += 1
    return id
  }

  func registerRecreatedPlayer(_ player: CHHapticPatternPlayer, for id: Int) {
    evictOldestPlayerIfNeeded()
    playerRegistry[id] = player
    playerCreationOrder.append(id)
  }

  func unregisterPlayer(_ id: Int) {
    playerRegistry.removeValue(forKey: id)
    playerCreationOrder.removeAll { $0 == id }
  }

  func evictOldestPlayerIfNeeded() {
    guard playerRegistry.count >= playerLimit else { return }

    let oldestId = playerCreationOrder.removeFirst()
    if let player = playerRegistry[oldestId] {
      try? player.stop(atTime: 0)
    }
    playerRegistry.removeValue(forKey: oldestId)
  }
}

// MARK: - Player Playback

private extension HapticEngineWrapper {

  func startPlayer(_ player: CHHapticPatternPlayer, errorPrefix: String) {
    do {
      try player.start(atTime: 0)
    } catch {
      print("\(errorPrefix): \(error.localizedDescription)")
    }
  }

  func stopPlayer(_ player: CHHapticPatternPlayer, errorPrefix: String) {
    do {
      try player.stop(atTime: 0)
    } catch {
      print("\(errorPrefix): \(error.localizedDescription)")
    }
  }

  func queuePlayUntilEngineStarts(id: Int, pattern: CHHapticPattern) {
    guard pendingStart != nil else { return }
    dropQueuedPlay(id: id)
    queuedPlays.append(QueuedPlay(id: id, pattern: pattern, requestedAt: ProcessInfo.processInfo.systemUptime))
  }

  func dropQueuedPlay(id: Int) {
    queuedPlays.removeAll { $0.id == id }
  }

  func startQueuedPlays() {
    let plays = queuedPlays
    queuedPlays.removeAll()
    let now = ProcessInfo.processInfo.systemUptime
    for play in plays {
      let delay = now - play.requestedAt
      guard delay <= maxQueuedPlayDelay else {
        print("Pulsar: dropped a haptic requested \(Int(delay * 1000)) ms before the engine started")
        continue
      }
      guard let player = buildPatternPlayer(pattern: play.pattern) else { continue }
      registerRecreatedPlayer(player, for: play.id)
      startPlayer(player, errorPrefix: "Error starting queued player")
    }
  }
}

private struct QueuedPlay {
  let id: Int
  let pattern: CHHapticPattern
  let requestedAt: TimeInterval
}

/// Creates (if needed) and starts an engine on `engineQueue`. `result` is written
/// there and read on main only from the block dispatched after `run()` returns.
private final class PendingEngineStart: @unchecked Sendable {
  private let engine: CHHapticEngine?
  private(set) var result: Result<CHHapticEngine, Error>?

  var createsEngine: Bool {
    engine == nil
  }

  init(engine: CHHapticEngine?) {
    self.engine = engine
  }

  func run() {
    result = Result {
      let engine = try self.engine ?? CHHapticEngine()
      try engine.start()
      return engine
    }
  }

  func stopStartedEngine() {
    if case .success(let engine) = result {
      engine.stop()
    }
  }
}
