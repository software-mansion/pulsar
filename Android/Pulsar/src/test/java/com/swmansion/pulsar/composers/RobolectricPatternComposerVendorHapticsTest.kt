package com.swmansion.pulsar.composers

import com.swmansion.pulsar.audio.AudioSimulator
import com.swmansion.pulsar.haptics.FakeVendorHaptics
import com.swmansion.pulsar.haptics.VendorHapticsPhone
import com.swmansion.pulsar.types.CompatibilityMode
import com.swmansion.pulsar.types.ConfigPoint
import com.swmansion.pulsar.types.ContinuousPattern
import com.swmansion.pulsar.types.PatternData
import com.swmansion.pulsar.types.ValuePoint
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RobolectricPatternComposerVendorHapticsTest {

    private val pattern = PatternData(
        continuousPattern = ContinuousPattern(
            amplitude = listOf(ValuePoint(0L, 0f), ValuePoint(100L, 1f), ValuePoint(300L, 0f)),
            frequency = listOf(ValuePoint(0L, 0.5f), ValuePoint(300L, 0.5f)),
        ),
        discretePattern = listOf(ConfigPoint(0L, 1f, 0.3f)),
    )

    private fun play(phone: VendorHapticsPhone): PatternComposer =
        PatternComposer(phone.engine, AudioSimulator(CompatibilityMode.LIMITED_SUPPORT)).apply {
            parsePattern(pattern)
            play()
        }

    @Test
    fun limitedPhoneWithVendorEnginePlaysTheEncodedPattern() {
        val vendor = FakeVendorHaptics()
        val phone = VendorHapticsPhone(hasAmplitudeControl = false, vendor = vendor)

        play(phone)

        assertTrue(vendor.played.single().contains("\"PatternList\""))
        assertFalse(phone.isVibrating)
    }

    @Test
    fun rejectedVendorPatternStillVibrates() {
        val vendor = FakeVendorHaptics(accepts = false)
        val phone = VendorHapticsPhone(hasAmplitudeControl = false, vendor = vendor)

        play(phone)

        assertEquals(1, vendor.played.size)
        assertTrue(phone.isVibrating)
    }

    @Test
    fun phoneWithAmplitudeControlNeverReachesTheVendorEngine() {
        val vendor = FakeVendorHaptics()
        val phone = VendorHapticsPhone(hasAmplitudeControl = true, vendor = vendor)

        play(phone)

        assertTrue(vendor.played.isEmpty())
        assertEquals(0, phone.probeCount)
        assertTrue(phone.isVibrating)
    }

    @Test
    fun stoppingTheComposerStopsTheVendorEngine() {
        val vendor = FakeVendorHaptics()
        val phone = VendorHapticsPhone(hasAmplitudeControl = false, vendor = vendor)

        play(phone).stop()

        assertEquals(1, vendor.stopCount)
    }
}
