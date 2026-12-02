package com.swmansion.pulsar.composers

import android.os.Build
import android.os.VibrationEffect
import android.util.Log
import com.swmansion.pulsar.audio.AudioHapticPlayer
import com.swmansion.pulsar.audio.AudioSimulator
import com.swmansion.pulsar.diagnostics.SensorCapture
import com.swmansion.pulsar.haptics.HapticEngineWrapper
import com.swmansion.pulsar.haptics.VendorHapticsPatternEncoder
import com.swmansion.pulsar.types.PatternData
import com.swmansion.pulsar.types.PatternSeek
import com.swmansion.pulsar.types.SoundData

class PatternComposer(
    private val engine: HapticEngineWrapper,
    private val audioSimulator: AudioSimulator
) {
    companion object {
        private const val TAG = "Pulsar"

        internal fun isOggUri(uri: String): Boolean {
            val extension = uri.substringAfterLast('/').substringAfterLast('.', "").lowercase()
            return extension == "ogg"
        }
    }

    private var vibrationEffect: VibrationEffect? = null
    private var vendorHapticsPattern: String? = null
    private var audioBuffer: ByteArray? = null

    internal var soundPlayer: AudioHapticPlayer? = null
        private set
    private var useCoupledHaptics = false
    private var capturedPattern: PatternData? = null

    /** Names the pattern in the sensor capture. */
    var captureLabel: String? = null

    /** [fromMs] starts the pattern that far into its own timeline. */
    @JvmOverloads
    fun parsePattern(hapticsData: PatternData, fromMs: Long = 0L) {
        releaseSound()
        val seekedPattern = PatternSeek.patternFrom(hapticsData, fromMs)
        capturedPattern = seekedPattern
        vendorHapticsPattern = if (engine.usesVendorHaptics()) VendorHapticsPatternEncoder.encode(seekedPattern) else null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            vibrationEffect = try {
                engine.getHapticBuilder().createVibrationEffect(seekedPattern)
            } catch (_: IllegalArgumentException) {
                val message = "Skipping invalid haptic pattern after Android validation failure: ${summarizePattern(seekedPattern)}"
                Log.w(TAG, message)
                null
            }
            if (vibrationEffect == null) {
                val message = "Skipping invalid haptic pattern because it produced no playable vibration effect: ${summarizePattern(seekedPattern)}"
                Log.w(TAG, message)
            }
        }

        audioBuffer = audioSimulator.parsePattern(seekedPattern)
    }

    /**
     * The sound's own `startMs`/`durationMs` are the authored trim window in the file; [fromMs]
     * seeks the whole preset, moving audio and haptics together.
     */
    @JvmOverloads
    fun parsePatternWithSound(hapticsData: PatternData, sound: SoundData, fromMs: Long = 0L) {
        parsePattern(hapticsData, fromMs)

        val seekedSound = PatternSeek.soundFrom(sound, fromMs)

        useCoupledHaptics =
            seekedSound.hapticChannels && isOggUri(seekedSound.uri) && engine.supportsAudioCoupledHaptics()

        soundPlayer = AudioHapticPlayer(
            context = engine.getContext(),
            sound = seekedSound,
            hapticChannelsMuted = !useCoupledHaptics,
        ).also { it.load() }
    }

    fun play() {
        markCapture("play")
        val player = soundPlayer
        if (player != null) {
            player.play()
            if (!useCoupledHaptics) {
                playHaptics()
            }
        } else {
            audioSimulator.play(audioBuffer)
            playHaptics()
        }
    }

    private fun playHaptics() {
        engine.playPattern(vendorHapticsPattern, vibrationEffect)
    }

    fun playAudioOnly() {
        markCapture("play-audio-only")
        val player = soundPlayer
        if (player != null) {
            player.play()
        } else {
            audioSimulator.play(audioBuffer)
        }
    }

    private fun markCapture(type: String) {
        SensorCapture.mark(type) {
            mapOf(
                "label" to (captureLabel ?: ""),
                "hasEffect" to (vibrationEffect != null || vendorHapticsPattern != null),
                "coupledHaptics" to useCoupledHaptics,
                "pattern" to capturedPattern?.let { SensorCapture.encode(it) },
            )
        }
    }

    fun stop() {
        SensorCapture.mark("stop") { mapOf("label" to (captureLabel ?: "")) }
        soundPlayer?.stop()
        audioSimulator.stop()
        engine.stop()
    }

    fun release() {
        releaseSound()
    }

    private fun releaseSound() {
        soundPlayer?.release()
        soundPlayer = null
        useCoupledHaptics = false
    }

    private fun summarizePattern(hapticsData: PatternData): String {
        val discreteCount = hapticsData.discretePattern.size
        val amplitudeCount = hapticsData.continuousPattern.amplitude.size
        val frequencyCount = hapticsData.continuousPattern.frequency.size
        val maxDiscreteTime = hapticsData.discretePattern.maxOfOrNull { it.time } ?: -1L
        val maxAmplitudeTime = hapticsData.continuousPattern.amplitude.maxOfOrNull { it.time } ?: -1L
        val maxFrequencyTime = hapticsData.continuousPattern.frequency.maxOfOrNull { it.time } ?: -1L

        return "discreteCount=$discreteCount, amplitudeCount=$amplitudeCount, frequencyCount=$frequencyCount, maxDiscreteTime=$maxDiscreteTime, maxAmplitudeTime=$maxAmplitudeTime, maxFrequencyTime=$maxFrequencyTime"
    }
}
