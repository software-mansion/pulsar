package com.swmansion.pulsar.haptics

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.vibrator.VibratorFrequencyProfile
import android.util.Log
import androidx.core.content.ContextCompat
import com.swmansion.pulsar.diagnostics.SensorCapture
import com.swmansion.pulsar.types.CompatibilityMode

class HapticEngineWrapper internal constructor(
    private val context: Context,
    vendorHapticsProvider: () -> VendorHaptics?,
) {
    constructor(context: Context) : this(context, VendorHapticsPlayer::createIfAvailable)

    private val vibrationService = context.getSystemService(Vibrator::class.java)
    private val hasVibrationPermission: Boolean by lazy {
        ContextCompat.checkSelfPermission(context, Manifest.permission.VIBRATE) == PackageManager.PERMISSION_GRANTED
    }
    private var vibrator: Vibrator? = null
    private var initialized = false
    private var isHapticsEnabled = true

    private val hapticBuilder = HapticBuilder(this)
    private val vendorHapticsLazy = lazy(vendorHapticsProvider)
    private val vendorHaptics: VendorHaptics? by vendorHapticsLazy
    private var simulatedMode = CompatibilityMode.ADVANCED_SUPPORT

    init {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.let {
                vibrator = ContextCompat.getSystemService(it, Vibrator::class.java)
                if (vibrator?.hasVibrator() == true) {
                    initialized = true
                }
            }
        } else {
            @Suppress("DEPRECATION")
            vibrator = context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            if (vibrator?.hasVibrator() == true) {
                initialized = true
            }
        }
    }

    fun vibrate(vibrationEffect: VibrationEffect) {
        if (canVibrate()) {
            vibrateUnchecked(vibrationEffect)
        }
    }

    /** Plays [vendorPatternJson] on the OS vendor engine, or [fallback] when there is none or it fails. */
    internal fun playPattern(vendorPatternJson: String?, fallback: VibrationEffect?) {
        if (!canVibrate()) {
            SensorCapture.mark("player-skipped") {
                mapOf("enabled" to isHapticsEnabled, "permission" to hasVibrationPermission)
            }
            return
        }
        if (vendorPatternJson != null && vendorHaptics?.play(vendorPatternJson) == true) {
            SensorCapture.mark("player-started") { mapOf("engine" to "vendor") }
            return
        }
        if (fallback == null) {
            SensorCapture.mark("player-missing")
            return
        }
        vibrateUnchecked(fallback)
    }

    private fun vibrateUnchecked(vibrationEffect: VibrationEffect) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                vibrationService.vibrate(vibrationEffect)
                SensorCapture.mark("player-started")
            } catch (securityException: SecurityException) {
                Log.w(TAG, "Skipping vibration because the app cannot use the vibrator", securityException)
                SensorCapture.mark("player-start-failed") { mapOf("error" to securityException.message) }
            }
        } else {
            Log.w(TAG, "Incompatible Android version. Minimal supported version is Android API 26")
        }
    }

    internal fun usesVendorHaptics(): Boolean =
        simulatedMode == CompatibilityMode.ADVANCED_SUPPORT &&
            getRealCompatibilityMode() == CompatibilityMode.LIMITED_SUPPORT &&
            vendorHaptics != null

    private fun canVibrate(): Boolean {
        if (!isHapticsEnabled) {
            return false
        }
        if (!hasVibrationPermission) {
            Log.w(TAG, "Skipping vibration because android.permission.VIBRATE is not granted")
            return false
        }
        return true
    }

    fun enableHaptics(state: Boolean) {
        if (isHapticsEnabled != state) {
            isHapticsEnabled = state
            if (!isHapticsEnabled) {
                stop()
            }
        }
    }

    fun stop() {
        if (vendorHapticsLazy.isInitialized()) {
            vendorHaptics?.stop()
        }
        if (!initialized) {
            return
        }
        vibrator?.cancel()
    }

    fun getHapticBuilder(): HapticBuilder {
        return hapticBuilder
    }

    fun getContext(): Context = context

    fun supportsAudioCoupledHaptics(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && (vibrator?.hasVibrator() == true)
    }

    fun isAmplitudeSupported(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && vibrationService.hasAmplitudeControl()
    }

    fun isEffectSupported(@SupportedVibrationEffect effect: Int): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return true
        }

        return vibrationService.areAllEffectsSupported(effect) != Vibrator.VIBRATION_EFFECT_SUPPORT_NO
    }

    fun isPrimitiveSupported(@SupportedVibrationPrimitive primitive: Int): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return false
        }

        return vibrationService.areAllPrimitivesSupported(primitive)
    }

    fun isEnvelopeSupported(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA &&
                vibrationService.areEnvelopeEffectsSupported()
    }

    fun isFrequencyProfileSupported(): Boolean {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA &&
                vibrationService.frequencyProfile !== null
    }

    fun hasPrimitiveSupport(): Boolean {
        return isPrimitiveSupported(VibrationEffect.Composition.PRIMITIVE_CLICK)
    }

    fun getMinControlPointDurationMillis(): Long {
        return resolveMinControlPointDuration(
            isEnvelopeSupported = isEnvelopeSupported(),
            hasPrimitiveSupport = hasPrimitiveSupport(),
            vendorMinControlPointDurationMillis =
                if (isEnvelopeSupported()) vibrator?.envelopeEffectInfo?.minControlPointDurationMillis else null,
        )
    }

    fun getFrequencyProfile() : VibratorFrequencyProfile? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            vibrator?.frequencyProfile
        } else {
            return null
        }
    }

    fun simulateCompatibilityMode(mode: CompatibilityMode) {
        simulatedMode = mode
        hapticBuilder.simulateCompatibilityMode(mode)
    }

    fun enableImpulseCompositionMode(enabled: Boolean) {
        hapticBuilder.enableImpulseCompositionMode(enabled)
    }

    fun getRealCompatibilityMode(): CompatibilityMode {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
            if (isFrequencyProfileSupported()) {
                CompatibilityMode.ADVANCED_SUPPORT
            } else if (isAmplitudeSupported()) {
                CompatibilityMode.STANDARD_SUPPORT
            } else {
                CompatibilityMode.LIMITED_SUPPORT
            }
        } else {
            if (isAmplitudeSupported()) {
                CompatibilityMode.STANDARD_SUPPORT
            } else {
                CompatibilityMode.LIMITED_SUPPORT
            }
        }
    }

    companion object {
        private const val TAG = "Pulsar"

        const val DEFAULT_MIN_CONTROL_POINT_DURATION_MS = 15L
        const val WEAK_ACTUATOR_MIN_CONTROL_POINT_DURATION_MS = 35L

        fun resolveMinControlPointDuration(
            isEnvelopeSupported: Boolean,
            hasPrimitiveSupport: Boolean,
            vendorMinControlPointDurationMillis: Long?,
        ): Long = when {
            isEnvelopeSupported ->
                vendorMinControlPointDurationMillis ?: DEFAULT_MIN_CONTROL_POINT_DURATION_MS
            !hasPrimitiveSupport -> WEAK_ACTUATOR_MIN_CONTROL_POINT_DURATION_MS
            else -> DEFAULT_MIN_CONTROL_POINT_DURATION_MS
        }
    }
}
