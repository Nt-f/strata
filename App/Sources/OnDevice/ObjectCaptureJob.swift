import Foundation
import RealityKit

/// Apple Object Capture (photogrammetry) on the phone: the object asset's stills → a textured USDZ.
/// Reduced detail on iOS; LiDAR depth embedded in the HEIC stills gives it metric scale.
enum ObjectCaptureJob {
    static var isSupported: Bool { PhotogrammetrySession.isSupported }

    /// Output: <asset>/object/model_oc.usdz (+ object/model_oc.json with the run summary).
    static func output(_ folder: URL) -> URL { folder.appendingPathComponent("object/model_oc.usdz") }

    @MainActor static func start(folder: URL, name: String) {
        Jobs.shared.run(folder, kind: "objectcapture", title: "Detailed model: \(name)") { report in
            try await run(folder: folder, report: report)
        }
    }

    static func run(folder: URL, report: @escaping @Sendable (Double, String) -> Void) async throws -> String {
        guard isSupported else { throw JobError("Object Capture isn't supported on this device") }
        let fm = FileManager.default
        func list(_ d: URL) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: d.path)) ?? [])
                .filter { ["heic", "jpg", "jpeg", "png"].contains(($0 as NSString).pathExtension.lowercased()) }.sorted()
        }
        // the guided detailed scan's photos win; else the AR take's stills
        let guided = folder.appendingPathComponent("object/oc_images")
        let useGuided = list(guided).count >= 10
        let stills = useGuided ? guided : folder.appendingPathComponent("stills")
        let all = list(stills)
        // reconstruction time grows with the photo count; the AR take saves one every few cm (often
        // several hundred), far more than a small object needs. Keep an even spread of at most 100.
        // (The guided scan's own set is kept whole: Apple picked those, and its checkpoint expects them.)
        let cap = 100
        let images = useGuided || all.count <= cap ? all : (0..<cap).map { all[$0 * all.count / cap] }
        guard images.count >= 10 else { throw JobError("Needs at least 10 photos (this scan has \(images.count)); use Detailed scan on the object's page") }
        // the session reads every file in its input folder: give it the images only (hard links, no copies)
        let input = fm.temporaryDirectory.appendingPathComponent("oc-\(UUID().uuidString)")
        try fm.createDirectory(at: input, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: input) }
        for f in images {
            let src = stills.appendingPathComponent(f), dst = input.appendingPathComponent(f)
            if (try? fm.linkItem(at: src, to: dst)) == nil { try fm.copyItem(at: src, to: dst) }
        }
        let out = output(folder)
        try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: out)

        var cfg = PhotogrammetrySession.Configuration()
        cfg.sampleOrdering = .sequential
        cfg.featureSensitivity = .normal
        let ckpt = folder.appendingPathComponent("object/oc_checkpoint")
        if useGuided, fm.fileExists(atPath: ckpt.path) { cfg.checkpointDirectory = ckpt }
        let session = try PhotogrammetrySession(input: input, configuration: cfg)
        try session.process(requests: [.modelFile(url: out, detail: .reduced)])
        report(0.01, "Reading \(images.count) photos…")
        var skipped = 0
        var eta: TimeInterval?
        let t0 = Date()
        var resultOK = false
        var errorText: String?
        try await withTaskCancellationHandler {
            for try await o in session.outputs {
                switch o {
                case .requestProgress(_, let f):
                    var s = String(format: "Reconstructing… %.0f%%", f * 100)
                    if let eta, eta > 0 { s += eta < 90 ? " · under 2 min left" : " · about \(Int((eta / 60).rounded())) min left" }
                    report(f, s)
                case .requestProgressInfo(_, let info):
                    eta = info.estimatedRemainingTime
                case .skippedSample, .invalidSample: skipped += 1
                case .requestComplete: resultOK = true
                case .requestError(_, let e): errorText = e.localizedDescription
                case .processingCancelled: throw CancellationError()
                case .processingComplete: break
                default: break
                }
                if case .processingComplete = o { break }
            }
        } onCancel: {
            session.cancel()
        }
        if let errorText { throw JobError("Object Capture failed: \(errorText)") }
        guard resultOK, fm.fileExists(atPath: out.path) else { throw JobError("Object Capture produced no model") }
        Diagnostics.log(String(format: "object capture: %d of %d photos, %.0f s", images.count, all.count, Date().timeIntervalSince(t0)))
        let summary: [String: Any] = ["images": images.count, "images_available": all.count,
                                      "seconds": Int(Date().timeIntervalSince(t0)), "source": useGuided ? "object/oc_images (guided)" : "stills", "skipped": skipped, "detail": "reduced",
                                      "file": "object/model_oc.usdz", "created": ISO8601DateFormatter().string(from: Date()),
                                      "frame": "Object Capture's own frame (metric when stills carry LiDAR depth); not the project frame"]
        if let d = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: folder.appendingPathComponent("object/model_oc.json"))
        }
        return "Model ready (\(images.count - skipped) photos used)"
    }
}
