import Foundation
import SwiftUI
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

/// One text file with everything needed to look into a problem: build and device, free space, running
/// jobs, the app log and the logs of the most recent captures (or of one capture). Shared from
/// Settings, a capture's page and failure screens.
enum DiagnosticsReport {
    static func make(focus: URL? = nil) -> URL {
        var out = "Scand 3D diagnostics\n"
        let info = Bundle.main.infoDictionary
        var s = utsname()
        uname(&s)
        let machine = withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        out += "app: \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))\n"
        out += "device: \(machine), iOS \(UIDevice.current.systemVersion)\n"
        out += "time: \(ISO8601DateFormatter().string(from: Date()))\n"
        if let free = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            out += String(format: "free space: %.1f GB\n", Double(free) / 1e9)
        }
        out += "thermal: \(ProcessInfo.processInfo.thermalState.rawValue)\n"

        var logs: [URL] = []
        if let focus { logs = [focus] } else { logs = recentCaptures(limit: 3) }
        for f in logs {
            out += "\n===== capture \(f.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) =====\n"
            for name in ["capture.json", "object.json", "material.json", "ondevice/material/preview.json",
                         "object/model_oc.json", "object/oc_capture.json", "room/source.txt"] {
                if let t = try? String(contentsOf: f.appendingPathComponent(name), encoding: .utf8) {
                    out += "--- \(name)\n" + String(t.prefix(6000)) + "\n"
                }
            }
            if let t = try? String(contentsOf: f.appendingPathComponent("log.txt"), encoding: .utf8) {
                out += "--- log.txt (end)\n" + String(t.suffix(20000)) + "\n"
            }
        }
        out += "\n===== app log (end) =====\n" + String(Diagnostics.text().suffix(200_000))
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Scand3D-diagnostics-\(stamp).txt")
        try? out.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The newest capture folders (quick captures and project assets), by capture.json date.
    static func recentCaptures(limit: Int) -> [URL] {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var found: [(URL, Date)] = []
        func scan(_ d: URL, depth: Int) {
            guard depth >= 0, let items = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
            for u in items where u.hasDirectoryPath {
                let c = u.appendingPathComponent("capture.json")
                if let a = try? fm.attributesOfItem(atPath: c.path), let m = a[.modificationDate] as? Date {
                    found.append((u, m))
                } else {
                    scan(u, depth: depth - 1)
                }
            }
        }
        scan(docs, depth: 4)
        return found.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }
}

/// "Send diagnostics": builds the report and opens the share sheet (Mail, Messages, AirDrop, Files…).
struct SendDiagnosticsButton: View {
    var focus: URL? = nil
    var title = "Send diagnostics"
    @State private var url: URL?
    @State private var building = false
    var body: some View {
        Button {
            building = true
            let f = focus
            DispatchQueue.global(qos: .userInitiated).async {
                let u = DiagnosticsReport.make(focus: f)
                DispatchQueue.main.async { building = false; url = u }
            }
        } label: {
            if building { HStack { ProgressView(); Text("Collecting…") } } else { Label(title, systemImage: "paperplane") }
        }
        .disabled(building)
        .sheet(item: Binding(get: { url.map(ShareItem.init) }, set: { url = $0?.url })) { s in
            ActivityView(items: [s.url])
        }
    }
}
