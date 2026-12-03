package com.swmansion.pulsarapp.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.swmansion.pulsar.Pulsar
import com.swmansion.pulsar.diagnostics.SensorCapture
import com.swmansion.pulsar.types.Preset
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.random.Random

/**
 * Scripted runs with known ground truth, for calibrating `tools/haptics-verify` against the
 * sensor capture (`adb shell setprop debug.pulsar.sensor_capture 1`).
 */
@Composable
fun SensorLabScreen(pulsar: Pulsar?) {
    pulsar ?: return
    val scope = rememberCoroutineScope()
    var status by remember { mutableStateOf("Idle") }
    var running by remember { mutableStateOf(false) }
    val lab = remember { SensorLab(pulsar) { status = it } }

    fun run(script: suspend SensorLab.() -> Unit) {
        running = true
        scope.launch {
            lab.script()
            SensorCapture.note("done")
            status = "Done"
            running = false
        }
    }

    Column(
        modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("Sensor Lab", style = MaterialTheme.typography.headlineLarge)
        Text(
            if (SensorCapture.isEnabled) "Capture ON" else "Capture OFF (setprop debug.pulsar.sensor_capture 1)",
            color = if (SensorCapture.isEnabled) Color(0xFF2E7D32) else Color.Red,
        )
        Text(
            status,
            fontFamily = FontFamily.Monospace,
            modifier = Modifier.semantics { contentDescription = "sensor-lab-status: $status" },
        )
        Button(onClick = { run { calibration() } }, enabled = !running) { Text("Run calibration") }
        Button(onClick = { run { sweep() } }, enabled = !running) { Text("Run amplitude sweep") }
        Button(onClick = { run { softSweep() } }, enabled = !running) { Text("Run soft sweep") }
        Button(onClick = { run { orientationCheck() } }, enabled = !running) { Text("Run orientation check") }
    }
}

class SensorLab(
    private val pulsar: Pulsar,
    private val report: (String) -> Unit,
) {
    private val presets =
        listOf(
            "Feather" to 0.18, "Dewdrop" to 0.21, "Afterglow" to 0.15, "Glitch" to 0.22,
            "Buzz" to 0.35, "Anvil" to 0.5, "Aftershock" to 0.5, "Crescendo" to 0.6,
            "CoinDrop" to 0.68, "Rain" to 0.95, "Heartbeat" to 1.0, "Explosion" to 1.0,
            "Hammer" to 1.05, "Alarm" to 1.13, "Drone" to 1.78, "Spin" to 1.81, "Breath" to 3.2,
        )
    private val truncated = listOf("Drone" to 1.78, "Breath" to 3.2, "Hammer" to 1.05, "Spin" to 1.81)
    private val interrupted = listOf("Hammer" to 1.05, "Alarm" to 1.13, "Spin" to 1.81, "Heartbeat" to 1.0)

    suspend fun calibration() {
        val library = pulsar.getPresets()
        report("Warm-up")
        SensorCapture.note("warmup Feather")
        library.getByName("Feather")?.play()
        pause(2.5)

        for ((name, duration) in presets) {
            report("Play $name")
            SensorCapture.note("expect $name")
            library.getByName(name)?.play()
            pause(duration + 2.0)
        }
        for ((name, duration) in truncated) {
            report("Truncate $name")
            SensorCapture.note("truncate $name 0.4")
            val preset = library.getByName(name)
            preset?.play()
            pause(duration * 0.4)
            stopPlayer(preset)
            pause(2.5)
        }
        for ((name, duration) in interrupted) {
            report("Interrupt $name")
            SensorCapture.note("interrupt $name 0.5")
            library.getByName(name)?.play()
            pause(duration * 0.5)
            pulsar.stopHaptics()
            pause(0.5)
            pulsar.enableHaptics(false)
            pulsar.enableHaptics(true)
            pause(2.0)
        }
        for (index in 1..4) {
            report("Silent control $index")
            SensorCapture.note("control-silent")
            pause(2.0)
        }
    }

    private fun stopPlayer(preset: Preset?) {
        val stopper = pulsar.getPatternComposer()
        stopper.captureLabel = preset?.let { it::class.java.simpleName }
        stopper.stop()
    }

    suspend fun sweep() {
        val composer = pulsar.getRealtimeComposer()
        for (sharpness in listOf(0f, 0.5f, 1f)) {
            report("Sweep sharpness $sharpness")
            SensorCapture.note("sweep sharpness $sharpness")
            for (step in 1..10) {
                composer.set(step / 10f, sharpness)
                pause(0.4)
                composer.set(0f, sharpness)
                pause(0.6)
            }
            composer.stop()
            pause(2.0)
        }
        for (sharpness in listOf(0f, 0.5f, 1f)) {
            report("Transients sharpness $sharpness")
            SensorCapture.note("transients sharpness $sharpness")
            for (step in 1..10) {
                composer.playDiscrete(step / 10f, sharpness)
                pause(0.6)
            }
            pause(1.5)
        }
    }

    private sealed interface SoftTrial {
        data class Continuous(val amplitude: Float, val sharpness: Float) : SoftTrial

        data class Tap(val amplitude: Float, val sharpness: Float) : SoftTrial

        data class Preset(val name: String, val duration: Double) : SoftTrial

        data object Silent : SoftTrial
    }

    suspend fun softSweep() {
        val trials = (List(3) { softRepetition() }.flatten() + List(30) { SoftTrial.Silent }).shuffled(Random(319))
        play(trials)
    }

    /** A short mix of presets, soft haptics and silence, to repeat with the phone in each orientation. */
    suspend fun orientationCheck() {
        SensorCapture.note("orientation-check")
        val sharpnesses = listOf(0f, 0.5f, 1f)
        val trials =
            presets.map { SoftTrial.Preset(it.first, it.second) } +
                listOf(0.2f, 0.3f).flatMap { a -> sharpnesses.map { SoftTrial.Tap(a, it) } } +
                listOf(0.15f, 0.3f).flatMap { a -> sharpnesses.map { SoftTrial.Continuous(a, it) } } +
                List(8) { SoftTrial.Silent }
        play(trials.shuffled(Random(7)))
    }

    private suspend fun play(trials: List<SoftTrial>) {
        val composer = pulsar.getRealtimeComposer()
        val library = pulsar.getPresets()
        report("Warm-up")
        composer.playDiscrete(1f, 0.5f)
        pause(2.0)
        trials.forEachIndexed { index, trial ->
            report("Trial ${index + 1}/${trials.size}")
            when (trial) {
                is SoftTrial.Continuous -> {
                    SensorCapture.note("soft continuous ${trial.amplitude} ${trial.sharpness}")
                    composer.set(trial.amplitude, trial.sharpness)
                    pause(1.0)
                    composer.stop()
                    pause(1.5)
                }
                is SoftTrial.Tap -> {
                    SensorCapture.note("soft tap ${trial.amplitude} ${trial.sharpness}")
                    composer.playDiscrete(trial.amplitude, trial.sharpness)
                    pause(1.5)
                }
                is SoftTrial.Preset -> {
                    SensorCapture.note("soft preset ${trial.name}")
                    library.getByName(trial.name)?.play()
                    pause(trial.duration + 1.5)
                }
                SoftTrial.Silent -> {
                    SensorCapture.note("soft silent")
                    pause(1.5)
                }
            }
        }
    }

    private fun softRepetition(): List<SoftTrial> {
        val sharpnesses = listOf(0f, 0.5f, 1f)
        val continuous =
            listOf(0.05f, 0.1f, 0.15f, 0.2f, 0.3f).flatMap { a -> sharpnesses.map { SoftTrial.Continuous(a, it) } }
        val taps = listOf(0.1f, 0.2f, 0.3f, 0.4f, 0.5f).flatMap { a -> sharpnesses.map { SoftTrial.Tap(a, it) } }
        val presets =
            listOf("Rain" to 0.95, "Breath" to 3.2, "Drone" to 1.78, "Feather" to 0.18).map {
                SoftTrial.Preset(it.first, it.second)
            }
        return continuous + taps + presets
    }

    private suspend fun pause(seconds: Double) = delay((seconds * 1000).toLong())
}
