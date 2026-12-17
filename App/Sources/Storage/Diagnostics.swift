import Foundation
import UIKit

/// App-wide diagnostics log (Documents/diagnostics.log): setup failures, device capabilities,
/// anything that happens outside a capture's own log.txt. Viewable in Settings and over Wi-Fi
/// at /api/diag. Trimmed to the last ~1 MB on launch.
enum Diagnostics {
    private static let q = DispatchQueue(label: "strata.diag", qos: .utility)
    static let url: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("diagnostics.log")
    }()
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Like `log`, but written before returning: survives a crash right after it (setup breadcrumbs).
    static func logNow(_ msg: String) {
        let line = stamp.string(from: Date()) + " " + msg + "\n"
        q.sync {
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(Data(line.utf8))
                try? fh.synchronize()
                try? fh.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    static func log(_ msg: String) {
        let line = stamp.string(from: Date()) + " " + msg + "\n"
        q.async {
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                fh.write(Data(line.utf8))
                try? fh.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
        #if DEBUG
        print(line, terminator: "")
        #endif
    }

    /// Call once at launch: trims the file and records the build and device.
    static func launch() {
        q.async {
            if let d = try? Data(contentsOf: url), d.count > 1_000_000 { try? d.suffix(500_000).write(to: url) }
        }
        var s = utsname()
        uname(&s)
        let machine = withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        log("launch: Scand 3D \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")) on \(machine) iOS \(UIDevice.current.systemVersion)")
    }

    static func text() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "(empty)" }
}
