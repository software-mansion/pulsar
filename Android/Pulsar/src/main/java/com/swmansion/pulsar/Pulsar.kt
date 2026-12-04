package com.swmansion.pulsar

import android.app.Activity
import android.content.Context
import com.swmansion.pulsar.audio.AudioSimulator
import com.swmansion.pulsar.bundle.BundleDescriptor
import com.swmansion.pulsar.bundle.BundleLoaderImpl
import com.swmansion.pulsar.bundle.BundleResolver
import com.swmansion.pulsar.bundle.LoadedBundle
import com.swmansion.pulsar.bundle.PulsarBundleException
import com.swmansion.pulsar.composers.ComposerFactory
import com.swmansion.pulsar.composers.PatternComposer
import com.swmansion.pulsar.composers.RealtimeComposer
import com.swmansion.pulsar.diagnostics.SensorCapture
import com.swmansion.pulsar.haptics.HapticEngineWrapper
import com.swmansion.pulsar.presets.PresetsWrapper
import com.swmansion.pulsar.types.CompatibilityMode
import com.swmansion.pulsar.types.HapticCapabilities
import com.swmansion.pulsar.types.RealtimeComposerStrategy
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

open class Pulsar(protected var context: Context) {
    protected val engine = HapticEngineWrapper(context)
    private val audioSimulator = AudioSimulator(hapticSupport())
    protected var _presets: PresetsWrapper? = null
    var realtimeComposerStrategy =
        if (hapticSupport() >= CompatibilityMode.STANDARD_SUPPORT) {
            RealtimeComposerStrategy.ENVELOPE_WITH_DISCRETE_PRIMITIVES
        } else if (hapticSupport() >= CompatibilityMode.LIMITED_SUPPORT) {
            RealtimeComposerStrategy.PRIMITIVE_COMPLEX
        } else {
            RealtimeComposerStrategy.PRIMITIVE_TICK
        }
    private var realtimeComposer: RealtimeComposer? = null

    init {
        SensorCapture.startIfEnabled(context)
    }

    protected open fun createPresets(): PresetsWrapper =
        PresetsWrapper(this, ActivityProvider(context as Activity), engine)

    fun getPresets(): PresetsWrapper {
        if (_presets == null) {
            _presets = createPresets()
        }
        return _presets!!
    }

    fun getPatternComposer(): PatternComposer = ComposerFactory.current.patternComposer(engine, audioSimulator, name = null)

    internal fun getPatternComposer(name: String): PatternComposer =
        ComposerFactory.current.patternComposer(engine, audioSimulator, name)

    fun getRealtimeComposer(strategy: RealtimeComposerStrategy? = null): RealtimeComposer {
        if (realtimeComposer == null) {
            val composerStrategy = strategy ?: realtimeComposerStrategy
            realtimeComposer = ComposerFactory.current.realtimeComposer(engine, composerStrategy, hapticSupport())
            realtimeComposerStrategy = composerStrategy
        }
        if (strategy != null && strategy != realtimeComposerStrategy) {
            realtimeComposer = ComposerFactory.current.realtimeComposer(engine, strategy, hapticSupport())
            realtimeComposerStrategy = strategy
        }
        return realtimeComposer!!
    }

    fun hapticSupport(): CompatibilityMode {
        return engine.getRealCompatibilityMode()
    }

    fun hapticCapabilities(): HapticCapabilities =
        HapticCapabilities(
            hasAmplitudeControl = engine.isAmplitudeSupported(),
            hasPrimitiveSupport = engine.hasPrimitiveSupport(),
            isEnvelopeSupported = engine.isEnvelopeSupported(),
            isFrequencyProfileSupported = engine.isFrequencyProfileSupported(),
            minControlPointDurationMillis = engine.getMinControlPointDurationMillis(),
        )

    fun forceHapticsSupportLevel(mode: CompatibilityMode) {
        engine.simulateCompatibilityMode(mode)
        audioSimulator.setCompatibilityMode(mode)
    }

    fun preloadPresets(presetNames: List<String>) {
        this.getPresets().preloadPresetByNames(presetNames)
    }

    fun enableHaptics(state: Boolean) {
        engine.enableHaptics(state)
    }

    fun enableSound(state: Boolean) {
        audioSimulator.enableSound(state)
    }

    fun enableCache(state: Boolean) {
        this.getPresets().enableCache(state)
    }

    fun clearCache() {
        this.getPresets().resetCache()
    }

    fun stopHaptics() {
        engine.stop()
    }

    fun enableImpulseCompositionMode(state: Boolean) {
        engine.enableImpulseCompositionMode(state)
    }

    // region: preset bundles

    /** Load a `.pulsar` bundle from raw bytes (used by the React Native / Flutter bridges). */
    fun loadBundle(bytes: ByteArray): LoadedBundle = BundleLoaderImpl.load(this, context, bytes)

    /** Load a `.pulsar` bundle from a file path. */
    fun loadBundle(path: String): LoadedBundle = loadBundle(File(path).readBytes())

    /** Load a `.pulsar` bundle bundled under `src/main/assets/`. */
    fun loadBundleFromAsset(assetName: String): LoadedBundle =
        context.assets.open(assetName).use { loadBundle(it.readBytes()) }

    /**
     * Typed load for Kotlin consumers, using a `pulsar-gen`-generated descriptor.
     *
     *     val bundle = pulsar.loadBundleSync(AcmePack.descriptor)
     *     bundle.heartbeatV2.play()
     */
    suspend fun <P> loadBundleAsync(descriptor: BundleDescriptor<P>, strict: Boolean = true): P =
        withContext(Dispatchers.IO) { loadBundleSync(descriptor, strict) }

    fun <P> loadBundleSync(descriptor: BundleDescriptor<P>, strict: Boolean = true): P {
        val loaded = loadBundleFromAsset(descriptor.assetName)
        if (strict && descriptor.contentHash.isNotEmpty() && loaded.contentHash != descriptor.contentHash) {
            throw PulsarBundleException(
                "Bundle content hash mismatch: generated types expect ${descriptor.contentHash} " +
                    "but the loaded bundle is ${loaded.contentHash}. Re-export the bundle or regenerate the types.",
            )
        }
        val missing = descriptor.presetIds.filter { loaded.handle(it) == null }
        if (missing.isNotEmpty()) {
            throw PulsarBundleException("Bundle is missing preset(s) $missing — regenerate types with pulsar-gen")
        }
        return descriptor.build(BundleResolver(loaded))
    }

    // endregion
}
