package com.swmansion.pulsar.composers

import com.swmansion.pulsar.audio.AudioSimulator
import com.swmansion.pulsar.haptics.HapticEngineWrapper
import com.swmansion.pulsar.types.CompatibilityMode
import com.swmansion.pulsar.types.RealtimeComposerStrategy

internal open class ComposerFactory {
    open fun patternComposer(
        engine: HapticEngineWrapper,
        audioSimulator: AudioSimulator,
        name: String?,
    ): PatternComposer = PatternComposer(engine, audioSimulator)

    open fun realtimeComposer(
        engine: HapticEngineWrapper,
        strategy: RealtimeComposerStrategy,
        compatibilityMode: CompatibilityMode,
    ): RealtimeComposer = RealtimeComposer(engine, strategy, compatibilityMode)

    companion object {
        @Volatile
        var current = ComposerFactory()
    }
}
