import Foundation
import CoreHaptics
import ObjectiveC

/// A swizzled stand-in for CoreHaptics so the engine wrapper's *interaction* with CHHapticEngine
/// can be verified on the simulator (where the real engine can't initialize). The mock lets
/// `CHHapticEngine()` "succeed", makes `capabilitiesForHardware().supportsHaptics` report true, and
/// returns fake players that record every start/stop/sendParameters call.
///
/// Swizzling is process-global, so `install()`/`uninstall()` save and restore the original IMPs and
/// the mock suite runs serialized and in isolation from the real-behavior suites.
final class HapticMockRecorder {
    // Test-only global state. The mock suite is @Suite(.serialized) on the main actor; engine
    // creation and start run on the wrapper's engine queue, and tests read their effects only
    // after the wrapper has reported the start back on main.
    nonisolated(unsafe) static let shared = HapticMockRecorder()

    var enginesCreated = 0
    var startCalls = 0
    var playersCreated = 0
    var advancedPlayersCreated = 0
    var playerStarts = 0
    var playerStops = 0
    var sentParameters: [(intensity: Float, sharpness: Float)] = []
    /// `CHHapticEngine()` / `start()` calls made on the main thread.
    var engineCallsOnMainThread = 0
    var engineStops = 0
    var hardwareSupportQueries = 0
    var registeredAudioURLs: [URL] = []
    var unregisteredAudioResources: [CHHapticAudioResourceID] = []
    /// How long `start()` takes, to stand in for a slow haptic server.
    var startDelay: TimeInterval = 0
    /// How many of the upcoming `start()` calls fail.
    var startFailures = 0
    var engines: [CHHapticEngine] = []
    var advancedPlayers: [MockAdvancedPlayer] = []

    func reset() {
        engines.removeAll()
        advancedPlayers.removeAll()
        enginesCreated = 0
        startCalls = 0
        playersCreated = 0
        advancedPlayersCreated = 0
        playerStarts = 0
        playerStops = 0
        sentParameters.removeAll()
        engineCallsOnMainThread = 0
        engineStops = 0
        hardwareSupportQueries = 0
        registeredAudioURLs.removeAll()
        unregisteredAudioResources.removeAll()
        startDelay = 0
        startFailures = 0
    }
}

/// Fake `CHHapticPatternPlayer` — records start/stop.
final class MockPatternPlayer: NSObject {
    @objc func start(atTime time: TimeInterval) throws { HapticMockRecorder.shared.playerStarts += 1 }
    @objc func stop(atTime time: TimeInterval) throws { HapticMockRecorder.shared.playerStops += 1 }
    @objc var isMuted: Bool = false
}

/// Fake `CHHapticAdvancedPatternPlayer` — also records the dynamic parameters the realtime path sends.
final class MockAdvancedPlayer: NSObject {
    enum State { case created, playing, paused, stopped, cancelled }

    var state = State.created
    var seekOffsets: [TimeInterval] = []
    var resumeTimes: [TimeInterval] = []

    @objc func start(atTime time: TimeInterval) throws {
        HapticMockRecorder.shared.playerStarts += 1
        state = .playing
    }
    @objc func stop(atTime time: TimeInterval) throws {
        HapticMockRecorder.shared.playerStops += 1
        state = .stopped
    }
    @objc func pause(atTime time: TimeInterval) throws { state = .paused }
    @objc func resume(atTime time: TimeInterval) throws {
        resumeTimes.append(time)
        state = .playing
    }
    @objc func seek(toOffset offsetTime: TimeInterval) throws { seekOffsets.append(offsetTime) }
    @objc func cancel() throws { state = .cancelled }
    @objc var isMuted: Bool = false
    @objc var playbackRate: Float = 1
    @objc var completionHandler: ((Error?) -> Void)?

    @objc func sendParameters(_ parameters: [CHHapticDynamicParameter], atTime time: TimeInterval) throws {
        var intensity: Float = .nan
        var sharpness: Float = .nan
        for p in parameters {
            if p.parameterID == .hapticIntensityControl { intensity = p.value }
            if p.parameterID == .hapticSharpnessControl { sharpness = p.value }
        }
        HapticMockRecorder.shared.sentParameters.append((intensity, sharpness))
    }
}

enum CoreHapticsMock {
    nonisolated(unsafe) private static var saved: [(AnyClass, Selector, IMP)] = []
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        HapticMockRecorder.shared.reset()

        let engine: AnyClass = CHHapticEngine.self

        // capabilitiesForHardware().supportsHaptics -> true
        let cap = CHHapticEngine.capabilitiesForHardware() as AnyObject
        if let capCls: AnyClass = object_getClass(cap) {
            let supports: @convention(block) (AnyObject) -> Bool = { _ in
                HapticMockRecorder.shared.hardwareSupportQueries += 1
                return true
            }
            swizzle(capCls, NSSelectorFromString("supportsHaptics"), supports)
        }

        // -initAndReturnError:  -> return self as a shell engine
        let initBlock: @convention(block) (AnyObject, UnsafeMutableRawPointer?) -> AnyObject? = { obj, _ in
            HapticMockRecorder.shared.enginesCreated += 1
            if Thread.isMainThread { HapticMockRecorder.shared.engineCallsOnMainThread += 1 }
            if let engine = obj as? CHHapticEngine { HapticMockRecorder.shared.engines.append(engine) }
            return obj
        }
        swizzle(engine, NSSelectorFromString("initAndReturnError:"), initBlock)

        // -startAndReturnError: -> YES after `startDelay`, or NO while `startFailures` remain
        let startBlock: @convention(block) (AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool = { _, error in
            let recorder = HapticMockRecorder.shared
            recorder.startCalls += 1
            if Thread.isMainThread { recorder.engineCallsOnMainThread += 1 }
            if recorder.startDelay > 0 { Thread.sleep(forTimeInterval: recorder.startDelay) }
            if recorder.startFailures > 0 {
                recorder.startFailures -= 1
                error?.pointee = NSError(domain: CHHapticError.errorDomain, code: CHHapticError.Code.serverInitFailed.rawValue)
                return false
            }
            return true
        }
        swizzle(engine, NSSelectorFromString("startAndReturnError:"), startBlock)

        // -stopWithCompletionHandler: -> recorded
        let stopBlock: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in
            HapticMockRecorder.shared.engineStops += 1
        }
        swizzle(engine, NSSelectorFromString("stopWithCompletionHandler:"), stopBlock)

        // -createPlayerWithPattern:error: -> fake pattern player
        let playerBlock: @convention(block) (AnyObject, AnyObject?, UnsafeMutableRawPointer?) -> AnyObject? = { _, _, _ in
            HapticMockRecorder.shared.playersCreated += 1
            return MockPatternPlayer()
        }
        swizzle(engine, NSSelectorFromString("createPlayerWithPattern:error:"), playerBlock)

        // -createAdvancedPlayerWithPattern:error: -> fake advanced player
        let advancedBlock: @convention(block) (AnyObject, AnyObject?, UnsafeMutableRawPointer?) -> AnyObject? = { _, _, _ in
            HapticMockRecorder.shared.advancedPlayersCreated += 1
            let player = MockAdvancedPlayer()
            HapticMockRecorder.shared.advancedPlayers.append(player)
            return player
        }
        swizzle(engine, NSSelectorFromString("createAdvancedPlayerWithPattern:error:"), advancedBlock)

        // -registerAudioResource:options:error: -> sequential ids
        let registerBlock: @convention(block) (AnyObject, NSURL, NSDictionary, UnsafeMutableRawPointer?) -> CHHapticAudioResourceID = { _, url, _, _ in
            HapticMockRecorder.shared.registeredAudioURLs.append(url as URL)
            return HapticMockRecorder.shared.registeredAudioURLs.count
        }
        swizzle(engine, NSSelectorFromString("registerAudioResource:options:error:"), registerBlock)

        // -unregisterAudioResource:error: -> YES
        let unregisterBlock: @convention(block) (AnyObject, CHHapticAudioResourceID, UnsafeMutableRawPointer?) -> Bool = { _, id, _ in
            HapticMockRecorder.shared.unregisteredAudioResources.append(id)
            return true
        }
        swizzle(engine, NSSelectorFromString("unregisterAudioResource:error:"), unregisterBlock)
    }

    static func uninstall() {
        for (cls, sel, imp) in saved.reversed() {
            if let m = class_getInstanceMethod(cls, sel) {
                method_setImplementation(m, imp)
            }
        }
        saved.removeAll()
        installed = false
    }

    private static func swizzle(_ cls: AnyClass, _ sel: Selector, _ block: Any) {
        guard let m = class_getInstanceMethod(cls, sel) else { return }
        let newImp = imp_implementationWithBlock(block)
        let old = method_setImplementation(m, newImp)
        saved.append((cls, sel, old))
    }
}
