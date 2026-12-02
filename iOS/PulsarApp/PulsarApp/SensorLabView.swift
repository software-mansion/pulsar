import SwiftUI
import Pulsar

/// Scripted runs with known ground truth, for calibrating `tools/haptics-verify` against the
/// sensor capture (launch with `-PulsarSensorCapture YES`).
struct SensorLabView: View {
    @State private var pulsar = Pulsar()
    @State private var status = "Idle"
    @State private var running = false

    private let presets: [(String, Double)] = [
        ("Feather", 0.18), ("Dewdrop", 0.21), ("Afterglow", 0.15), ("Glitch", 0.22),
        ("Buzz", 0.35), ("Anvil", 0.5), ("Aftershock", 0.5), ("Crescendo", 0.6),
        ("CoinDrop", 0.68), ("Rain", 0.95), ("Heartbeat", 1.0), ("Explosion", 1.0),
        ("Hammer", 1.05), ("Alarm", 1.13), ("Drone", 1.78), ("Spin", 1.81), ("Breath", 3.2)
    ]
    private let truncated: [(String, Double)] = [
        ("Drone", 1.78), ("Breath", 3.2), ("Hammer", 1.05), ("Spin", 1.81)
    ]
    private let interrupted: [(String, Double)] = [
        ("Hammer", 1.05), ("Alarm", 1.13), ("Spin", 1.81), ("Heartbeat", 1.0)
    ]

    var body: some View {
        VStack(spacing: 16) {
            Text("Sensor Lab").font(.largeTitle).fontWeight(.bold)
            Text(SensorCapture.isEnabled ? "Capture ON" : "Capture OFF (launch with -PulsarSensorCapture YES)")
                .font(.subheadline)
                .foregroundColor(SensorCapture.isEnabled ? .green : .red)
            Text(status).font(.body.monospaced()).accessibilityIdentifier("sensor-lab-status")
            Button("Run calibration") { run(calibration) }
                .buttonStyle(.borderedProminent).disabled(running)
            Button("Run amplitude sweep") { run(sweep) }
                .buttonStyle(.borderedProminent).disabled(running)
            Button("Run soft sweep") { run(softSweep) }
                .buttonStyle(.borderedProminent).disabled(running)
            Spacer()
        }
        .padding()
    }

    private func run(_ script: @escaping @MainActor () async -> Void) {
        running = true
        Task { @MainActor in
            await script()
            SensorCapture.note("done")
            status = "Done"
            running = false
        }
    }

    @MainActor private func calibration() async {
        let library = pulsar.getPresets()
        status = "Warm-up"
        SensorCapture.note("warmup Feather")
        library.getByName("Feather")?.play()
        await pause(2.5)

        for (name, duration) in presets {
            status = "Play \(name)"
            SensorCapture.note("expect \(name)")
            library.getByName(name)?.play()
            await pause(duration + 2.0)
        }
        for (name, duration) in truncated {
            status = "Truncate \(name)"
            SensorCapture.note("truncate \(name) 0.4")
            let preset = library.getByName(name) as? Player
            preset?.play()
            await pause(duration * 0.4)
            preset?.stop()
            await pause(2.5)
        }
        for (name, duration) in interrupted {
            status = "Interrupt \(name)"
            SensorCapture.note("interrupt \(name) 0.5")
            library.getByName(name)?.play()
            await pause(duration * 0.5)
            pulsar.stopHaptics()
            await pause(0.5)
            pulsar.enableHaptics(state: false)
            pulsar.enableHaptics(state: true)
            await pause(2.0)
        }
        for index in 1...4 {
            status = "Silent control \(index)"
            SensorCapture.note("control-silent")
            await pause(2.0)
        }
    }

    @MainActor private func sweep() async {
        let composer = pulsar.getRealtimeComposer()
        for sharpness in [0.0, 0.5, 1.0] as [Float] {
            status = "Sweep sharpness \(sharpness)"
            SensorCapture.note("sweep sharpness \(sharpness)")
            for step in 1...10 {
                composer.set(amplitude: Float(step) / 10, frequency: sharpness)
                await pause(0.4)
                composer.set(amplitude: 0, frequency: sharpness)
                await pause(0.6)
            }
            composer.stop()
            await pause(2.0)
        }
        for sharpness in [0.0, 0.5, 1.0] as [Float] {
            status = "Transients sharpness \(sharpness)"
            SensorCapture.note("transients sharpness \(sharpness)")
            for step in 1...10 {
                composer.playDiscrete(amplitude: Float(step) / 10, frequency: sharpness)
                await pause(0.6)
            }
            await pause(1.5)
        }
    }

    private enum SoftTrial {
        case continuous(amplitude: Float, sharpness: Float)
        case tap(amplitude: Float, sharpness: Float)
        case preset(name: String, duration: Double)
        case silent
    }

    /// Soft haptics near and below the detection floor, in a shuffled order with silent controls,
    /// to measure how often each is detected against how often silence is.
    @MainActor private func softSweep() async {
        var trials: [SoftTrial] = []
        for _ in 0..<3 {
            trials += softRepetition()
        }
        trials += Array(repeating: .silent, count: 30)
        var generator = SeededGenerator(seed: 319)
        trials.shuffle(using: &generator)
        await play(trials)
    }

    private func softRepetition() -> [SoftTrial] {
        let sharpnesses: [Float] = [0, 0.5, 1]
        let continuous = [0.05, 0.1, 0.15, 0.2, 0.3].flatMap { amplitude in
            sharpnesses.map { SoftTrial.continuous(amplitude: Float(amplitude), sharpness: $0) }
        }
        let taps = [0.1, 0.2, 0.3, 0.4, 0.5].flatMap { amplitude in
            sharpnesses.map { SoftTrial.tap(amplitude: Float(amplitude), sharpness: $0) }
        }
        let presets = [("Rain", 0.95), ("Breath", 3.2), ("Drone", 1.78), ("Feather", 0.18)].map {
            SoftTrial.preset(name: $0.0, duration: $0.1)
        }
        return continuous + taps + presets
    }

    @MainActor private func play(_ trials: [SoftTrial]) async {
        let composer = pulsar.getRealtimeComposer()
        let library = pulsar.getPresets()
        status = "Warm-up"
        composer.playDiscrete(amplitude: 1, frequency: 0.5)
        await pause(2.0)
        for (index, trial) in trials.enumerated() {
            status = "Soft \(index + 1)/\(trials.count)"
            switch trial {
            case let .continuous(amplitude, sharpness):
                SensorCapture.note("soft continuous \(amplitude) \(sharpness)")
                composer.set(amplitude: amplitude, frequency: sharpness)
                await pause(1.0)
                composer.stop()
                await pause(1.5)
            case let .tap(amplitude, sharpness):
                SensorCapture.note("soft tap \(amplitude) \(sharpness)")
                composer.playDiscrete(amplitude: amplitude, frequency: sharpness)
                await pause(1.5)
            case let .preset(name, duration):
                SensorCapture.note("soft preset \(name)")
                library.getByName(name)?.play()
                await pause(duration + 1.5)
            case .silent:
                SensorCapture.note("soft silent")
                await pause(1.5)
            }
        }
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
