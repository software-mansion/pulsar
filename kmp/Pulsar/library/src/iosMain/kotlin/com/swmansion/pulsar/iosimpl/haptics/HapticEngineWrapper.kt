package com.swmansion.pulsar.kmp.iosimpl.haptics

import com.swmansion.pulsar.kmp.Pulsar
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.ObjCAction
import kotlin.experimental.ExperimentalNativeApi
import kotlin.native.ref.WeakReference
import platform.CoreHaptics.CHHapticAdvancedPatternPlayerProtocol
import platform.CoreHaptics.CHHapticAudioResourceID
import platform.CoreHaptics.CHHapticEngine
import platform.CoreHaptics.CHHapticEvent
import platform.CoreHaptics.CHHapticEventParameter
import platform.CoreHaptics.CHHapticEventParameterIDHapticIntensity
import platform.CoreHaptics.CHHapticEventParameterIDHapticSharpness
import platform.CoreHaptics.CHHapticEventTypeHapticContinuous
import platform.CoreHaptics.CHHapticPattern
import platform.CoreHaptics.CHHapticPatternPlayerProtocol
import platform.Foundation.NSLog
import platform.Foundation.NSURL
import platform.Foundation.NSNotification
import platform.Foundation.NSNotificationCenter
import platform.Foundation.NSProcessInfo
import platform.UIKit.UIApplication
import platform.UIKit.UIApplicationDidBecomeActiveNotification
import platform.UIKit.UIApplicationDidEnterBackgroundNotification
import platform.UIKit.UIApplicationWillEnterForegroundNotification
import platform.UIKit.UIApplicationWillResignActiveNotification
import platform.darwin.NSObject
import platform.posix.QOS_CLASS_USER_INITIATED
import platform.darwin.dispatch_async
import platform.darwin.dispatch_get_main_queue
import platform.darwin.dispatch_queue_attr_make_with_qos_class
import platform.darwin.dispatch_queue_create
import platform.objc.sel_registerName

@OptIn(ExperimentalForeignApi::class, ExperimentalNativeApi::class)
internal class IOSHapticEngineWrapper(
    private val createEngine: () -> HapticEngine = CoreHapticsEngine::create,
    querySupportsHaptics: () -> Boolean = { CHHapticEngine.capabilitiesForHardware().supportsHaptics() },
    queryIsAppActive: () -> Boolean = { UIApplication.sharedApplication.isActiveState() },
) {
    private var engine: HapticEngine? = null
    private var initialized = false
    var isHapticsEnabled: Boolean = true
        private set
    private var isAppActive = queryIsAppActive()
    private val playerRegistry = mutableMapOf<Int, CHHapticPatternPlayerProtocol>()
    private val playerCreationOrder = mutableListOf<Int>()
    private var nextPlayerId = 0
    private var cachedRealtimePlayer: CHHapticAdvancedPatternPlayerProtocol? = null
    private val lifecycleObserver = IOSAppLifecycleObserver(this)

    // Creating and starting an engine can block for seconds (e.g. when the haptic
    // server is slow to answer), so it runs on this queue instead of the main thread.
    private val engineQueue = dispatch_queue_create(
        "com.swmansion.pulsar.engine",
        dispatch_queue_attr_make_with_qos_class(null, QOS_CLASS_USER_INITIATED, 0),
    )

    // The start in flight, if any. Cleared on shutdown, so that a start which finishes
    // afterwards is discarded.
    private var pendingStart: PendingEngineStart? = null

    // Set by a stop while starting: the engine is kept, but stopped once the start finishes,
    // unless haptics are requested again before that.
    private var isPendingStartCancelled = false

    // Devices that fail to create an engine tend to fail every time, so a failed creation is
    // retried only after something changes: activation, an engine reset or re-enabling haptics.
    private var startFailed = false

    // Bumped whenever audio resources registered earlier stop being valid (a new engine or a reset).
    var engineGeneration = 0
        private set

    // Hardware support can't change while the app runs, so CoreHaptics is asked once.
    private val supportsHaptics by lazy(querySupportsHaptics)
    private var installedEngineId = 0

    // Plays requested while the engine starts, started once it runs. Stopping haptics, the
    // player or a failed start drops them.
    private val queuedPlays = mutableListOf<QueuedPlay>()

    // A queued play that would start later than this (in seconds) after it was requested is
    // dropped instead: a haptic that lags its trigger by more than this no longer reads as feedback for it.
    var maxQueuedPlayDelay: Double = 1.0

    val isEngineRunning: Boolean
        get() = initialized

    private val runningEngine: HapticEngine?
        get() = if (initialized) engine else null

    init {
        if (!isHapticsSupported()) {
            log("Device does not support haptics")
        } else {
            startEngine()
            registerAppLifecycleObservers()
        }
    }

    fun enableHaptics(state: Boolean) {
        if (isHapticsEnabled == state) return
        isHapticsEnabled = state
        if (!state) {
            stopHaptics()
        } else {
            startFailed = false
            startEngine()
        }
    }

    fun stopHaptics() {
        clearPlayerState(stopPlayers = true)
        runCatching { engine?.stop() }
        initialized = false
        isPendingStartCancelled = true
    }

    fun shutDownEngine() {
        stopHaptics()
        engine = null
        pendingStart = null
    }

    fun createPlayer(pattern: CHHapticPattern?): Int? {
        if (!canPlayHaptics()) return null
        startEngine()
        // While the engine is still starting, hand out an id without a player.
        // playPlayer builds the player from the pattern once the engine runs.
        if (!initialized) return reservePlayerId()
        val player = buildPatternPlayer(pattern) ?: return null
        return registerPlayer(player)
    }

    /**
     * Returns null without waiting while the engine is still starting.
     * The id is valid only while [engineGeneration] stays the same.
     */
    fun registerAudioResource(url: NSURL): CHHapticAudioResourceID? {
        if (!canPlayHaptics()) return null
        startEngine()
        return runCatching { runningEngine?.registerAudioResource(url) }
            .onFailure { log("Error registering audio resource: ${it.message}") }
            .getOrNull()
    }

    fun unregisterAudioResource(id: CHHapticAudioResourceID) {
        runCatching { engine?.unregisterAudioResource(id) }
            .onFailure { log("Error unregistering audio resource: ${it.message}") }
    }

    fun getRealtimePlayer(): CHHapticAdvancedPatternPlayerProtocol? {
        if (!canPlayHaptics()) return null
        startEngine()
        cachedRealtimePlayer?.let { return it }
        return makeRealtimePlayer().also { cachedRealtimePlayer = it }
    }

    fun playPlayer(id: Int, pattern: CHHapticPattern? = null) {
        if (!canPlayHaptics()) return
        playerRegistry[id]?.let {
            startPlayer(it, "Error starting player")
            return
        }
        pattern ?: return
        startEngine()
        if (!initialized) {
            queuePlayUntilEngineStarts(id, pattern)
            return
        }
        val player = buildPatternPlayer(pattern) ?: return
        registerRecreatedPlayer(player, id)
        startPlayer(player, "Error starting recreated player")
    }

    fun stopPlayer(id: Int) {
        dropQueuedPlay(id)
        playerRegistry[id]?.let { stopPlayer(it, "Error stopping player") }
    }

    fun removePlayer(id: Int) {
        dropQueuedPlay(id)
        runCatching { playerRegistry[id]?.stopAtTime(0.0, null) }
        playerRegistry.remove(id)
        playerCreationOrder.removeAll { it == id }
    }

    /** Starts the engine in the background unless it is running or starting already. */
    fun prepareEngine() {
        startEngine()
    }

    fun updatePlaybackAvailability(isActive: Boolean) {
        isAppActive = isActive
    }

    fun canPlayHaptics(): Boolean = isHapticsEnabled && isAppActive && isHapticsSupported()

    fun isHapticsSupported(): Boolean = supportsHaptics

    private fun registerAppLifecycleObservers() {
        val center = NSNotificationCenter.defaultCenter
        center.addObserver(
            lifecycleObserver,
            selector = sel_registerName("appDidEnterBackground:"),
            name = UIApplicationDidEnterBackgroundNotification,
            `object` = null,
        )
        center.addObserver(
            lifecycleObserver,
            selector = sel_registerName("appWillEnterForeground:"),
            name = UIApplicationWillEnterForegroundNotification,
            `object` = null,
        )
        center.addObserver(
            lifecycleObserver,
            selector = sel_registerName("appDidBecomeActive:"),
            name = UIApplicationDidBecomeActiveNotification,
            `object` = null,
        )
        center.addObserver(
            lifecycleObserver,
            selector = sel_registerName("appWillResignActive:"),
            name = UIApplicationWillResignActiveNotification,
            `object` = null,
        )
    }

    fun appDidEnterBackground() {
        updatePlaybackAvailability(false)
        suspendHaptics()
    }

    fun appWillEnterForeground() {
        updatePlaybackAvailability(UIApplication.sharedApplication.isActiveState())
    }

    fun appDidBecomeActive() {
        updatePlaybackAvailability(true)
        // Restart the existing engine: creating a new one can block for seconds.
        startFailed = false
        startEngine()
    }

    fun appWillResignActive() {
        updatePlaybackAvailability(false)
        suspendHaptics()
    }

    private fun suspendHaptics() {
        stopHaptics()
    }

    private fun startEngine() {
        if (initialized || startFailed || !canPlayHaptics()) return
        isPendingStartCancelled = false
        if (pendingStart != null) return

        val start = PendingEngineStart(engine, createEngine)
        pendingStart = start
        val wrapper = WeakReference(this)
        dispatch_async(engineQueue) {
            start.run()
            dispatch_async(dispatch_get_main_queue()) {
                val self = wrapper.get()
                if (self == null) start.stopStartedEngine() else self.finishStartingEngine(start)
            }
        }
    }

    private fun finishStartingEngine(start: PendingEngineStart) {
        val result = start.result
        if (start !== pendingStart || result == null) {
            start.stopStartedEngine()
            return
        }

        pendingStart = null
        result.onSuccess { started ->
            if (started !== engine) {
                engine = started
                engineGeneration += 1
                setupEngineHandlers()
            }
            if (isPendingStartCancelled) {
                runCatching { started.stop() }
            } else {
                initialized = true
                startQueuedPlays()
            }
        }.onFailure {
            log("Error starting engine: ${it.message}")
            engine = null
            if (start.createsEngine) {
                startFailed = true
                queuedPlays.clear()
            } else if (!isPendingStartCancelled) {
                // The system may have destroyed the engine that failed to restart, so try a new one.
                startEngine()
            }
        }
    }

    private fun setupEngineHandlers() {
        // CoreHaptics invokes these handlers from an internal background queue.
        // Every other path through this object (public API on the main thread,
        // UIApplication.* notifications) mutates shared state on the main thread.
        // Hop the handler bodies to main so a CoreHaptics-triggered callback cannot
        // race with a concurrent createPlayer / playPlayer / stopHaptics.
        //
        // Handlers of an engine that has since been dropped or replaced are ignored.
        installedEngineId += 1
        val engineId = installedEngineId
        val wrapper = WeakReference(this)

        engine?.stoppedHandler = {
            dispatch_async(dispatch_get_main_queue()) {
                val self = wrapper.get()
                if (self != null && self.isInstalledEngine(engineId)) {
                    self.initialized = false
                    self.clearPlayerState(stopPlayers = false)
                }
            }
        }

        // After a reset, players and audio resources are gone, but the engine itself
        // can be started again, which avoids creating a new one.
        engine?.resetHandler = {
            dispatch_async(dispatch_get_main_queue()) {
                val self = wrapper.get()
                if (self != null && self.isInstalledEngine(engineId)) {
                    self.initialized = false
                    self.clearPlayerState(stopPlayers = false)
                    self.engineGeneration += 1
                    self.startFailed = false
                    self.startEngine()
                }
            }
        }
    }

    private fun isInstalledEngine(engineId: Int): Boolean =
        engine != null && installedEngineId == engineId

    private fun buildPatternPlayer(pattern: CHHapticPattern?): CHHapticPatternPlayerProtocol? {
        val engine = runningEngine ?: return null
        val player = runCatching {
            engine.makePlayer(
                pattern ?: CHHapticPattern(events = emptyList<Any>(), parameters = emptyList<Any>(), error = null),
            )
        }.getOrNull()
        if (player == null) log("Error making haptic player")
        return player
    }

    private fun makeRealtimePlayer(): CHHapticAdvancedPatternPlayerProtocol? {
        val engine = runningEngine ?: return null
        val event = CHHapticEvent(
            eventType = CHHapticEventTypeHapticContinuous,
            parameters = listOf(
                CHHapticEventParameter(CHHapticEventParameterIDHapticIntensity, 1.0f),
                CHHapticEventParameter(CHHapticEventParameterIDHapticSharpness, 0.0f),
            ),
            relativeTime = 0.0,
            duration = 100.0,
        )
        val pattern = CHHapticPattern(events = listOf(event), parameters = emptyList<Any>(), error = null)
        val player = runCatching { engine.makeAdvancedPlayer(pattern) }.getOrNull()
        if (player == null) log("Error creating realtime player")
        return player
    }

    private fun clearPlayerState(stopPlayers: Boolean) {
        if (stopPlayers) {
            playerRegistry.values.forEach { runCatching { it.stopAtTime(0.0, null) } }
            runCatching { cachedRealtimePlayer?.stopAtTime(0.0, null) }
        }
        playerRegistry.clear()
        playerCreationOrder.clear()
        cachedRealtimePlayer = null
        queuedPlays.clear()
    }

    private fun registerPlayer(player: CHHapticPatternPlayerProtocol): Int {
        evictOldestPlayerIfNeeded()
        val id = reservePlayerId()
        playerRegistry[id] = player
        playerCreationOrder += id
        return id
    }

    private fun reservePlayerId(): Int = nextPlayerId++

    private fun registerRecreatedPlayer(player: CHHapticPatternPlayerProtocol, id: Int) {
        evictOldestPlayerIfNeeded()
        playerRegistry[id] = player
        playerCreationOrder += id
    }

    private fun evictOldestPlayerIfNeeded() {
        if (playerRegistry.size < 20) return
        val oldestId = playerCreationOrder.removeAt(0)
        runCatching { playerRegistry[oldestId]?.stopAtTime(0.0, null) }
        playerRegistry.remove(oldestId)
    }

    private fun startPlayer(player: CHHapticPatternPlayerProtocol, errorPrefix: String) {
        runCatching { player.startAtTime(0.0, null) }
            .onFailure { log("$errorPrefix: ${it.message}") }
    }

    private fun stopPlayer(player: CHHapticPatternPlayerProtocol, errorPrefix: String) {
        runCatching { player.stopAtTime(0.0, null) }
            .onFailure { log("$errorPrefix: ${it.message}") }
    }

    private fun queuePlayUntilEngineStarts(id: Int, pattern: CHHapticPattern) {
        if (pendingStart == null) return
        dropQueuedPlay(id)
        queuedPlays += QueuedPlay(id, pattern, requestedAt = uptimeSeconds())
    }

    private fun dropQueuedPlay(id: Int) {
        queuedPlays.removeAll { it.id == id }
    }

    private fun startQueuedPlays() {
        val plays = queuedPlays.toList()
        queuedPlays.clear()
        val now = uptimeSeconds()
        for (play in plays) {
            val delay = now - play.requestedAt
            if (delay > maxQueuedPlayDelay) {
                log("dropped a haptic requested ${(delay * 1000).toInt()} ms before the engine started")
                continue
            }
            val player = buildPatternPlayer(play.pattern) ?: continue
            registerRecreatedPlayer(player, play.id)
            startPlayer(player, "Error starting queued player")
        }
    }

    private fun uptimeSeconds(): Double = NSProcessInfo.processInfo.systemUptime
}

private class QueuedPlay(val id: Int, val pattern: CHHapticPattern, val requestedAt: Double)

/**
 * Creates (if needed) and starts an engine on the engine queue. [result] is written
 * there and read on main only from the block dispatched after [run] returns.
 */
private class PendingEngineStart(
    private val engine: HapticEngine?,
    private val createEngine: () -> HapticEngine,
) {
    var result: Result<HapticEngine>? = null
        private set

    val createsEngine: Boolean
        get() = engine == null

    fun run() {
        result = runCatching { (engine ?: createEngine()).also { it.start() } }
    }

    fun stopStartedEngine() {
        result?.getOrNull()?.let { runCatching { it.stop() } }
    }
}

private fun UIApplication.isActiveState(): Boolean =
    applicationState.name == "UIApplicationStateActive"

@OptIn(kotlinx.cinterop.BetaInteropApi::class)
internal class IOSAppLifecycleObserver(
    private val engine: IOSHapticEngineWrapper,
) : NSObject() {
    @ObjCAction
    @Suppress("UNUSED_PARAMETER")
    fun appDidEnterBackground(notification: NSNotification) {
        engine.appDidEnterBackground()
    }

    @ObjCAction
    @Suppress("UNUSED_PARAMETER")
    fun appWillEnterForeground(notification: NSNotification) {
        engine.appWillEnterForeground()
    }

    @ObjCAction
    @Suppress("UNUSED_PARAMETER")
    fun appDidBecomeActive(notification: NSNotification) {
        engine.appDidBecomeActive()
    }

    @ObjCAction
    @Suppress("UNUSED_PARAMETER")
    fun appWillResignActive(notification: NSNotification) {
        engine.appWillResignActive()
    }
}

internal fun log(message: String) {
    NSLog("Pulsar: $message")
}
