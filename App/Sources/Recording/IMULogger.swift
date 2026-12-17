import CoreMotion
import Foundation
import StrataCore

/// Raw + fused inertial data at the highest rate CoreMotion gives (asks for 200 Hz; the system
/// clamps to what the hardware supports). Written to imu.bin (StrataCore.IMURecord) in every mode,
/// so the PC can do IMU-aided bundle adjustment or rolling-shutter / blur modelling later.
/// CoreMotion timestamps share the camera clock (seconds since boot).
final class IMULogger {
    private let mm = CMMotionManager()
    private let opq: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private var file: AppendFile?
    private var buffer = Data()
    private let lock = NSLock()
    private(set) var counts = [Int](repeating: 0, count: 5)
    private var started = Date()
    /// Latest fused sample (for per-photo gravity/attitude in Pro mode).
    private(set) var latest: CMDeviceMotion?

    func start(url: URL) {
        file = AppendFile(url, label: "imu")
        buffer.removeAll(keepingCapacity: true)
        counts = [Int](repeating: 0, count: 5)
        started = Date()
        let dt = 1.0 / 200
        if mm.isAccelerometerAvailable {
            mm.accelerometerUpdateInterval = dt
            mm.startAccelerometerUpdates(to: opq) { [weak self] d, _ in
                guard let d else { return }
                self?.add(.accel, d.timestamp, [Float(d.acceleration.x), Float(d.acceleration.y), Float(d.acceleration.z)])
            }
        }
        if mm.isGyroAvailable {
            mm.gyroUpdateInterval = dt
            mm.startGyroUpdates(to: opq) { [weak self] d, _ in
                guard let d else { return }
                self?.add(.gyro, d.timestamp, [Float(d.rotationRate.x), Float(d.rotationRate.y), Float(d.rotationRate.z)])
            }
        }
        if mm.isMagnetometerAvailable {
            mm.magnetometerUpdateInterval = 1.0 / 50
            mm.startMagnetometerUpdates(to: opq) { [weak self] d, _ in
                guard let d else { return }
                self?.add(.magnetometer, d.timestamp, [Float(d.magneticField.x), Float(d.magneticField.y), Float(d.magneticField.z)])
            }
        }
        if mm.isDeviceMotionAvailable {
            mm.deviceMotionUpdateInterval = dt
            mm.startDeviceMotionUpdates(using: .xArbitraryCorrectedZVertical, to: opq) { [weak self] m, _ in
                guard let self, let m else { return }
                self.latest = m
                let q = m.attitude.quaternion
                self.add(.deviceMotion, m.timestamp, [
                    Float(q.x), Float(q.y), Float(q.z), Float(q.w),
                    Float(m.gravity.x), Float(m.gravity.y), Float(m.gravity.z),
                    Float(m.userAcceleration.x), Float(m.userAcceleration.y), Float(m.userAcceleration.z),
                    Float(m.rotationRate.x), Float(m.rotationRate.y), Float(m.rotationRate.z),
                ])
            }
        }
    }

    /// Called on the motion queue only; batches ~0.25 s of records per file write.
    private func add(_ kind: IMURecord.Kind, _ t: Double, _ v: [Float]) {
        buffer.append(IMURecord.encode(kind: kind, t: t, values: v))
        counts[Int(kind.rawValue)] += 1
        if buffer.count >= 64 * 128 {
            file?.append(buffer)
            buffer.removeAll(keepingCapacity: true)
        }
    }

    /// Stops sensors, flushes and closes. Returns a one-line rate summary for log.txt.
    @discardableResult
    func stop() -> String {
        mm.stopAccelerometerUpdates()
        mm.stopGyroUpdates()
        mm.stopMagnetometerUpdates()
        mm.stopDeviceMotionUpdates()
        opq.waitUntilAllOperationsAreFinished()
        if !buffer.isEmpty { file?.append(buffer); buffer.removeAll() }
        file?.close()
        file = nil
        let s = max(0.001, Date().timeIntervalSince(started))
        return String(format: "imu: accel %.0f Hz, gyro %.0f Hz, motion %.0f Hz, mag %.0f Hz",
                      Double(counts[1]) / s, Double(counts[2]) / s, Double(counts[3]) / s, Double(counts[4]) / s)
    }
}
