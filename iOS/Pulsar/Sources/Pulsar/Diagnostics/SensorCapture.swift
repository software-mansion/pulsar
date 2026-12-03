import CoreMotion
import Foundation
import UIKit

public final class SensorCapture: @unchecked Sendable {
  public static let launchArgument = "PulsarSensorCapture"

  static let shared: SensorCapture? = UserDefaults.standard.bool(forKey: launchArgument) ? SensorCapture() : nil

  public static var fileURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("PulsarSensorCapture/session.log")
  }

  private static let maxFileBytes = 64 * 1024 * 1024
  private static let flushInterval: DispatchTimeInterval = .milliseconds(250)
  private static let fasterThanAnyHardware: TimeInterval = 0.001

  private let queue = DispatchQueue(label: "com.swmansion.pulsar.sensor-capture", qos: .utility)
  private let motion = CMMotionManager()
  private var file: FileHandle?
  private var pending = Data()
  private var written = 0
  private var flushTimer: DispatchSourceTimer?

  private init() {
    queue.async { self.openFileAndStartSensors() }
  }

  public static var isEnabled: Bool { shared != nil }

  static func startIfEnabled() {
    _ = shared
  }

  public static func note(_ text: String) {
    shared?.mark("note", ["text": text])
  }

  func mark(_ type: String, _ fields: [String: Any] = [:]) {
    var event = fields
    event["t"] = ProcessInfo.processInfo.systemUptime
    event["type"] = type
    guard let json = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
    queue.async {
      self.append(Data("E ".utf8) + json + Data([0x0A]))
      self.flush()
    }
  }

  static func encode(_ pattern: PatternData) -> [String: Any] {
    [
      "amplitude": pattern.continuousPattern.amplitude.map { [$0.time, Double($0.value)] },
      "frequency": pattern.continuousPattern.frequency.map { [$0.time, Double($0.value)] },
      "discrete": pattern.discretePattern.map { [$0.time, Double($0.amplitude), Double($0.frequency)] }
    ]
  }

  private func openFileAndStartSensors() {
    let url = SensorCapture.fileURL
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: nil)
    file = try? FileHandle(forWritingTo: url)

    writeHeader()
    startSensors()

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + SensorCapture.flushInterval, repeating: SensorCapture.flushInterval)
    timer.setEventHandler { [weak self] in self?.flush() }
    timer.resume()
    flushTimer = timer
  }

  private func writeHeader() {
    var systemInfo = utsname()
    uname(&systemInfo)
    let model = withUnsafeBytes(of: systemInfo.machine) { bytes in
      String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) ?? ""
    }
    let header: [String: Any] = [
      "version": 1,
      "model": model,
      "os": ProcessInfo.processInfo.operatingSystemVersionString,
      "bundle": Bundle.main.bundleIdentifier ?? "",
      "startUptime": ProcessInfo.processInfo.systemUptime,
      "startWallClock": Date().timeIntervalSince1970,
      "accelerometer": motion.isAccelerometerAvailable,
      "gyro": motion.isGyroAvailable
    ]
    let json = (try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])) ?? Data("{}".utf8)
    append(Data("H ".utf8) + json + Data([0x0A]))
  }

  private func startSensors() {
    let operations = OperationQueue()
    operations.maxConcurrentOperationCount = 1
    operations.underlyingQueue = queue

    motion.accelerometerUpdateInterval = SensorCapture.fasterThanAnyHardware
    motion.gyroUpdateInterval = SensorCapture.fasterThanAnyHardware

    if motion.isAccelerometerAvailable {
      motion.startAccelerometerUpdates(to: operations) { [weak self] data, _ in
        guard let self, let data else { return }
        self.appendSample("A", data.timestamp, data.acceleration.x, data.acceleration.y, data.acceleration.z)
      }
    }
    if motion.isGyroAvailable {
      motion.startGyroUpdates(to: operations) { [weak self] data, _ in
        guard let self, let data else { return }
        self.appendSample("G", data.timestamp, data.rotationRate.x, data.rotationRate.y, data.rotationRate.z)
      }
    }
  }

  private func appendSample(_ kind: String, _ time: TimeInterval, _ xAxis: Double, _ yAxis: Double, _ zAxis: Double) {
    append(Data(String(format: "%@ %.6f %.6f %.6f %.6f\n", kind, time, xAxis, yAxis, zAxis).utf8))
  }

  private func append(_ data: Data) {
    guard written + pending.count < SensorCapture.maxFileBytes else { return }
    pending.append(data)
  }

  private func flush() {
    guard !pending.isEmpty, let file else { return }
    file.write(pending)
    written += pending.count
    pending.removeAll(keepingCapacity: true)
  }
}
