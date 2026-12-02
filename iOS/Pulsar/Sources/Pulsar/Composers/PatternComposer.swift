import Foundation
import CoreHaptics
import UIKit
import AVFAudio

/// The engine-independent result of parsing a pattern: the haptic patterns, the simulated audio and the
/// trimmed sound file. Building it touches no shared state, so it can be done on any thread and then
/// applied to a `PatternComposer` on the main thread. It owns the trimmed sound file and removes it when
/// released.
public final class PreparedPattern: NSObject, @unchecked Sendable {
  // Immutable after init, so it can be handed from the thread that built it to the main thread.
  fileprivate let continuousPattern: CHHapticPattern?
  fileprivate let discreteHapticEvents: [CHHapticEvent]
  fileprivate let sound: PatternComposer.Sound?
  // For a pattern with sound, the simulated audio is rendered only if the sound can't be attached.
  fileprivate let audioBuffer: AVAudioPCMBuffer?
  fileprivate let simulatedAudioSource: PatternData?
  // A temp file holding the trimmed audio window, when `start`/`duration` were given
  // (Core Haptics registers an audio resource by URL only, so a windowed clip has to be
  // sliced to a file first).
  let tempAudioURL: URL?
  let source: PatternData

  fileprivate init(hapticsData: PatternData, sound: PatternComposer.Sound?, tempAudioURL: URL?, audioSimulator: AudioSimulator) {
    var discreteLine = DiscreteLine()
    let continuousLine = ContinuousLine()
    let intensityCurveLine = continuousLine.intensityCurveLine
    let sharpnessCurveLine = continuousLine.sharpnessCurveLine

    for discretePoint in hapticsData.discretePattern {
      discreteLine.addEvent(timestamp: discretePoint.time, intensity: discretePoint.amplitude, sharpness: discretePoint.frequency)
    }
    for intensityPoint in hapticsData.continuousPattern.amplitude {
      intensityCurveLine.addPoint(time: intensityPoint.time, value: intensityPoint.value)
    }
    for sharpnessPoint in hapticsData.continuousPattern.frequency {
      sharpnessCurveLine.addPoint(time: sharpnessPoint.time, value: sharpnessPoint.value)
    }

    continuousPattern = PreparedPattern.makeContinuousPattern(intensity: intensityCurveLine, sharpness: sharpnessCurveLine)
    discreteHapticEvents = discreteLine.getEvents
    self.sound = sound
    self.tempAudioURL = tempAudioURL
    source = hapticsData
    audioBuffer = sound == nil ? audioSimulator.parsePattern(from: hapticsData) : nil
    simulatedAudioSource = sound == nil ? nil : hapticsData
  }

  deinit {
    if let tempAudioURL {
      try? FileManager.default.removeItem(at: tempAudioURL)
    }
  }

  private static func makeContinuousPattern(
    intensity: IntensityCurveLineModifier,
    sharpness: SharpnessCurveLineModifier
  ) -> CHHapticPattern? {
    guard !intensity.isEmpty && !sharpness.isEmpty else { return nil }
    do {
      return try CHHapticPattern(
        events: [
          CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
              CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
              CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.0)
            ],
            relativeTime: 0,
            duration: max(intensity.getDuration(), sharpness.getDuration())
          )
        ],
        parameterCurves: [
          intensity.getCurve,
          sharpness.getCurve
        ]
      )
    } catch {
      print("Error playing pattern: \(error.localizedDescription)")
      return nil
    }
  }
}

/// Plays one parsed pattern. Like `HapticEngineWrapper`, it must be used on the main thread, except for
/// `prepare` and `prepareWithSound`, which can run on any thread.
public class PatternComposer: NSObject {
  private var engine: HapticEngineWrapper!
  private var audioSimulator: AudioSimulator!
  private var prepared: PreparedPattern?
  private var continuousPlayerId: Int?
  private var discretePlayerId: Int?
  private var discretePattern: CHHapticPattern?
  private var audioBuffer: AVAudioPCMBuffer?
  private var simulatedAudioSource: PatternData?
  private var audioResourceID: CHHapticAudioResourceID?
  // The engine generation the sound was last registered with. The engine may still be
  // starting when the pattern is parsed, so the sound is registered on a later play.
  private var soundEngineGeneration: Int?
  /// Names the pattern in the sensor capture.
  public var captureLabel: String?

  fileprivate struct Sound {
    let url: URL
    let volume: Float
    let offset: Double
  }

  public convenience init(engine: HapticEngineWrapper, audioSimulator: AudioSimulator) {
    self.init()
    self.engine = engine
    self.audioSimulator = audioSimulator
  }

  deinit {
    dispose()
  }

  /// `fromMs` starts the pattern that far into its own timeline.
  @objc public func parsePattern(hapticsData: PatternData, fromMs: Double = 0) {
    apply(prepare(hapticsData: hapticsData, fromMs: fromMs))
  }

  /// `start`/`duration` are the authored trim window in the file; `fromMs` seeks the whole
  /// preset, moving audio and haptics together.
  @objc public func parsePatternWithSound(hapticsData: PatternData, uri: String, volume: Float = 1, offset: Double = 0, start: Double = 0, duration: Double = 0, fromMs: Double = 0) {
    apply(prepareWithSound(hapticsData: hapticsData, uri: uri, volume: volume, offset: offset, start: start, duration: duration, fromMs: fromMs))
  }

  /// The thread-safe part of `parsePattern`: pass the result to `apply(_:)` on the main thread.
  @objc public func prepare(hapticsData: PatternData, fromMs: Double = 0) -> PreparedPattern {
    PreparedPattern(
      hapticsData: PatternSeek.pattern(hapticsData, from: fromMs),
      sound: nil,
      tempAudioURL: nil,
      audioSimulator: audioSimulator
    )
  }

  /// The thread-safe part of `parsePatternWithSound`: pass the result to `apply(_:)` on the main thread.
  @objc public func prepareWithSound(hapticsData: PatternData, uri: String, volume: Float = 1, offset: Double = 0, start: Double = 0, duration: Double = 0, fromMs: Double = 0) -> PreparedPattern {
    let window = PatternSeek.soundWindow(offset: offset, start: start, duration: duration, from: fromMs)
    let (sound, tempAudioURL) = PatternComposer.makeSound(
      uri: uri,
      volume: volume,
      offset: window.offset,
      start: window.start,
      duration: window.duration
    )
    return PreparedPattern(
      hapticsData: PatternSeek.pattern(hapticsData, from: fromMs),
      sound: sound,
      tempAudioURL: tempAudioURL,
      audioSimulator: audioSimulator
    )
  }

  /// Replaces the current pattern with `prepared` and creates its players.
  @objc public func apply(_ prepared: PreparedPattern) {
    releaseCurrentPattern()
    self.prepared = prepared
    if let pattern = prepared.continuousPattern {
      continuousPlayerId = engine.createPlayer(pattern: pattern)
    }
    registerSoundIfNeeded()
    buildDiscretePlayer()
    audioBuffer = prepared.audioBuffer
    simulatedAudioSource = prepared.simulatedAudioSource
  }

  public func playPattern(hapticsData: PatternData) {
    self.parsePattern(hapticsData: hapticsData)
    self.play()
  }

  private static func makeSound(uri: String, volume: Float, offset: Double, start: Double, duration: Double) -> (Sound?, URL?) {
    guard let sourceURL = PatternComposer.resolveSoundURL(uri) else {
      print("Pulsar: could not resolve sound uri: \(uri)")
      return (nil, nil)
    }
    var tempAudioURL: URL?
    if start > 0 || duration > 0 {
      tempAudioURL = PatternComposer.sliceAudioToTempFile(sourceURL, startMs: start, durationMs: duration)
    }
    return (Sound(url: tempAudioURL ?? sourceURL, volume: volume, offset: offset), tempAudioURL)
  }

  /// Returns whether the sound was (re)registered, which makes the discrete pattern outdated.
  @discardableResult
  private func registerSoundIfNeeded() -> Bool {
    guard let sound = prepared?.sound else { return false }
    engine.prepareEngine()
    guard engine.isEngineRunning, soundEngineGeneration != engine.engineGeneration else { return false }
    soundEngineGeneration = engine.engineGeneration
    audioResourceID = engine.registerAudioResource(url: sound.url)
    return true
  }

  private func makeAudioEvent() -> CHHapticEvent? {
    guard let sound = prepared?.sound, let audioResourceID else { return nil }
    return CHHapticEvent(
      audioResourceID: audioResourceID,
      parameters: [CHHapticEventParameter(parameterID: .audioVolume, value: sound.volume)],
      relativeTime: max(0, sound.offset) / 1000.0
    )
  }

  private func buildDiscretePlayer() {
    if let id = discretePlayerId { engine.removePlayer(id: id) }
    discretePlayerId = nil
    discretePattern = nil

    let events = (prepared?.discreteHapticEvents ?? []) + (makeAudioEvent().map { [$0] } ?? [])
    guard !events.isEmpty else { return }
    do {
      let pattern = try CHHapticPattern(events: events, parameters: [])
      discretePattern = pattern
      discretePlayerId = engine.createPlayer(pattern: pattern)
    } catch {
      print("Error playing pattern: \(error.localizedDescription)")
    }
  }

  static func sliceAudioToTempFile(_ sourceURL: URL, startMs: Double, durationMs: Double) -> URL? {
    do {
      let file = try AVAudioFile(forReading: sourceURL)
      let format = file.processingFormat
      let sampleRate = format.sampleRate
      let totalFrames = file.length

      let startFrame = max(0, min(totalFrames, AVAudioFramePosition((startMs / 1000.0) * sampleRate)))
      let requested = durationMs > 0 ? AVAudioFramePosition((durationMs / 1000.0) * sampleRate) : totalFrames - startFrame
      let frameCount = AVAudioFrameCount(max(0, min(requested, totalFrames - startFrame)))
      if frameCount == 0 { return nil }

      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
      file.framePosition = startFrame
      try file.read(into: buffer, frameCount: frameCount)

      let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("pulsar-audio-\(UUID().uuidString).caf")
      let out = try AVAudioFile(forWriting: tempURL, settings: format.settings)
      try out.write(from: buffer)
      return tempURL
    } catch {
      print("Pulsar: could not slice audio window: \(error.localizedDescription)")
      return nil
    }
  }

  private func releaseCurrentPattern() {
    if let id = continuousPlayerId { engine.removePlayer(id: id) }
    if let id = discretePlayerId { engine.removePlayer(id: id) }
    continuousPlayerId = nil
    discretePlayerId = nil
    discretePattern = nil

    if let id = audioResourceID, soundEngineGeneration == engine.engineGeneration {
      engine.unregisterAudioResource(id)
    }
    audioResourceID = nil
    soundEngineGeneration = nil
    prepared = nil
  }

  @objc public func play() {
    markCapture("play")
    if registerSoundIfNeeded() {
      buildDiscretePlayer()
    }
    playSimulatedAudioIfNeeded()
    playLayer(playerId: &continuousPlayerId, pattern: prepared?.continuousPattern)
    playLayer(playerId: &discretePlayerId, pattern: discretePattern)
  }

  /// `parse` can't create players while the app is inactive (e.g. a background launch), so a
  /// layer that was parsed then gets its player here instead of staying silent for good.
  private func playLayer(playerId: inout Int?, pattern: CHHapticPattern?) {
    guard let pattern else { return }
    if playerId == nil {
      playerId = engine.createPlayer(pattern: pattern)
    }
    if let id = playerId { engine.playPlayer(id: id, pattern: pattern) }
  }

  @objc public func playAudioOnly() {
    markCapture("play-audio-only")
    playSimulatedAudioIfNeeded()
  }

  private func playSimulatedAudioIfNeeded() {
    guard audioResourceID == nil else { return }
    if let data = simulatedAudioSource {
      audioBuffer = audioSimulator.parsePattern(from: data)
      simulatedAudioSource = nil
    }
    audioSimulator.play(buffer: audioBuffer)
  }

  private func markCapture(_ type: String) {
    guard let capture = SensorCapture.shared else { return }
    var fields: [String: Any] = [
      "label": captureLabel ?? "",
      "engineRunning": engine.isEngineRunning,
      "canPlay": engine.canPlayHaptics(),
      "hasSound": prepared?.sound != nil,
    ]
    if let source = prepared?.source { fields["pattern"] = SensorCapture.encode(source) }
    capture.mark(type, fields)
  }

  @objc public func stop() {
    SensorCapture.shared?.mark("stop", ["label": captureLabel ?? ""])
    audioSimulator.stop()
    if let id = continuousPlayerId { engine.stopPlayer(id: id) }
    if let id = discretePlayerId { engine.stopPlayer(id: id) }
  }

  static func resolveSoundURL(_ uri: String) -> URL? {
    if uri.hasPrefix("file://") { return URL(string: uri) }
    if FileManager.default.fileExists(atPath: uri) { return URL(fileURLWithPath: uri) }
    let ns = uri as NSString
    let name = ns.deletingPathExtension
    let ext = ns.pathExtension.isEmpty ? "wav" : ns.pathExtension
    return Bundle.main.url(forResource: name, withExtension: ext)
  }

  @objc public func dispose() {
    stop()
    releaseCurrentPattern()
    audioBuffer = nil
    simulatedAudioSource = nil
  }
}
