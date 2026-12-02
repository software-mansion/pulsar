package com.swmansion.pulsar.kmp.iosimpl

import com.swmansion.pulsar.kmp.iosimpl.haptics.HapticEngine
import com.swmansion.pulsar.kmp.iosimpl.haptics.HapticEngineException
import com.swmansion.pulsar.kmp.iosimpl.haptics.IOSHapticEngineWrapper
import kotlinx.cinterop.CPointer
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.ObjCObjectVar
import platform.CoreHaptics.CHHapticAdvancedPatternPlayerProtocol
import platform.CoreHaptics.CHHapticAudioResourceID
import platform.CoreHaptics.CHHapticParameterCurve
import platform.CoreHaptics.CHHapticPattern
import platform.CoreHaptics.CHHapticPatternPlayerProtocol
import platform.Foundation.NSDate
import platform.Foundation.NSError
import platform.Foundation.NSRunLoop
import platform.Foundation.NSThread
import platform.Foundation.NSURL
import platform.Foundation.dateWithTimeIntervalSinceNow
import platform.Foundation.runUntilDate
import platform.Foundation.timeIntervalSince1970
import platform.darwin.NSObject

/**
 * Stands in for CoreHaptics, which can't run on the simulator, and records how the wrapper
 * drives it. Engine creation and start run on the wrapper's engine queue; tests read their
 * effects only after the wrapper has reported the start back on main.
 */
internal class FakeCoreHaptics {
    var enginesCreated = 0
    var startCalls = 0
    var engineStops = 0
    var playersCreated = 0
    var playerStarts = 0
    var hardwareSupportQueries = 0

    /** Engine creations and starts made on the main thread. */
    var engineCallsOnMainThread = 0
    val registeredAudioUrls = mutableListOf<String>()
    val unregisteredAudioResources = mutableListOf<CHHapticAudioResourceID>()
    val engines = mutableListOf<FakeEngine>()

    /** How long a start takes, to stand in for a slow haptic server. */
    var startDelaySeconds = 0.0

    /** How many of the upcoming starts fail. */
    var startFailures = 0

    fun wrapper(isAppActive: Boolean = true): IOSHapticEngineWrapper = IOSHapticEngineWrapper(
        createEngine = ::createEngine,
        querySupportsHaptics = {
            hardwareSupportQueries += 1
            true
        },
        queryIsAppActive = { isAppActive },
    )

    private fun createEngine(): HapticEngine {
        enginesCreated += 1
        if (NSThread.isMainThread) engineCallsOnMainThread += 1
        return FakeEngine().also { engines += it }
    }

    inner class FakeEngine : HapticEngine {
        override var stoppedHandler: (() -> Unit)? = null
        override var resetHandler: (() -> Unit)? = null

        override fun start() {
            startCalls += 1
            if (NSThread.isMainThread) engineCallsOnMainThread += 1
            if (startDelaySeconds > 0) NSThread.sleepForTimeInterval(startDelaySeconds)
            if (startFailures > 0) {
                startFailures -= 1
                throw HapticEngineException("server init failed")
            }
        }

        override fun stop() {
            engineStops += 1
        }

        override fun makePlayer(pattern: CHHapticPattern): CHHapticPatternPlayerProtocol {
            playersCreated += 1
            return FakePlayer()
        }

        override fun makeAdvancedPlayer(pattern: CHHapticPattern): CHHapticAdvancedPatternPlayerProtocol? = null

        override fun registerAudioResource(url: NSURL): CHHapticAudioResourceID {
            registeredAudioUrls += url.path.orEmpty()
            return registeredAudioUrls.size.toULong()
        }

        override fun unregisterAudioResource(id: CHHapticAudioResourceID) {
            unregisteredAudioResources += id
        }
    }

    @OptIn(ExperimentalForeignApi::class)
    private inner class FakePlayer : NSObject(), CHHapticPatternPlayerProtocol {
        private var muted = false

        override fun startAtTime(time: Double, error: CPointer<ObjCObjectVar<NSError?>>?): Boolean {
            playerStarts += 1
            return true
        }

        override fun stopAtTime(time: Double, error: CPointer<ObjCObjectVar<NSError?>>?): Boolean = true

        override fun sendParameters(
            parameters: List<*>,
            atTime: Double,
            error: CPointer<ObjCObjectVar<NSError?>>?,
        ): Boolean = true

        override fun scheduleParameterCurve(
            parameterCurve: CHHapticParameterCurve,
            atTime: Double,
            error: CPointer<ObjCObjectVar<NSError?>>?,
        ): Boolean = true

        override fun cancelAndReturnError(error: CPointer<ObjCObjectVar<NSError?>>?): Boolean = true

        override fun isMuted(): Boolean = muted

        override fun setIsMuted(isMuted: Boolean) {
            muted = isMuted
        }
    }
}

/** The engine starts off the main thread and reports back on main, so keep the main run loop going. */
internal fun waitUntil(timeoutSeconds: Double = 2.0, condition: () -> Boolean) {
    check(NSThread.isMainThread) { "tests must run on the main thread to drain the main queue" }
    val deadline = NSDate().timeIntervalSince1970 + timeoutSeconds
    while (!condition() && NSDate().timeIntervalSince1970 < deadline) {
        NSRunLoop.mainRunLoop.runUntilDate(NSDate.dateWithTimeIntervalSinceNow(0.01))
    }
}

/** Lets blocks already dispatched to main run. */
internal fun settle() = waitUntil(timeoutSeconds = 0.05) { false }
