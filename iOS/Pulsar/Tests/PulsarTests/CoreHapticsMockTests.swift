import Testing
import Foundation
import CoreHaptics
import AVFAudio
import UIKit
@testable import Pulsar

/// Verifies the engine wrapper *drives* CoreHaptics correctly, using the swizzled `CoreHapticsMock`
/// so the real (simulator-unavailable) engine is stood in for. Serialized + isolated because the
/// swizzle is process-global — run these via a separate `-only-testing` invocation.
@MainActor
@Suite(.serialized)
struct CoreHapticsMockTests {

    private func makePattern() -> CHHapticPattern? {
        let event = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1)],
            relativeTime: 0
        )
        return try? CHHapticPattern(events: [event], parameters: [])
    }

    /// Builds a wrapper, runs its one-time lifecycle bootstrap, then forces the app-active state so
    /// `canPlayHaptics()` is deterministic regardless of the test host's UIApplication state.
    private func activeEngine(resetAfterWarmup: Bool = true, waitForStart: Bool = true) async -> HapticEngineWrapper {
        let engine = HapticEngineWrapper()
        _ = engine.createPlayer(pattern: nil)          // trigger bootstrap/seed
        engine.updatePlaybackAvailability(for: .active) // force active
        if waitForStart {
            _ = engine.createPlayer(pattern: nil)      // start the engine (asynchronously)
            await waitUntil { engine.isEngineRunning }
        }
        if resetAfterWarmup { HapticMockRecorder.shared.reset() }
        return engine
    }

    @Test func composerParsedWhileInactiveCreatesItsPlayersOnPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        engine.updatePlaybackAvailability(for: .background)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: PatternData(
            continuousPattern: ContinuousPattern(
                amplitude: [ValuePoint(time: 0, value: 1), ValuePoint(time: 100, value: 0)],
                frequency: [ValuePoint(time: 0, value: 0.5), ValuePoint(time: 100, value: 0.5)]
            ),
            discretePattern: [DiscretePoint(time: 0, amplitude: 1, frequency: 0.5)]
        ))
        #expect(HapticMockRecorder.shared.playersCreated == 0)

        engine.updatePlaybackAvailability(for: .active)
        composer.play()

        #expect(HapticMockRecorder.shared.playersCreated == 2)
        #expect(HapticMockRecorder.shared.playerStarts == 2)
    }

    /// A wrapper first used while the app is in the background, so no engine has been created yet.
    private func backgroundLaunchedEngine() -> HapticEngineWrapper {
        let engine = HapticEngineWrapper()
        engine.enableHaptics(false)
        _ = engine.createPlayer(pattern: nil)
        engine.updatePlaybackAvailability(for: .background)
        engine.enableHaptics(true)
        HapticMockRecorder.shared.reset()
        return engine
    }

    @Test func composerParsedDuringABackgroundLaunchPlaysOnceTheEngineRuns() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        recorder.startDelay = 0.1
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        #expect(recorder.enginesCreated == 0)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        composer.play()
        #expect(recorder.playersCreated == 0)

        await waitUntil { engine.isEngineRunning }
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 2)
        #expect(recorder.engineCallsOnMainThread == 0)

        composer.play()
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 4)
    }

    @Test func aPatternPlayedWhileTheEngineStartsAtLaunchPlaysOnceItRuns() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        recorder.startDelay = 0.1
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        composer.play()

        await waitUntil { engine.isEngineRunning }
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 2)
        #expect(recorder.engineCallsOnMainThread == 0)
    }

    @Test func theFirstPlayAfterStoppingHapticsPlaysOnceTheEngineRestarts() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        engine.stopHaptics()
        recorder.reset()

        composer.play()
        #expect(recorder.playerStarts == 0)

        await waitUntil { engine.isEngineRunning }
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 2)
    }

    @Test func theFirstPlayAfterReenablingHapticsPlaysOnceTheEngineRestarts() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine()
        engine.enableHaptics(false)
        engine.enableHaptics(true)
        let pattern = makePattern()
        if let id = engine.createPlayer(pattern: pattern) {
            engine.playPlayer(id: id, pattern: pattern)
        }

        await waitUntil { engine.isEngineRunning }
        #expect(recorder.playerStarts == 1)
    }

    @Test func stoppingHapticsWhileTheEngineStartsCancelsTheQueuedPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        recorder.startDelay = 0.1
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        composer.play()
        engine.stopHaptics()
        engine.prepareEngine()

        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(recorder.playerStarts == 0)
    }

    @Test func disablingHapticsWhileTheEngineStartsCancelsTheQueuedPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        recorder.startDelay = 0.1
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        composer.play()
        engine.enableHaptics(false)
        engine.enableHaptics(true)

        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(recorder.playerStarts == 0)
    }

    @Test func stoppingOrReparsingAComposerWhileTheEngineStartsCancelsItsQueuedPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        recorder.startDelay = 0.1
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let stopped = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        stopped.parsePattern(hapticsData: patternData)
        stopped.play()
        stopped.stop()
        let reparsed = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        reparsed.parsePattern(hapticsData: patternData)
        reparsed.play()
        reparsed.parsePattern(hapticsData: patternData)

        await waitUntil { engine.isEngineRunning }
        await settle()
        #expect(engine.isEngineRunning)
        #expect(recorder.playerStarts == 0)
    }

    @Test func aPlayQueuedForTooLongIsDropped() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        engine.maxQueuedPlayDelay = 0.05
        recorder.startDelay = 0.2
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        composer.play()

        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(recorder.playerStarts == 0)

        composer.play()
        #expect(recorder.playerStarts == 2)
    }

    @Test func aPlayQueuedForAStartThatFailsIsDropped() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startFailures = .max

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        let pattern = makePattern()
        if let id = engine.createPlayer(pattern: pattern) {
            engine.playPlayer(id: id, pattern: pattern)
        }
        await waitUntil { recorder.startCalls >= 1 }
        await settle()

        recorder.startFailures = 0
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(recorder.playerStarts == 0)
    }

    @Test func composerWithSoundParsedDuringABackgroundLaunchGetsItsSoundAndBothPlayers() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }

        let engine = backgroundLaunchedEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePatternWithSound(hapticsData: patternData, uri: sound.absoluteString)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }
        composer.play()

        #expect(recorder.registeredAudioURLs.count == 1)
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 2)
        composer.dispose()
    }

    @Test func composerPlayedWhileStillInactiveCreatesNothing() {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        for _ in 0..<10 { composer.play() }

        #expect(recorder.enginesCreated == 0)
        #expect(recorder.playersCreated == 0)
        #expect(recorder.playerStarts == 0)
    }

    @Test func playersCreatedOnPlayAreRebuiltAfterResigningAndBecomingActive() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = backgroundLaunchedEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePattern(hapticsData: patternData)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }
        composer.play()

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }
        composer.play()

        #expect(recorder.playersCreated == 4)
        #expect(recorder.playerStarts == 4)
        #expect(recorder.enginesCreated == 1)
    }

    /// The engine starts off the main thread and reports back on main, so yield the main actor.
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Lets blocks already dispatched to main run.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    private func makeSoundFile() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-mock-\(UUID().uuidString).caf")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        return url
    }

    private let patternData = PatternData(line: [[[0, 1.0], [100, 0.0]], [[0, 0.5]]], bar: [[0, 1.0, 0.3]])

    @Test func mockedEngineConstructsStartsAndCreatesPlayers() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine(resetAfterWarmup: false)
        let id = engine.createPlayer(pattern: makePattern())

        #expect(id != nil)
        #expect(HapticMockRecorder.shared.enginesCreated >= 1)
        #expect(HapticMockRecorder.shared.startCalls >= 1)
    }

    @Test func engineStartsOffTheMainThreadAndPlayersAreBuiltOnFirstPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        let pattern = makePattern()
        let created = engine.createPlayer(pattern: pattern)
        #expect(created != nil)
        #expect(!engine.isEngineRunning)
        #expect(HapticMockRecorder.shared.playersCreated == 0)
        guard let id = created else { return }

        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(HapticMockRecorder.shared.engineCallsOnMainThread == 0)

        engine.playPlayer(id: id, pattern: pattern)
        #expect(HapticMockRecorder.shared.playersCreated == 1)
        #expect(HapticMockRecorder.shared.playerStarts == 1)
    }

    @Test func stoppingWhileTheEngineStartsDiscardsTheStart() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine(waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        engine.stopHaptics()

        await waitUntil(timeout: 0.3) { engine.isEngineRunning }
        #expect(!engine.isEngineRunning)
        #expect(HapticMockRecorder.shared.engineStops == 1)
    }

    @Test func aFailedStartIsNotRetriedOnEveryHaptic() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startFailures = .max

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        await waitUntil { recorder.startCalls >= 1 }
        await settle()

        for _ in 0..<10 {
            let pattern = makePattern()
            if let id = engine.createPlayer(pattern: pattern) {
                engine.playPlayer(id: id, pattern: pattern)
            }
            _ = engine.getRealtimePlayer()
            await settle()
        }

        #expect(recorder.startCalls == 1)
        #expect(!engine.isEngineRunning)
    }

    @Test func aFailedStartIsRetriedWhenTheAppBecomesActiveAgain() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startFailures = .max

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        await waitUntil { recorder.startCalls >= 1 }
        await settle()

        recorder.startFailures = 0
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }

        #expect(engine.isEngineRunning)
        #expect(recorder.startCalls == 2)
    }

    @Test func reenablingHapticsRetriesAFailedStart() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startFailures = .max

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        await waitUntil { recorder.startCalls >= 1 }
        await settle()

        recorder.startFailures = 0
        engine.enableHaptics(false)
        engine.enableHaptics(true)
        await waitUntil { engine.isEngineRunning }

        #expect(engine.isEngineRunning)
        #expect(recorder.startCalls == 2)
    }

    @Test func aFailedRestartOfTheExistingEngineFallsBackToANewEngine() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine(resetAfterWarmup: false)
        recorder.engines.last?.stoppedHandler(.systemError)
        await settle()
        #expect(!engine.isEngineRunning)

        recorder.startFailures = 1
        _ = engine.createPlayer(pattern: makePattern())
        await waitUntil { engine.isEngineRunning }

        #expect(engine.isEngineRunning)
        #expect(recorder.enginesCreated == 2)
    }

    @Test func resigningAndBecomingActiveWhileTheEngineIsCreatedCreatesItOnce() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startDelay = 0.2

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }

        #expect(engine.isEngineRunning)
        #expect(recorder.enginesCreated == 1)
        #expect(recorder.engineStops == 0)
    }

    @Test func hardwareSupportIsQueriedOncePerWrapper() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine(resetAfterWarmup: false)
        for _ in 0..<10 {
            let pattern = makePattern()
            if let id = engine.createPlayer(pattern: pattern) {
                engine.playPlayer(id: id, pattern: pattern)
            }
        }
        RealtimeComposer(engine: engine).playDiscrete()

        #expect(recorder.hardwareSupportQueries == 1)
    }

    @Test func registeringASoundNeverWaitsForTheEngineToStart() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        HapticMockRecorder.shared.startDelay = 0.5
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        _ = engine.createPlayer(pattern: makePattern())
        let calledAt = Date()
        let resource = engine.registerAudioResource(url: sound)

        #expect(Date().timeIntervalSince(calledAt) < 0.1)
        #expect(resource == nil)

        await waitUntil { engine.isEngineRunning }
        #expect(engine.registerAudioResource(url: sound) != nil)
    }

    @Test func aSoundParsedWhileTheEngineStartsIsRegisteredOnFirstPlay() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startDelay = 0.2
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePatternWithSound(hapticsData: patternData, uri: sound.absoluteString)
        #expect(!engine.isEngineRunning)
        #expect(recorder.registeredAudioURLs.isEmpty)

        await waitUntil { engine.isEngineRunning }
        composer.play()
        #expect(recorder.registeredAudioURLs.map(\.path) == [sound.path])
        #expect(recorder.playersCreated == 2)
        #expect(recorder.playerStarts == 2)

        composer.play()
        #expect(recorder.registeredAudioURLs.count == 1)
        #expect(recorder.playerStarts == 4)

        composer.dispose()
        #expect(recorder.unregisteredAudioResources == [1])
    }

    @Test func aSoundOnlyPatternStartsTheEngineAndPlaysItsSound() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }

        let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
        engine.stopHaptics()
        await settle()
        #expect(!engine.isEngineRunning)

        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePatternWithSound(hapticsData: PatternData(line: [[], []], bar: []), uri: sound.absoluteString)
        await waitUntil { engine.isEngineRunning }
        #expect(engine.isEngineRunning)

        composer.play()
        #expect(recorder.registeredAudioURLs.count == 1)
        #expect(recorder.playerStarts == 1)
        composer.dispose()
    }

    @Test func aSoundIsRegisteredAgainAfterAnEngineReset() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }

        let engine = await activeEngine(resetAfterWarmup: false)
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        composer.parsePatternWithSound(hapticsData: patternData, uri: sound.absoluteString)
        #expect(recorder.registeredAudioURLs.count == 1)

        recorder.engines.last?.resetHandler()
        await waitUntil { recorder.startCalls == 2 && engine.isEngineRunning }
        #expect(engine.isEngineRunning)
        #expect(recorder.enginesCreated == 1)

        composer.play()
        #expect(recorder.registeredAudioURLs.count == 2)

        composer.dispose()
        #expect(recorder.unregisteredAudioResources == [2])
    }

    @Test func becomingActiveRestartsTheExistingEngine() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine(resetAfterWarmup: false)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        #expect(!engine.isEngineRunning)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { engine.isEngineRunning }

        #expect(engine.isEngineRunning)
        #expect(recorder.enginesCreated == 1)
        #expect(recorder.startCalls == 2)
        #expect(recorder.engineCallsOnMainThread == 0)
    }

    @Test func handlersOfAReplacedEngineAreIgnored() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared

        let engine = await activeEngine(resetAfterWarmup: false)
        let replaced = recorder.engines.last
        engine.shutDownEngine()
        _ = engine.createPlayer(pattern: makePattern())
        await waitUntil { engine.isEngineRunning }
        #expect(recorder.enginesCreated == 2)
        let startCalls = recorder.startCalls

        replaced?.resetHandler()
        replaced?.stoppedHandler(.systemError)
        await settle()

        #expect(engine.isEngineRunning)
        #expect(recorder.startCalls == startCalls)
    }

    @Test func anEngineThatFinishesStartingAfterTheWrapperIsGoneIsStopped() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }
        let recorder = HapticMockRecorder.shared
        recorder.startDelay = 0.2

        do {
            let engine = await activeEngine(resetAfterWarmup: false, waitForStart: false)
            _ = engine.createPlayer(pattern: makePattern())
        }
        await waitUntil { recorder.engineStops >= 1 }

        #expect(recorder.engineStops == 1)
    }

    @Test func createPlayerReturnsDistinctIdsAndBuildsAPlayerEachTime() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let a = engine.createPlayer(pattern: makePattern())
        let b = engine.createPlayer(pattern: makePattern())

        #expect(a != nil && b != nil)
        #expect(a != b)
        #expect(HapticMockRecorder.shared.playersCreated == 2)
    }

    @Test func registryEvictsTheOldestPlayerBeyondTheLimit() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        // playerLimit is 20; the 21st creation must evict (and stop) the oldest.
        for _ in 0..<21 { _ = engine.createPlayer(pattern: makePattern()) }

        #expect(HapticMockRecorder.shared.playersCreated == 21)
        #expect(HapticMockRecorder.shared.playerStops >= 1)
    }

    @Test func playingAfterAStopBuildsAFreshPlayer() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let pattern = makePattern()
        let created = engine.createPlayer(pattern: pattern)
        #expect(created != nil)
        guard let id = created else { return }

        engine.playPlayer(id: id, pattern: pattern)
        engine.stopPlayer(id: id)
        engine.playPlayer(id: id, pattern: pattern)

        #expect(HapticMockRecorder.shared.playersCreated == 2)
        #expect(HapticMockRecorder.shared.playerStarts == 2)
    }

    @Test func stopHapticsStopsEveryRegisteredPlayer() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        for _ in 0..<3 { _ = engine.createPlayer(pattern: makePattern()) }
        engine.stopHaptics()

        #expect(HapticMockRecorder.shared.playerStops >= 3)
    }

    @Test func realtimeComposerActivatesAndSendsClampedParameters() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let composer = RealtimeComposer(engine: engine)
        composer.set(amplitude: 2.0, frequency: -1.0) // out of range

        #expect(composer.isActive)
        #expect(HapticMockRecorder.shared.advancedPlayersCreated >= 1)
        #expect(HapticMockRecorder.shared.playerStarts >= 1)

        let last = HapticMockRecorder.shared.sentParameters.last
        #expect(last?.intensity == 1.0)   // clamped up-bound
        #expect(last?.sharpness == 0.0)   // clamped low-bound
    }

    @Test func reparsingAPatternComposerReleasesItsPreviousPlayers() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        let data = PatternData(line: [[[0, 1.0], [100, 0.0]], [[0, 0.5]]], bar: [[0, 1.0, 0.3]])

        composer.parsePattern(hapticsData: data)
        let perParse = HapticMockRecorder.shared.playersCreated
        #expect(perParse >= 1)

        composer.parsePattern(hapticsData: data)

        #expect(HapticMockRecorder.shared.playersCreated == perParse * 2)
        #expect(HapticMockRecorder.shared.playerStops >= perParse)
    }

    @Test func stopDeactivatesTheRealtimeComposer() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let composer = RealtimeComposer(engine: engine)
        composer.set(amplitude: 0.5, frequency: 0.5)
        #expect(composer.isActive)

        composer.stop()
        #expect(!composer.isActive)
        #expect(HapticMockRecorder.shared.playerStops >= 1)
    }

    @Test func aPatternPreparedOffTheMainThreadCreatesItsPlayersOnlyWhenApplied() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        nonisolated(unsafe) let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        let data = PatternData(line: [[[0, 1.0], [100, 0.0]], [[0, 0.5]]], bar: [[0, 1.0, 0.3]])

        nonisolated(unsafe) let prepared = await Task.detached { composer.prepare(hapticsData: data) }.value
        #expect(HapticMockRecorder.shared.playersCreated == 0)

        composer.apply(prepared)
        #expect(HapticMockRecorder.shared.playersCreated == 2)

        composer.play()
        #expect(HapticMockRecorder.shared.playerStarts == 2)
    }

    /// Mirrors the React Native module: synchronous methods prepare patterns on the JavaScript
    /// thread and queue `apply` on main, while the app lifecycle stops and restarts the engine.
    @Test func preparingPatternsOffTheMainThreadDoesNotRaceTheEngineLifecycle() async {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let audioSimulator = AudioSimulator()
        let data = PatternData(line: [[[0, 1.0], [100, 0.0]], [[0, 0.5]]], bar: [[0, 1.0, 0.3], [50, 0.5, 0.5]])
        let sound = makeSoundFile()
        defer { try? FileManager.default.removeItem(at: sound) }
        // Retained like the module's registry does, so the composers are released on main.
        let applied = AppliedComposers()

        let javaScriptThread = Thread {
            for index in 0..<200 {
                let composer = PatternComposer(engine: engine, audioSimulator: audioSimulator)
                nonisolated(unsafe) let prepared = index.isMultiple(of: 2)
                    ? composer.prepare(hapticsData: data)
                    : composer.prepareWithSound(hapticsData: data, uri: sound.path)
                nonisolated(unsafe) let unsafeComposer = composer
                DispatchQueue.main.async {
                    unsafeComposer.apply(prepared)
                    unsafeComposer.play()
                    applied.append(unsafeComposer)
                }
            }
        }
        javaScriptThread.start()

        let deadline = Date().addingTimeInterval(10)
        while applied.count < 200 && Date() < deadline {
            engine.stopHaptics()
            engine.prepareEngine()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(applied.count == 200)
    }

    @Test func aPreparedPatternThatIsNeverAppliedRemovesItsTrimmedSound() async throws {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        let source = try makeAudioFile()
        defer { try? FileManager.default.removeItem(at: source) }

        var prepared: PreparedPattern? = composer.prepareWithSound(hapticsData: patternData, uri: source.path, start: 10, duration: 50)
        let trimmed = try #require(prepared?.tempAudioURL)
        #expect(FileManager.default.fileExists(atPath: trimmed.path))

        prepared = nil
        #expect(!FileManager.default.fileExists(atPath: trimmed.path))
    }

    @Test func applyingAnotherPatternUnregistersTheSoundBeforeRemovingItsTrimmedFile() async throws {
        CoreHapticsMock.install()
        defer { CoreHapticsMock.uninstall() }

        let engine = await activeEngine()
        let composer = PatternComposer(engine: engine, audioSimulator: AudioSimulator())
        let source = try makeAudioFile()
        defer { try? FileManager.default.removeItem(at: source) }

        let trimmed = try #require(applyTrimmedSound(from: source, to: composer))
        #expect(HapticMockRecorder.shared.registeredAudioURLs == [trimmed])
        #expect(FileManager.default.fileExists(atPath: trimmed.path))

        composer.apply(composer.prepare(hapticsData: patternData))
        #expect(HapticMockRecorder.shared.unregisteredAudioResources.count == 1)
        #expect(!FileManager.default.fileExists(atPath: trimmed.path))
    }

    private func applyTrimmedSound(from source: URL, to composer: PatternComposer) -> URL? {
        let prepared = composer.prepareWithSound(hapticsData: patternData, uri: source.path, start: 10, duration: 50)
        composer.apply(prepared)
        return prepared.tempAudioURL
    }

    private func makeAudioFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-mock-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_820))
        buffer.frameLength = 8_820
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}

private final class AppliedComposers: @unchecked Sendable {
    private let lock = NSLock()
    private var composers: [PatternComposer] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return composers.count
    }

    func append(_ composer: PatternComposer) {
        lock.lock()
        composers.append(composer)
        lock.unlock()
    }
}
