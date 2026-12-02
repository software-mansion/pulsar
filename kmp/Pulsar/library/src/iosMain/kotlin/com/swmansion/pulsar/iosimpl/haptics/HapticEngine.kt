package com.swmansion.pulsar.kmp.iosimpl.haptics

import kotlinx.cinterop.BetaInteropApi
import kotlinx.cinterop.CPointer
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.ObjCObjectVar
import kotlinx.cinterop.alloc
import kotlinx.cinterop.memScoped
import kotlinx.cinterop.ptr
import kotlinx.cinterop.value
import platform.CoreHaptics.CHHapticAdvancedPatternPlayerProtocol
import platform.CoreHaptics.CHHapticAudioResourceID
import platform.CoreHaptics.CHHapticEngine
import platform.CoreHaptics.CHHapticPattern
import platform.CoreHaptics.CHHapticPatternPlayerProtocol
import platform.Foundation.NSError
import platform.Foundation.NSURL

/** The parts of `CHHapticEngine` the wrapper uses. */
internal interface HapticEngine {
    var stoppedHandler: (() -> Unit)?
    var resetHandler: (() -> Unit)?

    /** Blocks until the engine runs; throws if it can't be started. */
    fun start()
    fun stop()
    fun makePlayer(pattern: CHHapticPattern): CHHapticPatternPlayerProtocol?
    fun makeAdvancedPlayer(pattern: CHHapticPattern): CHHapticAdvancedPatternPlayerProtocol?
    fun registerAudioResource(url: NSURL): CHHapticAudioResourceID?
    fun unregisterAudioResource(id: CHHapticAudioResourceID)
}

internal class HapticEngineException(message: String) : Exception(message)

@OptIn(ExperimentalForeignApi::class, BetaInteropApi::class)
internal class CoreHapticsEngine private constructor(
    private val engine: CHHapticEngine,
) : HapticEngine {

    override var stoppedHandler: (() -> Unit)? = null
        set(value) {
            field = value
            engine.stoppedHandler = value?.let { handler -> { _ -> handler() } }
        }

    override var resetHandler: (() -> Unit)? = null
        set(value) {
            field = value
            engine.resetHandler = value
        }

    override fun start() {
        withError("Error starting engine") { engine.startAndReturnError(it) }
    }

    override fun stop() {
        engine.stopWithCompletionHandler(null)
    }

    override fun makePlayer(pattern: CHHapticPattern): CHHapticPatternPlayerProtocol? =
        engine.createPlayerWithPattern(pattern, error = null)

    override fun makeAdvancedPlayer(pattern: CHHapticPattern): CHHapticAdvancedPatternPlayerProtocol? =
        engine.createAdvancedPlayerWithPattern(pattern, error = null)

    override fun registerAudioResource(url: NSURL): CHHapticAudioResourceID? {
        // CoreHaptics binds this NSURL parameter as the forward-declared
        // `objcnames.classes.NSURL`; both are the same ObjC class at runtime.
        @Suppress("UNCHECKED_CAST", "CAST_NEVER_SUCCEEDS")
        val id = engine.registerAudioResource(url as objcnames.classes.NSURL, mapOf<Any?, Any?>(), null)
        return if (id.toLong() == 0L) null else id
    }

    override fun unregisterAudioResource(id: CHHapticAudioResourceID) {
        engine.unregisterAudioResource(id, null)
    }

    companion object {
        /** Throws if CoreHaptics can't create an engine. */
        fun create(): HapticEngine =
            CoreHapticsEngine(withError("Error creating engine") { CHHapticEngine(andReturnError = it) })

        private fun <T> withError(message: String, call: (CPointer<ObjCObjectVar<NSError?>>) -> T): T = memScoped {
            val error = alloc<ObjCObjectVar<NSError?>>()
            val result = call(error.ptr)
            error.value?.let { throw HapticEngineException("$message: ${it.localizedDescription}") }
            if (result == false) throw HapticEngineException(message)
            result
        }
    }
}
