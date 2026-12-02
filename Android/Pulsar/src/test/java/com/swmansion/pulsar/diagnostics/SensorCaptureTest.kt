package com.swmansion.pulsar.diagnostics

import com.swmansion.pulsar.types.PatternData
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class SensorCaptureTest {
    @Test
    fun isOffAndBuildsNoEventsWithoutTheSwitch() {
        var built = false
        SensorCapture.mark("play") {
            built = true
            emptyMap()
        }
        assertFalse(SensorCapture.isEnabled)
        assertFalse(built)
    }

    @Test
    fun encodesPatternsInTheSameShapeAsTheIosCapture() {
        val pattern =
            PatternData(
                rawContinuousPattern = listOf(listOf(listOf(0f, 0.5f), listOf(100f, 1f)), listOf(listOf(0f, 0.25f))),
                rawDiscretePattern = listOf(listOf(50f, 0.75f, 0.5f)),
            )
        val json = SensorCapture.toJson(mapOf("type" to "play", "pattern" to SensorCapture.encode(pattern)))
        assertEquals(
            """{"type":"play","pattern":{"amplitude":[[0,0.5],[100,1.0]],"frequency":[[0,0.25]],"discrete":[[50,0.75,0.5]]}}""",
            json.toString(),
        )
    }
}
