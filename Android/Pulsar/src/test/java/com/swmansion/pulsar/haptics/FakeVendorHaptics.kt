package com.swmansion.pulsar.haptics

import android.Manifest
import android.app.Application
import android.os.Vibrator
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf

internal class FakeVendorHaptics(var accepts: Boolean = true) : VendorHaptics {
    val played = mutableListOf<String>()
    var stopCount = 0

    override fun play(patternJson: String): Boolean {
        played += patternJson
        return accepts
    }

    override fun stop() {
        stopCount++
    }
}

internal class VendorHapticsPhone(hasAmplitudeControl: Boolean, private val vendor: FakeVendorHaptics?) {
    var probeCount = 0
        private set

    private val app: Application = RuntimeEnvironment.getApplication()
    val vibrator: Vibrator = app.getSystemService(Vibrator::class.java)

    init {
        shadowOf(app).grantPermissions(Manifest.permission.VIBRATE)
        shadowOf(vibrator).setHasVibrator(true)
        shadowOf(vibrator).setHasAmplitudeControl(hasAmplitudeControl)
    }

    val engine = HapticEngineWrapper(app) {
        probeCount++
        vendor
    }

    val isVibrating: Boolean get() = shadowOf(vibrator).isVibrating
}
