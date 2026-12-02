import Foundation
import CoreHaptics
import UIKit
import AVFAudio

public class PatternComposer: NSObject {
  private var engine: HapticEngineWrapper!
  private var discreteLine = DiscreteLine()
  private var continuousLine = ContinuousLine()
  private var continuousPlayerId: Int?
  private var discretePlayerId: Int?
  private var continuousPattern: CHHapticPattern?
  private var discretePattern: CHHapticPattern?
  private var audioBuffer: AVAudioPCMBuffer?
  private var audioSimulator: AudioSimulator!
  // For a pattern with sound, the simulated audio is rendered only if the sound can't be attached.
  private var simulatedAudioSource: PatternData?
  // A temp file holding the trimmed audio window, when `start`/`duration` were given
  // (Core Haptics registers an audio resource by URL only, so a windowed clip has to be
  // sliced to a file first). Removed on the next parse and on dispose.
  private var tempAudioURL: URL?
  private var sound: Sound?
  private var discreteHapticEvents: [CHHapticEvent] = []
  private var audioResourceID: CHHapticAudioResourceID?
  // The engine generation the sound was last registered with. The engine may still be
  // starting when the pattern is parsed, so the sound is registered on a later play.
  private var soundEngineGeneration: Int?

  private struct Sound {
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
    releaseCurrentPattern()
    parse(hapticsData: PatternSeek.pattern(hapticsData, from: fromMs))
  }

  /// `start`/`duration` are the authored trim window in the file; `fromMs` seeks the whole
  /// preset, moving audio and haptics together.
  @objc public func parsePatternWithSound(hapticsData: PatternData, uri: String, volume: Float = 1, offset: Double = 0, start: Double = 0, duration: Double = 0, fromMs: Double = 0) {
    releaseCurrentPattern()
    let window = PatternSeek.soundWindow(offset: offset, start: start, duration: duration, from: fromMs)
    sound = makeSound(
      uri: uri,
      volume: volume,
      offset: window.offset,
      start: window.start,
      duration: window.duration
    )
    parse(hapticsData: PatternSeek.pattern(hapticsData, from: fromMs))
  }

  private func parse(hapticsData: PatternData) {
    discreteLine.reset()
    continuousLine.reset()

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

    do {
      if (!intensityCurveLine.isEmpty && !sharpnessCurveLine.isEmpty) {
        let pattern = try CHHapticPattern(
          events: [
            CHHapticEvent(
              eventType: .hapticContinuous,
              parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: 1.0),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.0)
              ],
              relativeTime: 0,
              duration: max(intensityCurveLine.getDuration(), sharpnessCurveLine.getDuration())
            )
          ],
          parameterCurves: [
            intensityCurveLine.getCurve,
            sharpnessCurveLine.getCurve
          ]
        )
        continuousPattern = pattern
        continuousPlayerId = engine.createPlayer(pattern: pattern)
      }
    } catch {
      print("Error playing pattern: \(error.localizedDescription)")
    }

    discreteHapticEvents = discreteLine.getEvents
    registerSoundIfNeeded()
    buildDiscretePlayer()

    audioBuffer = sound == nil ? audioSimulator.parsePattern(from: hapticsData) : nil
    simulatedAudioSource = sound == nil ? nil : hapticsData
  }

  public func playPattern(hapticsData: PatternData) {
    self.parsePattern(hapticsData: hapticsData)
    self.play()
  }

  private func makeSound(uri: String, volume: Float, offset: Double, start: Double, duration: Double) -> Sound? {
    guard let sourceURL = PatternComposer.resolveSoundURL(uri) else {
      print("Pulsar: could not resolve sound uri: \(uri)")
      return nil
    }
    var url = sourceURL
    if start > 0 || duration > 0 {
      if let windowed = PatternComposer.sliceAudioToTempFile(sourceURL, startMs: start, durationMs: duration) {
        tempAudioURL = windowed
        url = windowed
      }
    }
    return Sound(url: url, volume: volume, offset: offset)
  }

  /// Returns whether the sound was (re)registered, which makes the discrete pattern outdated.
  @discardableResult
  private func registerSoundIfNeeded() -> Bool {
    guard let sound else { return false }
    engine.prepareEngine()
    guard engine.isEngineRunning, soundEngineGeneration != engine.engineGeneration else { return false }
    soundEngineGeneration = engine.engineGeneration
    audioResourceID = engine.registerAudioResource(url: sound.url)
    return true
  }

  private func makeAudioEvent() -> CHHapticEvent? {
    guard let sound, let audioResourceID else { return nil }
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

    let events = discreteHapticEvents + (makeAudioEvent().map { [$0] } ?? [])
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
    continuousPattern = nil
    discretePattern = nil

    if let id = audioResourceID, soundEngineGeneration == engine.engineGeneration {
      engine.unregisterAudioResource(id)
    }
    audioResourceID = nil
    soundEngineGeneration = nil
    sound = nil
    discreteHapticEvents = []
    if let url = tempAudioURL {
      try? FileManager.default.removeItem(at: url)
      tempAudioURL = nil
    }
  }

  @objc public func play() {
    if registerSoundIfNeeded() {
      buildDiscretePlayer()
    }
    playSimulatedAudioIfNeeded()
    playLayer(playerId: &continuousPlayerId, pattern: continuousPattern)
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

  @objc public func stop() {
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
