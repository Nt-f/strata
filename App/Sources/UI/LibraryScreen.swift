import StrataCore
import SwiftUI

/// Library tab: quick captures (not in a project) and Wi-Fi transfer.
struct LibraryScreen: View {
    @ObservedObject private var store = CaptureStore.shared
    @State private var pendingDelete: CaptureItem?
    @State private var renaming: CaptureItem?
    @State private var nameText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { TransferScreen() } label: { Label("Send to PC over Wi-Fi", systemImage: "wifi") }
                    OpenSplatFileButton()
                }
                Section {
                    if store.items.isEmpty {
                        Text("Nothing here yet. Quick captures from the Projects tab land here.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(store.items) { item in
                        NavigationLink {
                            AssetScreen(folder: item.url, name: item.name, kind: kind(item),
                                        onRename: { n in store.rename(item, to: Naming.sanitize(n)) },
                                        onDelete: { store.delete(item) })
                        } label: { CaptureRow(item: item) }
                        .swipeActions {
                            Button("Delete", role: .destructive) { pendingDelete = item }
                            Button("Rename") { nameText = item.name; renaming = item }.tint(.blue)
                        }
                    }
                } header: {
                    Text("\(store.items.count) quick captures · \(ByteCountFormatter.string(fromByteCount: CaptureStore.freeBytes, countStyle: .file)) free")
                }
            }
            .navigationTitle("Library")
            .refreshable { store.refresh() }
            .onAppear { store.refresh() }
            .confirmationDialog("Delete \(pendingDelete?.name ?? "")?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let i = pendingDelete { store.delete(i) }
                    pendingDelete = nil
                }
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $nameText)
                Button("Save") {
                    if let i = renaming { store.rename(i, to: Naming.sanitize(nameText)) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
    }

    private func kind(_ item: CaptureItem) -> AssetKind? {
        let m = item.meta
        if let p = m["profile"] as? String, let k = AssetKind(rawValue: p) { return k }
        switch m["mode"] as? String {
        case "pro": return .reference
        case "rig": return .rig
        default: return nil
        }
    }
}

struct CaptureRow: View {
    let item: CaptureItem
    @State private var size: Int64 = 0
    var body: some View {
        let m = item.meta
        VStack(alignment: .leading, spacing: 2) {
            Text(item.name).font(.body.weight(.medium)).lineLimit(1)
            HStack(spacing: 8) {
                Text(modeName(m["mode"] as? String))
                if let d = m["duration_s"] as? Double { Text(timeString(d)) }
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                if m["finished"] as? Bool != true { Text("incomplete").foregroundStyle(.orange) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .task { size = await Task.detached { item.size }.value }
    }

    private func modeName(_ m: String?) -> String {
        switch m {
        case "pro": return "Pro photos"
        case "rig": return "Dual camera"
        case .some: return "Scan"
        default: return "?"
        }
    }
}

/// One capture or project asset: look at it, check it, improve it on the phone, send it on.
struct AssetScreen: View {
    let folder: URL
    let name: String
    let kind: AssetKind?
    var onRename: ((String) -> Void)? = nil
    var onDelete: (() -> Void)? = nil

    @ObservedObject private var jobs = Jobs.shared
    @Environment(\.dismiss) private var dismiss
    @State private var source: ModelSource?
    @State private var report: QualityReport?
    @State private var files: [String] = []
    @State private var log = ""
    @State private var quick: URL?
    @State private var shareURL: URL?
    @State private var packing = false
    @State private var detailed = false
    @State private var confirmDelete = false
    @State private var renaming = false
    @State private var nameText = ""
    @State private var photos: [URL] = []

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
                        .frame(height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8))
                    if s.url(folder).pathExtension == "usdz" {
                        Button { quick = s.url(folder) } label: { Label("View in your room (AR)", systemImage: "arkit") }
                    }
                }
            }
            photosSection
            if let r = report, kind != .photos, kind != .reference {
                Section("Scan quality") { QualityCard(report: r) }
            }
            if !actions.isEmpty {
                Section {
                    ForEach(actions, id: \.self) { a in actionView(a) }
                } header: {
                    Text("Improve on this phone (optional)")
                } footer: {
                    Text("Full-quality processing runs on the PC.")
                }
            }
            Section {
                Button {
                    packing = true
                    let f = folder
                    DispatchQueue.global(qos: .userInitiated).async {
                        let u = try? AssetScreen.zip(f)
                        DispatchQueue.main.async { packing = false; shareURL = u }
                    }
                } label: {
                    if packing { HStack { ProgressView(); Text("Packing ZIP…") } } else { Label("Share as ZIP", systemImage: "square.and.arrow.up") }
                }
                .disabled(packing)
            }
            Section {
                SendDiagnosticsButton(focus: folder, title: "Send diagnostics for this capture")
                DisclosureGroup("Files") {
                    ForEach(files, id: \.self) { Text($0).font(.caption.monospaced()) }
                }
                if !log.isEmpty {
                    DisclosureGroup("Recording log") {
                        Text(log).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if onDelete != nil {
                Section {
                    Button("Delete", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if onRename != nil {
                Button { nameText = name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
            }
        }
        .onAppear(perform: load)
        .onChange(of: jobs.jobs) { _, _ in load() }
        .fullScreenCover(isPresented: $detailed) {
            DetailedScanScreen(folder: folder, name: name) { detailed = false }
        }
        .sheet(item: Binding(get: { quick.map(ShareItem.init) }, set: { quick = $0?.url })) { q in QuickLookView(url: q.url).ignoresSafeArea() }
        .sheet(item: Binding(get: { shareURL.map(ShareItem.init) }, set: { shareURL = $0?.url })) { s in
            ActivityView(items: [s.url]).onDisappear { try? FileManager.default.removeItem(at: s.url) }
        }
        .confirmationDialog("Delete \(name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { onDelete?(); dismiss() }
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $nameText)
            Button("Save") { onRename?(nameText); dismiss() }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var photosSection: some View {
        if !photos.isEmpty {
            Section("Photos") { PhotoStrip(photos: photos, title: name, folder: folder) }
        }
    }

    // MARK: on-device processing

    private enum Action: Hashable { case detailedScan, buildModel, materialPreview, splatPreview }

    private var actions: [Action] {
        switch kind {
        case .object: return [.detailedScan, .buildModel, .splatPreview]
        case .material: return [.materialPreview]
        case .room, .none: return [.splatPreview]
        default: return []
        }
    }

    @ViewBuilder private func actionView(_ a: Action) -> some View {
        switch a {
        case .detailedScan:
            Button { detailed = true } label: {
                actionLabel("Add fine detail", "Walk around the object again with Apple Object Capture; a detailed textured model is built here.", "camera.viewfinder")
            }
            .disabled(!DetailedScanModel.isSupported)
        case .buildModel:
            let exists = FileManager.default.fileExists(atPath: ObjectCaptureJob.output(folder).path)
            Button { ObjectCaptureJob.start(folder: folder, name: name) } label: {
                actionLabel(exists ? "Rebuild detailed model" : "Build detailed model from photos", "Uses the photos already taken.", "cube.transparent")
            }
            .disabled(!ObjectCaptureJob.isSupported)
            JobRow(folder: folder, kind: "objectcapture")
        case .materialPreview:
            Button { MaterialPreviewJob.start(folder: folder, name: name) } label: {
                actionLabel("Preview the material", "Colour, shine and bump maps on a floor patch.", "square.grid.3x3.fill")
            }
            JobRow(folder: folder, kind: "materialpreview")
            MaterialPreviewImages(folder: folder)
        case .splatPreview:
            Button { SplatPreviewJob.start(folder: folder, name: name) } label: {
                actionLabel("Gaussian splat preview", "Experimental, rough.", "sparkles")
            }
            JobRow(folder: folder, kind: "splat")
            if FileManager.default.fileExists(atPath: SplatPreviewJob.output(folder).path) {
                NavigationLink("View splat preview") { GaussianSplatScreen(url: SplatPreviewJob.output(folder), title: "Splat preview") }
                NavigationLink("View as points") { SplatViewerScreen(url: SplatPreviewJob.output(folder)) }
            }
        }
    }

    private func actionLabel(_ title: String, _ detail: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func load() {
        let f = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let r = QualityStore.report(for: f)
            let l = QualityStore.listing(f)
            let text = (try? String(contentsOf: f.appendingPathComponent("log.txt"), encoding: .utf8)).map { String($0.suffix(8000)) } ?? ""
            let p = CapturePhotos.list(f)
            DispatchQueue.main.async { report = r; files = l; log = text; photos = p }
        }
    }

    static func zip(_ folder: URL) throws -> URL {
        let dst = CaptureStore.shared.exportsDir.appendingPathComponent(folder.lastPathComponent + ".zip")
        try? FileManager.default.removeItem(at: dst)
        let sink = try FileSink(url: dst)
        defer { try? sink.close() }
        try CaptureStore.writeZip(of: folder, to: sink)
        return dst
    }
}

/// Grade + what went wrong, in words.
struct QualityCard: View {
    let report: QualityReport
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(report.grade)
                .font(.system(size: 40, weight: .heavy, design: .rounded))
                .foregroundStyle(color)
                .frame(width: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "%@ long · %.1f m walked", timeString(report.duration), report.pathLength))
                    .font(.caption.monospacedDigit())
                if report.issues.isEmpty {
                    Text("No problems found.").font(.caption).foregroundStyle(.secondary)
                }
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
