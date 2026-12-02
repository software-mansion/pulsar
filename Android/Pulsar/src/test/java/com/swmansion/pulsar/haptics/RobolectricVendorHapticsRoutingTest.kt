package com.swmansion.pulsar.haptics

import android.os.VibrationEffect
import com.swmansion.pulsar.types.CompatibilityMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RobolectricVendorHapticsRoutingTest {

    private val effect = VibrationEffect.createOneShot(100, VibrationEffect.DEFAULT_AMPLITUDE)

    private fun limitedPhone(vendor: FakeVendorHaptics? = FakeVendorHaptics()) =
        VendorHapticsPhone(hasAmplitudeControl = false, vendor = vendor)

    @Test
    fun limitedPhoneWithVendorEngineUsesIt() {
        assertTrue(limitedPhone().engine.usesVendorHaptics())
    }

    @Test
    fun limitedPhoneWithoutVendorEngineKeepsStandardPath() {
        assertFalse(limitedPhone(vendor = null).engine.usesVendorHaptics())
    }

    @Test
    fun phoneWithAmplitudeControlKeepsStandardPathWithoutProbingTheOs() {
        val phone = VendorHapticsPhone(hasAmplitudeControl = true, vendor = FakeVendorHaptics())

        assertFalse(phone.engine.usesVendorHaptics())
        assertEquals(0, phone.probeCount)
    }

    @Test
    fun simulatingALowerModeTurnsVendorEngineOff() {
        val phone = limitedPhone()
        phone.engine.simulateCompatibilityMode(CompatibilityMode.LIMITED_SUPPORT)

        assertFalse(phone.engine.usesVendorHaptics())
    }

    @Test
    fun acceptedVendorPatternSkipsTheVibrator() {
        val vendor = FakeVendorHaptics(accepts = true)
        val phone = limitedPhone(vendor)

        phone.engine.playPattern("{}", effect)

        assertEquals(listOf("{}"), vendor.played)
        assertFalse(phone.isVibrating)
    }

    @Test
    fun rejectedVendorPatternFallsBackToTheVibrator() {
        val vendor = FakeVendorHaptics(accepts = false)
        val phone = limitedPhone(vendor)

        phone.engine.playPattern("{}", effect)

        assertEquals(1, vendor.played.size)
        assertTrue(phone.isVibrating)
    }

    @Test
    fun missingVendorPatternGoesStraightToTheVibrator() {
        val vendor = FakeVendorHaptics()
        val phone = limitedPhone(vendor)

        phone.engine.playPattern(null, effect)

        assertTrue(vendor.played.isEmpty())
        assertTrue(phone.isVibrating)
    }

    @Test
    fun disabledHapticsPlayNothing() {
        val vendor = FakeVendorHaptics(accepts = false)
        val phone = limitedPhone(vendor)
        phone.engine.enableHaptics(false)

        phone.engine.playPattern("{}", effect)

        assertTrue(vendor.played.isEmpty())
        assertFalse(phone.isVibrating)
    }

    @Test
    fun stopStopsTheVendorEngineOnceItExists() {
        val vendor = FakeVendorHaptics()
        val phone = limitedPhone(vendor)
        phone.engine.playPattern("{}", effect)

        phone.engine.stop()

        assertEquals(1, vendor.stopCount)
    }

    @Test
    fun stopKeepsStoppingVendorPlaybackAfterSimulatingALowerMode() {
        val vendor = FakeVendorHaptics()
        val phone = limitedPhone(vendor)
        phone.engine.playPattern("{}", effect)
        phone.engine.simulateCompatibilityMode(CompatibilityMode.LIMITED_SUPPORT)

        phone.engine.stop()

        assertEquals(1, vendor.stopCount)
    }

    @Test
    fun stopDoesNotProbeTheOsWhenVendorEngineWasNeverNeeded() {
        val phone = VendorHapticsPhone(hasAmplitudeControl = true, vendor = FakeVendorHaptics())

        phone.engine.stop()

        assertEquals(0, phone.probeCount)
    }
}
