import Foundation

class ComposerFactory: @unchecked Sendable {
  static let current: ComposerFactory = SensorCapture.shared.map(CapturingComposerFactory.init) ?? ComposerFactory()

  func patternComposer(engine: HapticEngineWrapper, audioSimulator: AudioSimulator, name: String?) -> PatternComposer {
    PatternComposer(engine: engine, audioSimulator: audioSimulator)
  }

  func realtimeComposer(engine: HapticEngineWrapper) -> RealtimeComposer {
    RealtimeComposer(engine: engine)
  }
}
