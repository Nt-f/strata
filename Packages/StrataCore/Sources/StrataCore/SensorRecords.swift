import Foundation

/// imu.bin: fixed 64-byte records, little-endian (docs/FORMAT.md).
///   u8 kind, u8[3] pad, f64 t, f32[13] values (unused = 0)
///   kind 1 raw accelerometer   (g)          values[0..2]
///   kind 2 raw gyroscope       (rad/s)      values[0..2]
///   kind 3 device motion       quaternion xyzw [0..3], gravity [4..6] (g), user acceleration [7..9] (g),
///                              rotation rate [10..12] (rad/s, bias-corrected)
///   kind 4 magnetometer        (µT)         values[0..2]
public enum IMURecord {
    public static let size = 64
    public enum Kind: UInt8 { case accel = 1, gyro = 2, deviceMotion = 3, magnetometer = 4 }

    public static func encode(kind: Kind, t: Double, values: [Float]) -> Data {
        precondition(values.count <= 13)
        var d = Data(capacity: size)
        d.append(kind.rawValue)
        d.append(contentsOf: [0, 0, 0])
        d.appendLE(t.bitPattern)
        for k in 0..<13 { d.appendLE((k < values.count ? values[k] : 0).bitPattern) }
        return d
    }
}

/// features.bin: ARKit's raw feature points per stream frame (world coordinates, persistent IDs).
///   char[4] "FPT1", u32 frame index, f64 t, u32 n, n × u64 id, n × f32[3] xyz
/// These are ARKit's internal tracked points: 3D only (no 2D observations), but the IDs persist
/// across frames, so they are track identities.
public enum FeatureRecord {
    public static func encode(frame: UInt32, t: Double, ids: [UInt64], xyz: [Float]) -> Data {
        precondition(xyz.count == ids.count * 3)
        var d = Data(capacity: 20 + ids.count * 20)
        d.append(contentsOf: Array("FPT1".utf8))
        d.appendLE(frame)
        d.appendLE(t.bitPattern)
        d.appendLE(UInt32(ids.count))
        for id in ids { d.appendLE(id) }
        for v in xyz { d.appendLE(v.bitPattern) }
        return d
    }
}
