import Foundation
import SwiftUI

enum StreamFormat: String, CaseIterable, Codable, Identifiable {
    case uhd4k30 = "4K · 30 fps"
    case hd1440p60 = "1440p · 60 fps"
    case hiResStills = "Hi-res stills format"
    var id: String { rawValue }
    var help: String {
        switch self {
        case .uhd4k30: return "3840×2160 stream. Most detail per frame; needs a 2022+ device."
        case .hd1440p60: return "1920×1440 at 60 fps. Twice the frames and the best motion tolerance."
        case .hiResStills: return "ARKit's format for full-sensor stills; the stream runs at its native rate."
        }
    }
}

enum VideoQuality: String, CaseIterable, Codable, Identifiable {
    case standard = "Standard", high = "High", max = "Max"
    var id: String { rawValue }
    /// HEVC bits per pixel per frame (4K30: 0.6 ≈ 150 Mbit/s)
    var bitsPerPixel: Double { switch self { case .standard: return 0.2; case .high: return 0.4; case .max: return 0.6 } }
}

enum StillFormat: String, CaseIterable, Codable, Identifiable {
    case jpeg = "JPEG", heic = "HEIC"
    var id: String { rawValue }
    var ext: String { self == .jpeg ? "jpg" : "heic" }
}

enum ProPhotoFormat: String, CaseIterable, Codable, Identifiable {
    case jpeg = "JPEG", heic = "HEIC", proRAW = "ProRAW", rawPlusHEIC = "ProRAW + HEIC"
    var id: String { rawValue }
}

/// Every user-facing toggle. Persisted as JSON in UserDefaults and copied into capture.json.
struct CaptureSettings: Codable, Equatable {
    // AR mode
    var streamFormat: StreamFormat = .uhd4k30
    var videoQuality: VideoQuality = .high
    var recordDepth = true
    var recordSmoothedDepth = false
    var recordFeatures = true
    var recordIMU = true
    var autoStills = true
    var stillStrideCm = 15.0
    var stillStrideDeg = 10.0
    var stillFormat: StillFormat = .jpeg
    var lockExposure = true
    var lockWhiteBalance = true
    var lockFocus = false
    var sceneMesh = true
    var roomPlan = false
    var roomPlanRestoreDepth = true
    var saveWorldMap = true
    var coverageOverlay = true
    var speedWarnings = true
    var haptics = true
    // Pro mode
    var proPhotoFormat: ProPhotoFormat = .heic
    var proMaxResolution = true
    var proLiDARDepth = true
    var proIntervalShooting = false
    var proIntervalDeg = 8.0
    var proIntervalSeconds = 1.5
    // Rig mode
    var rigRecordDepth = true

    static let key = "captureSettings.v1"

    static func load() -> CaptureSettings {
        guard let d = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(CaptureSettings.self, from: d) else { return CaptureSettings() }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: CaptureSettings.key) }
    }

    var asJSONObject: Any {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) ?? [:]
    }
}

final class SettingsStore: ObservableObject {
    @Published var s: CaptureSettings = .load() {
        didSet { if s != oldValue { s.save() } }
    }
}
