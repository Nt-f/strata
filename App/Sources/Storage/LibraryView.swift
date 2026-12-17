import StrataCore
import SwiftUI
import UIKit

struct LibraryView: View {
    @ObservedObject var store = CaptureStore.shared
    @ObservedObject var server = TransferServer.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: Binding(get: { server.running }, set: { $0 ? server.start() : server.stop() })) {
                        Label("Wi-Fi transfer to PC", systemImage: "wifi")
                    }
                    if server.running {
                        Text(server.url).font(.footnote.monospaced()).textSelection(.enabled)
                        Text("Open it in a browser, or: ingest.py '<url of a capture>' -o out/NAME. Keep this screen open while transferring.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !server.activity.isEmpty { Text(server.activity).font(.caption) }
                }
                Section("\(store.items.count) captures · \(ByteCountFormatter.string(fromByteCount: CaptureStore.freeBytes, countStyle: .file)) free") {
                    ForEach(store.items) { item in
                        NavigationLink(value: item) { CaptureRow(item: item) }
                    }
                    .onDelete { idx in idx.map { store.items[$0] }.forEach(store.delete) }
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: CaptureItem.self) { CaptureDetail(item: $0) }
            .refreshable { store.refresh() }
            .onAppear { store.refresh() }
        }
    }
}

struct CaptureRow: View {
    let item: CaptureItem
    @State private var size: Int64 = 0
    var body: some View {
        let m = item.meta
        VStack(alignment: .leading, spacing: 2) {
            Text(item.name).font(.headline).lineLimit(1)
            HStack {
                Text((m["mode"] as? String ?? "?").uppercased()).font(.caption2.bold())
                    .padding(.horizontal, 5).background(.blue.opacity(0.2), in: Capsule())
                if let d = m["duration_s"] as? Double { Text(timeString(d)) }
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                if m["finished"] as? Bool != true { Text("incomplete").foregroundStyle(.orange) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .task { size = await Task.detached { item.size }.value }
    }
}

struct CaptureDetail: View {
    let item: CaptureItem
    private var kind: AssetKind {
        let profile = item.meta["profile"] as? String ?? ""
        return AssetKind(rawValue: profile) ?? .room
    }
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var shareURL: URL?
    @State private var log = ""
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                NavigationLink {
                    AssetDetailView(folder: item.url, name: item.name, kind: kind)
                } label: { Label("3D view, quality & on-phone processing", systemImage: "cube.transparent") }
            }
            Section("Summary") {
                ForEach(Array(summary.enumerated()), id: \.offset) { _, kv in
                    HStack { Text(kv.0); Spacer(); Text(kv.1).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
            Section {
                Button {
                    exporting = true
                    progress = 0
                    DispatchQueue.global(qos: .userInitiated).async {
                        let url = try? CaptureStore.shared.exportZip(item) { p in DispatchQueue.main.async { progress = p } }
                        DispatchQueue.main.async {
                            exporting = false
                            shareURL = url
                        }
                    }
                } label: {
                    if exporting { ProgressView(value: progress) { Text("Packing ZIP…") } } else { Label("Share as ZIP", systemImage: "square.and.arrow.up") }
                }
                .disabled(exporting)
                Text("Or use Wi-Fi transfer in the Library, or the Files app (On My iPhone › Strata › Captures).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Diagnostics (log.txt)") {
                Text(log.isEmpty ? "—" : log).font(.caption2.monospaced()).textSelection(.enabled)
            }
            Section {
                Button("Delete capture", role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            log = (try? String(contentsOf: item.url.appendingPathComponent("log.txt"), encoding: .utf8))
                .map { String($0.suffix(8000)) } ?? ""
        }
        .sheet(item: Binding(get: { shareURL.map(ShareItem.init) }, set: { shareURL = $0?.url })) { s in
            ActivityView(items: [s.url])
                .onDisappear { try? FileManager.default.removeItem(at: s.url) }
        }
        .confirmationDialog("Delete \(item.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { CaptureStore.shared.delete(item); dismiss() }
        }
    }

    private var summary: [(String, String)] {
        let m = item.meta
        var r: [(String, String)] = []
        r.append(("Mode", m["mode"] as? String ?? "?"))
        r.append(("Device", "\(m["device"] as? String ?? "?") · \(m["os"] as? String ?? "")"))
        if let d = m["duration_s"] as? Double { r.append(("Duration", timeString(d))) }
        if let s = m["stream"] as? [String: Any] {
            r.append(("Stream", "\(s["w"] ?? "?")×\(s["h"] ?? "?") @ \(s["fps"] ?? "?")"))
            r.append(("Frames", "\(s["frames"] ?? 0) (\(s["dropped"] ?? 0) dropped)"))
            r.append(("Depth frames", "\(s["depth_frames"] ?? 0)"))
        }
        if let s = m["stills"] as? [String: Any] { r.append(("Stills", "\(s["count"] ?? 0) \(s["format"] ?? "")")) }
        if let p = m["photos"] { r.append(("Photos", "\(p)")) }
        if let p = m["wide_frames"] { r.append(("Rig frames", "\(p) wide / \(m["ultrawide_frames"] ?? 0) ultra-wide")) }
        if let c = m["coverage"] as? Double { r.append(("Coverage", String(format: "%.0f%%", c * 100))) }
        if let p = m["path_length_m"] as? Double { r.append(("Path walked", String(format: "%.1f m", p))) }
        let fm = FileManager.default
        for (label, path) in [("Room model", "room/room.usdz"), ("Scene mesh", "mesh/mesh.ply"), ("World map", "worldmap.arworldmap")] {
            r.append((label, fm.fileExists(atPath: item.url.appendingPathComponent(path).path) ? "yes" : "—"))
        }
        r.append(("Size", ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)))
        return r
    }
}

struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
