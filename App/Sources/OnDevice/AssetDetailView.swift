import StrataCore
import SwiftUI

/// One asset: 3D look, quality report, on-device processing, files.
struct AssetDetailView: View {
    let folder: URL
    let name: String
    let kind: AssetKind
    @ObservedObject private var jobs = Jobs.shared
    @State private var source: ModelSource?
    @State private var report: QualityReport?
    @State private var quick: URL?
    @State private var info: [String] = []
    @State private var share: URL?
    @State private var detailed = false

    var body: some View {
        List {
            let sources = ModelSource.available(folder)
            if !sources.isEmpty {
                Section {
                    if sources.count > 1 {
                        Picker("Show", selection: Binding(get: { source ?? sources[0] }, set: { source = $0 })) {
                            ForEach(sources) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    let s = source ?? sources[0]
                    ModelSceneView(url: s.url(folder))
                        .frame(height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                    if s.url(folder).pathExtension == "usdz" {
                        Button { quick = s.url(folder) } label: { Label("View in AR / Quick Look", systemImage: "arkit") }
                    }
                } header: { Text("3D") }
            }
            if let r = report {
                Section("Take quality") { QualityCard(report: r) }
            }
            Section("Process on this phone") {
                if kind == .object {
                    Button { detailed = true } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Detailed scan (guided)", systemImage: "camera.viewfinder").font(.headline)
                            Text("Apple Object Capture: walk around the object while the phone takes photos, then a detailed textured model is built here. The LiDAR mesh alone is too coarse for fine detail.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!DetailedScanModel.isSupported)
                    Button {
                        ObjectCaptureJob.start(folder: folder, name: name)
                    } label: {
                        Label(FileManager.default.fileExists(atPath: ObjectCaptureJob.output(folder).path) ? "Rebuild detailed model (Object Capture)" : "Build detailed model (Object Capture)",
                              systemImage: "cube.transparent")
                    }
                    .disabled(!ObjectCaptureJob.isSupported)
                    JobRow(folder: folder, kind: "objectcapture")
                }
                if kind == .material {
                    Button { MaterialPreviewJob.start(folder: folder, name: name) } label: {
                        Label("Quick material preview", systemImage: "square.grid.3x3.fill")
                    }
                    JobRow(folder: folder, kind: "materialpreview")
                    MaterialPreviewImages(folder: folder)
                }
                if kind == .room || kind == .object {
                    Button { SplatPreviewJob.start(folder: folder, name: name) } label: {
                        Label("Gaussian splat preview (experimental)", systemImage: "sparkles")
                    }
                    JobRow(folder: folder, kind: "splat")
                    if FileManager.default.fileExists(atPath: SplatPreviewJob.output(folder).path) {
                        NavigationLink("View splat preview") { SplatViewerScreen(url: SplatPreviewJob.output(folder)) }
                    }
                }
                Text("Full-quality training and material fits still run on the PC (ingest.py).").font(.caption).foregroundStyle(.secondary)
            }
            Section("Files") {
                ForEach(info, id: \.self) { Text($0).font(.caption.monospaced()) }
                Button { share = folder } label: { Label("Share this asset folder", systemImage: "square.and.arrow.up") }
            }
        }
        .navigationTitle(name)
        .fullScreenCover(isPresented: $detailed) {
            DetailedScanScreen(folder: folder, name: name) { detailed = false }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .onChange(of: jobs.jobs) { _, _ in load() }
        .sheet(item: Binding(get: { quick.map { ShareItem(url: $0) } }, set: { quick = $0?.url })) { q in QuickLookView(url: q.url).ignoresSafeArea() }
        .sheet(item: Binding(get: { share.map { ShareItem(url: $0) } }, set: { share = $0?.url })) { s in ActivityView(items: [s.url]) }
    }

    private func load() {
        let f = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let r = QualityStore.report(for: f)
            let files = QualityStore.listing(f)
            DispatchQueue.main.async { report = r; info = files }
        }
    }
}

/// Grade + issues.
struct QualityCard: View {
    let report: QualityReport
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(report.grade)
                .font(.system(size: 40, weight: .heavy, design: .rounded))
                .foregroundStyle(color)
                .frame(width: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "%.0f s · %d frames · %.0f fps · %.1f m walked", report.duration, report.frames, report.fps, report.pathLength))
                    .font(.caption.monospacedDigit())
                Text(String(format: "tracking %.0f%% · depth %.0f%% · fast %.0f%%", report.trackingNormal * 100, report.depthFraction * 100, report.tooFastFraction * 100))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                ForEach(Array(report.issues.enumerated()), id: \.offset) { _, i in
                    Label(i.text, systemImage: i.severity == 2 ? "exclamationmark.octagon.fill" : i.severity == 1 ? "exclamationmark.triangle.fill" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(i.severity == 2 ? .red : i.severity == 1 ? .orange : .secondary)
                }
            }
        }
    }
    private var color: Color {
        switch report.grade { case "A": return .green; case "B": return .mint; case "C": return .orange; default: return .red }
    }
}

enum QualityStore {
    /// quality.json is cached next to the stream; recomputed if frames.jsonl is newer.
    static func report(for folder: URL) -> QualityReport? {
        let frames = folder.appendingPathComponent("stream/frames.jsonl")
        let cache = folder.appendingPathComponent("quality.json")
        guard let fa = try? FileManager.default.attributesOfItem(atPath: frames.path) else { return nil }
        if let ca = try? FileManager.default.attributesOfItem(atPath: cache.path),
           let cd = ca[.modificationDate] as? Date, let fd = fa[.modificationDate] as? Date, cd >= fd,
           let d = try? Data(contentsOf: cache), let r = try? JSONDecoder().decode(QualityReport.self, from: d) {
            return r
        }
        guard let d = try? Data(contentsOf: frames, options: .mappedIfSafe) else { return nil }
        let r = QualityReport.from(framesJSONL: d)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(r).write(to: cache)
        return r
    }

    static func listing(_ folder: URL) -> [String] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return [] }
        var out: [(String, Int64)] = []
        for case let u as URL in e {
            guard let s = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            out.append((String(u.path.dropFirst(folder.path.count + 1)), Int64(s)))
        }
        return out.sorted { $0.0 < $1.0 }.prefix(60).map { "\($0.0)  \(ByteCountFormatter.string(fromByteCount: $0.1, countStyle: .file))" }
    }
}
