package com.swmansion.pulsar.diagnostics

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import com.swmansion.pulsar.composers.ComposerFactory
import com.swmansion.pulsar.types.PatternData
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

object SensorCapture {
    const val PROPERTY = "debug.pulsar.sensor_capture"

    @Volatile
    internal var recorder: Recorder? = null
    private val switchRead = AtomicBoolean(false)

    val isEnabled: Boolean
        get() = recorder != null

    fun startIfEnabled(context: Context) {
        if (!switchRead.compareAndSet(false, true)) return
        val appContext = context.applicationContext ?: context
        thread(name = "PulsarSensorCaptureSwitch", isDaemon = true) {
            if (isSwitchedOn()) start(appContext)
        }
    }

    fun note(text: String) {
        recorder?.event("note", mapOf("text" to text))
    }

    private fun start(context: Context) {
        val started = Recorder(context)
        recorder = started
        ComposerFactory.current = CapturingComposerFactory(started)
    }

    internal fun encode(pattern: PatternData): Map<String, Any?> =
        mapOf(
            "amplitude" to pattern.continuousPattern.amplitude.map { listOf(it.time, it.value) },
            "frequency" to pattern.continuousPattern.frequency.map { listOf(it.time, it.value) },
            "discrete" to pattern.discretePattern.map { listOf(it.time, it.amplitude, it.frequency) },
        )

    private fun isSwitchedOn(): Boolean =
        try {
            val process = ProcessBuilder("getprop", PROPERTY).redirectErrorStream(true).start()
            val value =
                process.inputStream
                    .bufferedReader()
                    .use { it.readText() }
                    .trim()
            process.waitFor()
            value == "1" || value.equals("true", ignoreCase = true)
        } catch (_: Exception) {
            false
        }

    internal fun toJson(value: Any?): JsonElement =
        when (value) {
            null -> JsonNull
            is JsonElement -> value
            is Boolean -> JsonPrimitive(value)
            is Number -> JsonPrimitive(value)
            is String -> JsonPrimitive(value)
            is Map<*, *> -> JsonObject(value.entries.associate { (k, v) -> k.toString() to toJson(v) })
            is Iterable<*> -> JsonArray(value.map { toJson(it) })
            else -> JsonPrimitive(value.toString())
        }
}

internal class Recorder(
    context: Context,
) : SensorEventListener {
    private val thread = HandlerThread("PulsarSensorCapture").apply { start() }
    private val handler = Handler(thread.looper)
    private val sensors = context.getSystemService(SensorManager::class.java)
    private val accelerometer = sensors?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val gyroscope = sensors?.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
    private val file = captureFile(context)
    private val out = BufferedOutputStream(FileOutputStream(file, false), 64 * 1024)
    private var written = 0L

    private val flush =
        object : Runnable {
            override fun run() {
                out.flush()
                handler.postDelayed(this, FLUSH_INTERVAL_MS)
            }
        }

    init {
        handler.post {
            write("H " + SensorCapture.toJson(header(context)))
            listOfNotNull(accelerometer, gyroscope).forEach { register(it) }
            handler.postDelayed(flush, FLUSH_INTERVAL_MS)
        }
    }

    private fun register(sensor: Sensor) {
        try {
            sensors?.registerListener(this, sensor, FASTEST_SAMPLING_PERIOD_WITHOUT_PERMISSION_US, handler)
        } catch (error: SecurityException) {
            write("E " + SensorCapture.toJson(mapOf("t" to elapsedRealtimeSeconds(), "type" to "sensor-failed", "error" to error.message)))
        }
    }

    fun event(
        type: String,
        fields: Map<String, Any?>,
    ) {
        val event = fields + mapOf("t" to elapsedRealtimeSeconds(), "type" to type)
        handler.post { write("E " + SensorCapture.toJson(event)) }
    }

    override fun onSensorChanged(event: SensorEvent) {
        val t = event.timestamp / 1e9
        val v = event.values
        when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> sample("A", t, v[0] / STANDARD_GRAVITY, v[1] / STANDARD_GRAVITY, v[2] / STANDARD_GRAVITY)
            Sensor.TYPE_GYROSCOPE -> sample("G", t, v[0].toDouble(), v[1].toDouble(), v[2].toDouble())
        }
    }

    override fun onAccuracyChanged(
        sensor: Sensor?,
        accuracy: Int,
    ) = Unit

    private fun sample(
        kind: String,
        t: Double,
        x: Double,
        y: Double,
        z: Double,
    ) {
        write(String.format(Locale.US, "%s %.6f %.6f %.6f %.6f", kind, t, x, y, z))
    }

    private fun write(line: String) {
        if (written >= MAX_FILE_BYTES) return
        val bytes = (line + "\n").toByteArray()
        out.write(bytes)
        written += bytes.size
    }

    private fun header(context: Context): Map<String, Any?> =
        mapOf(
            "version" to 1,
            "platform" to "android",
            "model" to "${Build.MANUFACTURER} ${Build.MODEL}",
            "os" to "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})",
            "bundle" to context.packageName,
            "startUptime" to elapsedRealtimeSeconds(),
            "startWallClock" to System.currentTimeMillis() / 1000.0,
            "accelerometer" to (accelerometer != null),
            "gyro" to (gyroscope != null),
            "accelerometerSensor" to accelerometer?.let { describe(it) },
            "gyroSensor" to gyroscope?.let { describe(it) },
        )

    private fun describe(sensor: Sensor) =
        mapOf(
            "name" to sensor.name,
            "vendor" to sensor.vendor,
            "minDelayUs" to sensor.minDelay,
        )

    companion object {
        const val FLUSH_INTERVAL_MS = 250L
        const val FASTEST_SAMPLING_PERIOD_WITHOUT_PERMISSION_US = 5_000
        const val MAX_FILE_BYTES = 64L * 1024 * 1024
        const val STANDARD_GRAVITY = 9.80665

        fun elapsedRealtimeSeconds(): Double = SystemClock.elapsedRealtimeNanos() / 1e9

        fun captureFile(context: Context): File {
            val root = context.getExternalFilesDir(null) ?: context.cacheDir
            return File(root, "PulsarSensorCapture/session.log").also { it.parentFile?.mkdirs() }
        }
    }
}
