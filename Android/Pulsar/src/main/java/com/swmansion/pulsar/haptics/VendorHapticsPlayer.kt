package com.swmansion.pulsar.haptics

import android.util.Log
import java.lang.reflect.Constructor
import java.lang.reflect.Method

internal interface VendorHaptics {
    /** Returns false when the engine did not accept the pattern, so the caller can fall back. */
    fun play(patternJson: String): Boolean
    fun stop()
}

/** Plays JSON haptic patterns through the haptics engine some Android builds ship in the OS. */
internal class VendorHapticsPlayer private constructor(
    private val createEffect: Method,
    private val newPlayer: Constructor<*>,
    private val startPlayer: Method,
    private val stopPlayer: Method,
) : VendorHaptics {
    private val lock = Any()
    private var current: Any? = null

    override fun play(patternJson: String): Boolean = synchronized(lock) {
        stopCurrent()
        try {
            val effect = createEffect.invoke(null, patternJson) ?: return false
            val player = newPlayer.newInstance(effect)
            startPlayer.invoke(player, SINGLE_PLAYBACK)
            current = player
            true
        } catch (error: Exception) {
            Log.w(TAG, "Vendor haptics playback failed", error)
            false
        }
    }

    override fun stop() = synchronized(lock) { stopCurrent() }

    private fun stopCurrent() {
        val player = current ?: return
        current = null
        try {
            stopPlayer.invoke(player)
        } catch (error: Exception) {
            Log.w(TAG, "Vendor haptics stop failed", error)
        }
    }

    companion object {
        private const val TAG = "Pulsar"
        private const val SINGLE_PLAYBACK = 1
        private const val DYNAMIC_EFFECT_CLASS = "android.os.DynamicEffect"
        private const val HAPTIC_PLAYER_CLASS = "android.os.HapticPlayer"

        fun createIfAvailable(): VendorHapticsPlayer? =
            createIfAvailable(DYNAMIC_EFFECT_CLASS, HAPTIC_PLAYER_CLASS)

        fun createIfAvailable(dynamicEffectClassName: String, hapticPlayerClassName: String): VendorHapticsPlayer? =
            try {
                val dynamicEffect = Class.forName(dynamicEffectClassName)
                val hapticPlayer = Class.forName(hapticPlayerClassName)
                val isAvailable = hapticPlayer.getMethod("isAvailable").invoke(null) == true
                if (!isAvailable) null else VendorHapticsPlayer(
                    createEffect = dynamicEffect.getMethod("create", String::class.java),
                    newPlayer = hapticPlayer.getConstructor(dynamicEffect),
                    startPlayer = hapticPlayer.getMethod("start", Int::class.javaPrimitiveType),
                    stopPlayer = hapticPlayer.getMethod("stop"),
                )
            } catch (_: ReflectiveOperationException) {
                null
            } catch (_: LinkageError) {
                null
            } catch (_: RuntimeException) {
                null
            }
    }
}
