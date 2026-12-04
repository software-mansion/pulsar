import CoreHaptics
import UIKit

@objc public class Pulsar: NSObject {
  private var engine = HapticEngineWrapper()
  private var audioSimulator = AudioSimulator()
  private var presets: PresetsWrapper?
  private var realtimeComposer: RealtimeComposer!
  private let seekablePatternPlayers = SeekablePatternPlayerRegistry()
  
  @objc public override init() {
    realtimeComposer = ComposerFactory.current.realtimeComposer(engine: engine)
  }
  
  @objc public func getPresets() -> PresetsWrapper {
    if (presets == nil) {
      presets = PresetsWrapper(haptics: self)
    }
    return presets!
  }
  
  @objc public func getPatternComposer() -> PatternComposer {
    ComposerFactory.current.patternComposer(engine: engine, audioSimulator: audioSimulator, name: nil)
  }

  func getPatternComposer(name: String) -> PatternComposer {
    ComposerFactory.current.patternComposer(engine: engine, audioSimulator: audioSimulator, name: name)
  }
  
  @objc public func getRealtimeComposer() -> RealtimeComposer {
    return realtimeComposer
  }

  @objc public func getSeekablePatternPlayer() -> SeekablePatternPlayer {
    seekablePatternPlayers.makePlayer()
  }
  
  @objc public func preloadPresets(presetNames: Array<String>) {
    getPresets().preloadPresetByNames(presetNames)
  }
  
  @objc public var isHapticsEnabled: Bool {
    return engine.isHapticsEnabled
  }

  @objc public func enableHaptics(state: Bool) {
    engine.enableHaptics(state)
    seekablePatternPlayers.setHapticsEnabled(state)
  }
  
  @objc public func enableSound(state: Bool) {
    audioSimulator.enableSound(state)
  }
  
  @objc public func enableCache(state: Bool) {
    getPresets().enableCache(state: state)
  }
  
  @objc public func clearCache() {
    getPresets().resetCache()
  }
  
  @objc public func stopHaptics() {
    engine.stopHaptics()
    seekablePatternPlayers.pauseAll()
  }
  
  @objc public func shutDownEngine() {
    engine.shutDownEngine()
    seekablePatternPlayers.shutDownAll()
  }
  
  @objc public func isHapticsSupported() -> Bool {
    return engine.isHapticsSupported()
  }

  @objc public func hapticCapabilities() -> HapticCapabilities {
    let coreHapticsSupported = engine.isHapticsSupported()
    return HapticCapabilities(
      hasAmplitudeControl: coreHapticsSupported,
      hasPrimitiveSupport: coreHapticsSupported,
      isEnvelopeSupported: coreHapticsSupported,
      isFrequencyProfileSupported: false,
      minControlPointDurationMillis: 0
    )
  }

  @objc public func canPlayHaptics() -> Bool {
    return engine.canPlayHaptics()
  }
  
}
