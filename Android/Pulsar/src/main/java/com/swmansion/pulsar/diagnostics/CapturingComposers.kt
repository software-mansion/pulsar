package com.swmansion.pulsar.diagnostics

import com.swmansion.pulsar.audio.AudioSimulator
import com.swmansion.pulsar.composers.ComposerFactory
import com.swmansion.pulsar.composers.PatternComposer
import com.swmansion.pulsar.types.PatternSeek
import com.swmansion.pulsar.composers.RealtimeComposer
import com.swmansion.pulsar.haptics.HapticEngineWrapper
import com.swmansion.pulsar.types.CompatibilityMode
import com.swmansion.pulsar.types.PatternData
import com.swmansion.pulsar.types.RealtimeComposable
import com.swmansion.pulsar.types.RealtimeComposerStrategy

internal class CapturingComposerFactory(
    private val recorder: Recorder,
) : ComposerFactory() {
    override fun patternComposer(
        engine: HapticEngineWrapper,
        audioSimulator: AudioSimulator,
        name: String?,
    ): PatternComposer = CapturingPatternComposer(engine, audioSimulator, name.orEmpty(), recorder)

    override fun realtimeComposer(
        engine: HapticEngineWrapper,
        strategy: RealtimeComposerStrategy,
        compatibilityMode: CompatibilityMode,
    ): RealtimeComposer =
        super.realtimeComposer(engine, strategy, compatibilityMode).apply {
            delegate = CapturingRealtimeComposable(delegate, engine, recorder)
        }
}

private class CapturingPatternComposer(
    private val engine: HapticEngineWrapper,
    audioSimulator: AudioSimulator,
    private val name: String,
    private val recorder: Recorder,
) : PatternComposer(engine, audioSimulator) {
    private var pattern: PatternData? = null

    override fun parsePattern(
        hapticsData: PatternData,
        fromMs: Long,
    ) {
        pattern = PatternSeek.patternFrom(hapticsData, fromMs)
        super.parsePattern(hapticsData, fromMs)
    }

    override fun play() {
        recordPlay("play")
        super.play()
    }

    override fun playAudioOnly() {
        recordPlay("play-audio-only")
        super.playAudioOnly()
    }

    override fun stop() {
        recorder.event("stop", mapOf("label" to name))
        super.stop()
    }

    private fun recordPlay(type: String) {
        recorder.event(
            type,
            mapOf(
                "label" to name,
                "hapticsAvailable" to engine.canVibrate(),
                "pattern" to pattern?.let { SensorCapture.encode(it) },
            ),
        )
    }
}

private class CapturingRealtimeComposable(
    private val composer: RealtimeComposable,
    private val engine: HapticEngineWrapper,
    private val recorder: Recorder,
) : RealtimeComposable by composer {
    override fun set(
        amplitude: Float,
        frequency: Float,
    ) {
        recorder.event("realtime-set", levels(amplitude, frequency))
        composer.set(amplitude, frequency)
    }

    override fun playDiscrete(
        amplitude: Float,
        frequency: Float,
    ) {
        recorder.event("realtime-discrete", levels(amplitude, frequency))
        composer.playDiscrete(amplitude, frequency)
    }

    override fun stop() {
        recorder.event("realtime-stop", emptyMap())
        composer.stop()
    }

    private fun levels(
        amplitude: Float,
        frequency: Float,
    ) = mapOf("amplitude" to amplitude, "frequency" to frequency, "hapticsAvailable" to engine.canVibrate())
}
