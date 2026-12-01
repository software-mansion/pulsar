package com.swmansion.pulsar.haptics

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

class FakeDynamicEffect private constructor(val json: String) {
    companion object {
        var rejectsJson = false

        @JvmStatic
        fun create(json: String): FakeDynamicEffect? = if (rejectsJson) null else FakeDynamicEffect(json)
    }
}

class FakeHapticPlayer(val effect: FakeDynamicEffect) {
    fun start(loop: Int) {
        if (failsToStart) throw IllegalStateException("engine busy")
        started += this to loop
    }

    fun stop() {
        stopped += this
    }

    companion object {
        var available = true
        var failsToStart = false
        val started = mutableListOf<Pair<FakeHapticPlayer, Int>>()
        val stopped = mutableListOf<FakeHapticPlayer>()

        @JvmStatic
        fun isAvailable(): Boolean = available
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RobolectricVendorHapticsPlayerTest {

    @Before
    fun resetFakes() {
        FakeDynamicEffect.rejectsJson = false
        FakeHapticPlayer.available = true
        FakeHapticPlayer.failsToStart = false
        FakeHapticPlayer.started.clear()
        FakeHapticPlayer.stopped.clear()
    }

    private fun player() = VendorHapticsPlayer.createIfAvailable(
        FakeDynamicEffect::class.java.name,
        FakeHapticPlayer::class.java.name,
    )

    @Test
    fun phonesWithoutTheEngineClassesHaveNoPlayer() {
        assertNull(VendorHapticsPlayer.createIfAvailable())
        assertNull(VendorHapticsPlayer.createIfAvailable("missing.DynamicEffect", "missing.HapticPlayer"))
    }

    @Test
    fun engineReportingUnavailableHasNoPlayer() {
        FakeHapticPlayer.available = false
        assertNull(player())
    }

    @Test
    fun playStartsTheJsonPatternOnce() {
        val player = player()!!

        assertTrue(player.play("{\"a\":1}"))

        val (started, loop) = FakeHapticPlayer.started.single()
        assertEquals("{\"a\":1}", started.effect.json)
        assertEquals(1, loop)
    }

    @Test
    fun playStopsThePreviousPattern() {
        val player = player()!!
        player.play("first")
        val first = FakeHapticPlayer.started.single().first

        player.play("second")

        assertSame(first, FakeHapticPlayer.stopped.single())
        assertEquals(2, FakeHapticPlayer.started.size)
    }

    @Test
    fun rejectedJsonReportsFailure() {
        FakeDynamicEffect.rejectsJson = true
        assertFalse(player()!!.play("{}"))
        assertTrue(FakeHapticPlayer.started.isEmpty())
    }

    @Test
    fun failedStartReportsFailureAndLeavesNothingToStop() {
        FakeHapticPlayer.failsToStart = true
        val player = player()!!

        assertFalse(player.play("{}"))
        player.stop()

        assertTrue(FakeHapticPlayer.stopped.isEmpty())
    }

    @Test
    fun stopStopsTheCurrentPatternOnlyOnce() {
        val player = player()!!
        player.play("{}")

        player.stop()
        player.stop()

        assertNotNull(FakeHapticPlayer.stopped.singleOrNull())
    }
}
