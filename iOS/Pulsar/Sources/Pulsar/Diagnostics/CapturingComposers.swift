import Foundation
import ObjectiveC

final class CapturingComposerFactory: ComposerFactory, @unchecked Sendable {
  private let capture: SensorCapture

  init(_ capture: SensorCapture) {
    self.capture = capture
  }

  override func patternComposer(engine: HapticEngineWrapper, audioSimulator: AudioSimulator, name: String?) -> PatternComposer {
    let composer = CapturingPatternComposer(engine: engine, audioSimulator: audioSimulator)
    composer.capture = capture
    composer.observedEngine = engine
    composer.name = name ?? ""
    return composer
  }

  override func realtimeComposer(engine: HapticEngineWrapper) -> RealtimeComposer {
    CapturingRealtimeComposer(engine: engine, capture: capture)
  }
}

private final class CapturingPatternComposer: PatternComposer {
  nonisolated(unsafe) private static var sourcePatternKey: UInt8 = 0

  var capture: SensorCapture!
  var observedEngine: HapticEngineWrapper!
  var name = ""
  private var pattern: PatternData?

  override func prepare(hapticsData: PatternData, fromMs: Double = 0) -> PreparedPattern {
    remember(hapticsData, fromMs, in: super.prepare(hapticsData: hapticsData, fromMs: fromMs))
  }

  override func prepareWithSound(
    hapticsData: PatternData, uri: String, volume: Float = 1, offset: Double = 0, start: Double = 0, duration: Double = 0,
    fromMs: Double = 0
  ) -> PreparedPattern {
    let prepared = super.prepareWithSound(
      hapticsData: hapticsData, uri: uri, volume: volume, offset: offset, start: start, duration: duration, fromMs: fromMs
    )
    return remember(hapticsData, fromMs, in: prepared)
  }

  override func apply(_ prepared: PreparedPattern) {
    pattern = objc_getAssociatedObject(prepared, &Self.sourcePatternKey) as? PatternData
    super.apply(prepared)
  }

  override func play() {
    recordPlay("play")
    super.play()
  }

  override func playAudioOnly() {
    recordPlay("play-audio-only")
    super.playAudioOnly()
  }

  override func stop() {
    capture.mark("stop", ["label": name])
    super.stop()
  }

  private func remember(_ hapticsData: PatternData, _ fromMs: Double, in prepared: PreparedPattern) -> PreparedPattern {
    let seeked = PatternSeek.pattern(hapticsData, from: fromMs)
    objc_setAssociatedObject(prepared, &Self.sourcePatternKey, seeked, .OBJC_ASSOCIATION_RETAIN)
    return prepared
  }

  private func recordPlay(_ type: String) {
    var fields: [String: Any] = [
      "label": name,
      "hapticsAvailable": observedEngine.canPlayHaptics(),
      "engineRunning": observedEngine.isEngineRunning,
    ]
    if let pattern { fields["pattern"] = SensorCapture.encode(pattern) }
    capture.mark(type, fields)
  }
}

private final class CapturingRealtimeComposer: RealtimeComposer {
  private let capture: SensorCapture
  private let observedEngine: HapticEngineWrapper

  init(engine: HapticEngineWrapper, capture: SensorCapture) {
    self.capture = capture
    observedEngine = engine
    super.init(engine: engine)
  }

  override func set(amplitude: Float, frequency: Float) {
    capture.mark("realtime-set", levels(amplitude, frequency))
    super.set(amplitude: amplitude, frequency: frequency)
  }

  override func playDiscrete(amplitude: Float = 1.0, frequency: Float = 0.5) {
    capture.mark("realtime-discrete", levels(amplitude, frequency))
    super.playDiscrete(amplitude: amplitude, frequency: frequency)
  }

  override func stop() {
    if isActive { capture.mark("realtime-stop") }
    super.stop()
  }

  private func levels(_ amplitude: Float, _ frequency: Float) -> [String: Any] {
    ["amplitude": Double(amplitude), "frequency": Double(frequency), "hapticsAvailable": observedEngine.canPlayHaptics()]
  }
}
