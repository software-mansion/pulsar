package com.swmansion.pulsar.presets

import com.swmansion.pulsar.Pulsar
import com.swmansion.pulsar.types.PatternData
import com.swmansion.pulsar.composers.PatternComposer

open class Player(
    haptics: Pulsar,
    pattern: PatternData,
    private var audioOnly: Boolean = false
) {
    private var composer: PatternComposer = haptics.getPatternComposer()

    init {
        composer.captureLabel = this::class.java.simpleName
        composer.parsePattern(pattern)
    }

    open fun play() {
        if (audioOnly) {
            composer.playAudioOnly()
            return
        }
        composer.play()
    }

    protected fun playSystemOrFallback(systemPlay: () -> Boolean) {
        composer.playAudioOnly()

        if (!systemPlay()) {
            composer.play()
        }
    }

}
