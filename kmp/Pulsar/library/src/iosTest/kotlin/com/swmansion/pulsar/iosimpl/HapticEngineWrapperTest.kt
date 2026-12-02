package com.swmansion.pulsar.kmp.iosimpl

import com.swmansion.pulsar.kmp.ConfigPoint
import com.swmansion.pulsar.kmp.ContinuousPattern
import com.swmansion.pulsar.kmp.PatternData
import com.swmansion.pulsar.kmp.SoundData
import com.swmansion.pulsar.kmp.ValuePoint
import com.swmansion.pulsar.kmp.iosimpl.composers.IOSPatternComposerHandle
import com.swmansion.pulsar.kmp.iosimpl.haptics.IOSHapticEngineWrapper
import kotlinx.cinterop.ExperimentalForeignApi
import platform.CoreHaptics.CHHapticPattern
import platform.Foundation.NSDate
import platform.Foundation.NSFileManager
import platform.Foundation.NSNotificationCenter
import platform.Foundation.NSTemporaryDirectory
import platform.Foundation.NSUUID
import platform.Foundation.timeIntervalSince1970
import platform.UIKit.UIApplicationDidBecomeActiveNotification
import platform.UIKit.UIApplicationWillResignActiveNotification
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

@OptIn(ExperimentalForeignApi::class)
class HapticEngineWrapperTest {
    private val haptics = FakeCoreHaptics()
    private val soundFiles = mutableListOf<String>()

    private val patternData = PatternData(
        continuousPattern = ContinuousPattern(
            amplitude = listOf(ValuePoint(0L, 1f), ValuePoint(100L, 0f)),
            frequency = listOf(ValuePoint(0L, 0.5f)),
        ),
        discretePattern = listOf(ConfigPoint(0L, 1f, 0.3f)),
    )

    @AfterTest
    fun removeSoundFiles() {
        soundFiles.forEach { NSFileManager.defaultManager.removeItemAtPath(it, null) }
    }

    private fun runningWrapper(): IOSHapticEngineWrapper =
        haptics.wrapper().also { wrapper -> waitUntil { wrapper.isEngineRunning } }

    private fun makePattern() = CHHapticPattern(events = emptyList<Any>(), parameters = emptyList<Any>(), error = null)

    private fun makeSoundFile(): String {
        val path = NSTemporaryDirectory() + "pulsar-test-" + NSUUID().UUIDString + ".caf"
        NSFileManager.defaultManager.createFileAtPath(path, contents = null, attributes = null)
        soundFiles += path
        return path
    }

    private fun post(name: String?) {
        NSNotificationCenter.defaultCenter.postNotificationName(name!!, `object` = null)
    }

    @Test
    fun engineStartsOffTheMainThreadAndPlayersAreBuiltOnFirstPlay() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        val pattern = makePattern()
        val id = wrapper.createPlayer(pattern)
        assertNotNull(id)
        assertFalse(wrapper.isEngineRunning)
        assertEquals(0, haptics.playersCreated)

        waitUntil { wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.engineCallsOnMainThread)

        wrapper.playPlayer(id, pattern)
        assertEquals(1, haptics.playersCreated)
        assertEquals(1, haptics.playerStarts)
    }

    @Test
    fun stoppingWhileTheEngineStartsDiscardsTheStart() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        wrapper.stopHaptics()

        waitUntil(timeoutSeconds = 0.3) { wrapper.isEngineRunning }
        assertFalse(wrapper.isEngineRunning)
        assertEquals(1, haptics.engineStops)
    }

    @Test
    fun aFailedStartIsNotRetriedOnEveryHaptic() {
        haptics.startFailures = Int.MAX_VALUE
        val wrapper = haptics.wrapper()
        waitUntil { haptics.startCalls >= 1 }
        settle()

        repeat(10) {
            val pattern = makePattern()
            wrapper.createPlayer(pattern)?.let { wrapper.playPlayer(it, pattern) }
            wrapper.getRealtimePlayer()
            wrapper.registerAudioResource(platform.Foundation.NSURL.fileURLWithPath(makeSoundFile()))
            settle()
        }

        assertEquals(1, haptics.startCalls)
        assertFalse(wrapper.isEngineRunning)
    }

    @Test
    fun aFailedStartIsRetriedWhenTheAppBecomesActiveAgain() {
        haptics.startFailures = Int.MAX_VALUE
        val wrapper = haptics.wrapper()
        waitUntil { haptics.startCalls >= 1 }
        settle()

        haptics.startFailures = 0
        post(UIApplicationDidBecomeActiveNotification)
        waitUntil { wrapper.isEngineRunning }

        assertTrue(wrapper.isEngineRunning)
        assertEquals(2, haptics.startCalls)
    }

    @Test
    fun reenablingHapticsRetriesAFailedStart() {
        haptics.startFailures = Int.MAX_VALUE
        val wrapper = haptics.wrapper()
        waitUntil { haptics.startCalls >= 1 }
        settle()

        haptics.startFailures = 0
        wrapper.enableHaptics(false)
        wrapper.enableHaptics(true)
        waitUntil { wrapper.isEngineRunning }

        assertTrue(wrapper.isEngineRunning)
        assertEquals(2, haptics.startCalls)
    }

    @Test
    fun aFailedRestartOfTheExistingEngineFallsBackToANewEngine() {
        val wrapper = runningWrapper()
        haptics.engines.last().stoppedHandler?.invoke()
        settle()
        assertFalse(wrapper.isEngineRunning)

        haptics.startFailures = 1
        wrapper.createPlayer(makePattern())
        waitUntil { wrapper.isEngineRunning }

        assertTrue(wrapper.isEngineRunning)
        assertEquals(2, haptics.enginesCreated)
    }

    @Test
    fun becomingActiveRestartsTheExistingEngine() {
        val wrapper = runningWrapper()
        post(UIApplicationWillResignActiveNotification)
        assertFalse(wrapper.isEngineRunning)

        post(UIApplicationDidBecomeActiveNotification)
        waitUntil { wrapper.isEngineRunning }

        assertTrue(wrapper.isEngineRunning)
        assertEquals(1, haptics.enginesCreated)
        assertEquals(2, haptics.startCalls)
        assertEquals(0, haptics.engineCallsOnMainThread)
    }

    @Test
    fun resigningAndBecomingActiveWhileTheEngineIsCreatedCreatesItOnce() {
        haptics.startDelaySeconds = 0.2
        val wrapper = haptics.wrapper()
        post(UIApplicationWillResignActiveNotification)
        post(UIApplicationDidBecomeActiveNotification)
        waitUntil { wrapper.isEngineRunning }

        assertTrue(wrapper.isEngineRunning)
        assertEquals(1, haptics.enginesCreated)
        assertEquals(0, haptics.engineStops)
    }

    @Test
    fun handlersOfAReplacedEngineAreIgnored() {
        val wrapper = runningWrapper()
        val replaced = haptics.engines.last()
        wrapper.shutDownEngine()
        wrapper.createPlayer(makePattern())
        waitUntil { wrapper.isEngineRunning }
        assertEquals(2, haptics.enginesCreated)
        val startCalls = haptics.startCalls

        replaced.resetHandler?.invoke()
        replaced.stoppedHandler?.invoke()
        settle()

        assertTrue(wrapper.isEngineRunning)
        assertEquals(startCalls, haptics.startCalls)
    }

    @Test
    fun hardwareSupportIsQueriedOncePerWrapper() {
        val wrapper = runningWrapper()
        repeat(10) {
            val pattern = makePattern()
            wrapper.createPlayer(pattern)?.let { wrapper.playPlayer(it, pattern) }
        }

        assertEquals(1, haptics.hardwareSupportQueries)
    }

    @Test
    fun registeringASoundNeverWaitsForTheEngineToStart() {
        haptics.startDelaySeconds = 0.5
        val sound = platform.Foundation.NSURL.fileURLWithPath(makeSoundFile())
        val wrapper = haptics.wrapper()

        val calledAt = NSDate().timeIntervalSince1970
        val resource = wrapper.registerAudioResource(sound)

        assertTrue(NSDate().timeIntervalSince1970 - calledAt < 0.1)
        assertNull(resource)

        waitUntil { wrapper.isEngineRunning }
        assertNotNull(wrapper.registerAudioResource(sound))
    }

    @Test
    fun aSoundParsedWhileTheEngineStartsIsRegisteredOnFirstPlay() {
        haptics.startDelaySeconds = 0.2
        val sound = makeSoundFile()
        val wrapper = haptics.wrapper()
        val composer = IOSPatternComposerHandle(wrapper)

        composer.parsePatternWithSound(patternData, SoundData(uri = sound), 0L)
        assertFalse(wrapper.isEngineRunning)
        assertTrue(haptics.registeredAudioUrls.isEmpty())

        waitUntil { wrapper.isEngineRunning }
        composer.play()
        assertEquals(listOf(sound), haptics.registeredAudioUrls)
        assertEquals(2, haptics.playersCreated)
        assertEquals(2, haptics.playerStarts)

        composer.play()
        assertEquals(1, haptics.registeredAudioUrls.size)
        assertEquals(4, haptics.playerStarts)

        composer.dispose()
        assertEquals(listOf(1uL), haptics.unregisteredAudioResources)
    }

    @Test
    fun aComposerParsedWhileInactiveCreatesItsPlayersOnPlay() {
        val wrapper = haptics.wrapper(isAppActive = false)
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        assertEquals(0, haptics.playersCreated)

        post(UIApplicationDidBecomeActiveNotification)
        waitUntil { wrapper.isEngineRunning }
        composer.play()

        assertEquals(2, haptics.playersCreated)
        assertEquals(2, haptics.playerStarts)

        composer.play()
        assertEquals(2, haptics.playersCreated)
        assertEquals(4, haptics.playerStarts)
    }

    @Test
    fun playingWhileInactiveCreatesNoPlayers() {
        val wrapper = haptics.wrapper(isAppActive = false)
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)

        composer.play()
        settle()

        assertEquals(0, haptics.enginesCreated)
        assertEquals(0, haptics.playersCreated)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun aPatternPlayedWhileTheEngineStartsAtLaunchPlaysOnceItRuns() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        composer.play()
        assertEquals(0, haptics.playerStarts)

        waitUntil { wrapper.isEngineRunning }
        assertEquals(2, haptics.playersCreated)
        assertEquals(2, haptics.playerStarts)
        assertEquals(0, haptics.engineCallsOnMainThread)

        composer.play()
        assertEquals(2, haptics.playersCreated)
        assertEquals(4, haptics.playerStarts)
    }

    @Test
    fun theFirstPlayAfterStoppingHapticsPlaysOnceTheEngineRestarts() {
        val wrapper = runningWrapper()
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        wrapper.stopHaptics()

        composer.play()
        assertFalse(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)

        waitUntil { wrapper.isEngineRunning }
        assertEquals(2, haptics.playerStarts)
    }

    @Test
    fun theFirstPlayAfterReenablingHapticsPlaysOnceTheEngineRestarts() {
        val wrapper = runningWrapper()
        wrapper.enableHaptics(false)
        wrapper.enableHaptics(true)
        val pattern = makePattern()
        wrapper.createPlayer(pattern)?.let { wrapper.playPlayer(it, pattern) }

        waitUntil { wrapper.isEngineRunning }
        assertEquals(1, haptics.playerStarts)
    }

    @Test
    fun stoppingHapticsWhileTheEngineStartsCancelsTheQueuedPlay() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        composer.play()
        wrapper.stopHaptics()
        wrapper.prepareEngine()

        waitUntil { wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun disablingHapticsWhileTheEngineStartsCancelsTheQueuedPlay() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        composer.play()
        wrapper.enableHaptics(false)
        wrapper.enableHaptics(true)

        waitUntil { wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun anEngineStopWhileItRestartsCancelsTheQueuedPlay() {
        val wrapper = runningWrapper()
        val pattern = makePattern()
        val id = assertNotNull(wrapper.createPlayer(pattern))
        haptics.startDelaySeconds = 0.1
        wrapper.stopHaptics()
        wrapper.playPlayer(id, pattern)
        haptics.engines.last().stoppedHandler?.invoke()

        waitUntil { wrapper.isEngineRunning }
        settle()
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun stoppingOrReparsingAComposerWhileTheEngineStartsCancelsItsQueuedPlay() {
        haptics.startDelaySeconds = 0.1
        val wrapper = haptics.wrapper()
        val stopped = IOSPatternComposerHandle(wrapper)
        stopped.parsePattern(patternData, 0L)
        stopped.play()
        stopped.stop()
        val reparsed = IOSPatternComposerHandle(wrapper)
        reparsed.parsePattern(patternData, 0L)
        reparsed.play()
        reparsed.parsePattern(patternData, 0L)
        val disposed = IOSPatternComposerHandle(wrapper)
        disposed.parsePattern(patternData, 0L)
        disposed.play()
        disposed.dispose()

        waitUntil { wrapper.isEngineRunning }
        settle()
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun aPlayQueuedForTooLongIsDropped() {
        haptics.startDelaySeconds = 0.2
        val wrapper = haptics.wrapper()
        wrapper.maxQueuedPlayDelay = 0.05
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePattern(patternData, 0L)
        composer.play()

        waitUntil { wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)

        composer.play()
        assertEquals(2, haptics.playerStarts)
    }

    @Test
    fun aPlayQueuedForAStartThatFailsIsDropped() {
        haptics.startFailures = Int.MAX_VALUE
        val wrapper = haptics.wrapper()
        val pattern = makePattern()
        wrapper.createPlayer(pattern)?.let { wrapper.playPlayer(it, pattern) }
        waitUntil { haptics.startCalls >= 1 }
        settle()

        haptics.startFailures = 0
        post(UIApplicationDidBecomeActiveNotification)
        waitUntil { wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(0, haptics.playerStarts)
    }

    @Test
    fun aSoundIsRegisteredAgainAfterAnEngineReset() {
        val sound = makeSoundFile()
        val wrapper = runningWrapper()
        val composer = IOSPatternComposerHandle(wrapper)
        composer.parsePatternWithSound(patternData, SoundData(uri = sound), 0L)
        assertEquals(1, haptics.registeredAudioUrls.size)

        haptics.engines.last().resetHandler?.invoke()
        waitUntil { haptics.startCalls == 2 && wrapper.isEngineRunning }
        assertTrue(wrapper.isEngineRunning)
        assertEquals(1, haptics.enginesCreated)

        composer.play()
        assertEquals(2, haptics.registeredAudioUrls.size)

        composer.dispose()
        assertEquals(listOf(2uL), haptics.unregisteredAudioResources)
    }
}
