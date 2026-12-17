import Foundation
import StrataCore

/// One capture folder on disk (Documents/Captures/<name>_<date>).
struct CaptureItem: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var meta: [String: Any] {
        guard let d = try? Data(contentsOf: url.appendingPathComponent("capture.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
    var created: Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }
    var size: Int64 { CaptureStore.folderSize(url) }
}

final class CaptureStore: ObservableObject {
    static let shared = CaptureStore()
    @Published private(set) var items: [CaptureItem] = []

    let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let r = docs.appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        return r
    }()

    var exportsDir: URL {
        let r = FileManager.default.temporaryDirectory.appendingPathComponent("exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        return r
    }

    func refresh() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        let list = urls.filter { $0.hasDirectoryPath }.map { CaptureItem(url: $0) }.sorted { $0.created > $1.created }
        DispatchQueue.main.async { self.items = list }
    }

    // MARK: project assets
    // A project asset is recorded by the same recorders as a quick capture: while a project capture
    // screen is open it installs `assetProvider`, every recorder's newCapture() asks it for a fresh
    // asset folder, and every writeMeta() calls decorate() so capture.json gets the "project" block.

    private let assetLock = NSLock()
    private var assetProvider: (() -> AssetContext?)?
    private var assetsByFolder: [URL: AssetContext] = [:]

    func setAssetProvider(_ p: (() -> AssetContext?)?) {
        assetLock.lock(); assetProvider = p; assetLock.unlock()
    }

    func asset(for folder: URL) -> AssetContext? {
        assetLock.lock(); defer { assetLock.unlock() }
        return assetsByFolder[folder.standardizedFileURL]
    }

    func updateAsset(_ folder: URL, _ change: (inout AssetContext) -> Void) {
        assetLock.lock(); defer { assetLock.unlock() }
        let k = folder.standardizedFileURL
        if var a = assetsByFolder[k] { change(&a); assetsByFolder[k] = a }
    }

    /// Adds the project block to a capture.json dictionary when `folder` is a project asset.
    func decorate(_ meta: inout [String: Any], folder: URL) {
        guard let a = asset(for: folder) else { return }
        meta["project"] = a.jsonBlock
        meta["name"] = a.name
    }

    func newCapture(name: String) throws -> URL {
        assetLock.lock()
        let provider = assetProvider
        assetLock.unlock()
        let pending = provider?()
        if provider != nil, pending == nil {
            Diagnostics.log("newCapture: the project gave no asset folder; saving to the Library instead")
        }
        if let p = pending { assetLock.lock(); assetsByFolder[p.folder.standardizedFileURL] = p; assetLock.unlock() }
        if let p = pending {
            try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
            return p.folder
        }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        let clean = name.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined(separator: "_")
        let url = root.appendingPathComponent("\(clean.isEmpty ? "Capture" : clean)_\(f.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func delete(_ item: CaptureItem) {
        try? FileManager.default.removeItem(at: item.url)
        refresh()
    }

    func rename(_ item: CaptureItem, to newName: String) {
        let dst = item.url.deletingLastPathComponent().appendingPathComponent(newName)
        try? FileManager.default.moveItem(at: item.url, to: dst)
        refresh()
    }

    /// Writes a stored ZIP64 of the capture; reports progress 0…1.
    func exportZip(_ item: CaptureItem, progress: @escaping (Double) -> Void) throws -> URL {
        let dst = exportsDir.appendingPathComponent(item.name + ".zip")
        try? FileManager.default.removeItem(at: dst)
        let sink = try FileSink(url: dst)
        defer { try? sink.close() }
        try CaptureStore.writeZip(of: item.url, to: sink, progress: progress)
        return dst
    }

    /// Streams the whole capture folder into `sink` as `<name>/...` members.
    static func writeZip(of folder: URL, to sink: ZipSink, progress: ((Double) -> Void)? = nil) throws {
        let files = allFiles(folder)
        let total = max(1, files.reduce(Int64(0)) { $0 + fileSize($1) })
        var done: Int64 = 0
        let z = ZipWriter(sink: sink)
        let base = folder.deletingLastPathComponent().path
        for f in files {
            var rel = String(f.path.dropFirst(base.count))
            while rel.hasPrefix("/") { rel.removeFirst() }
            try z.add(name: rel, fileURL: f)
            done += fileSize(f)
            progress?(Double(done) / Double(total))
        }
        try z.finish()
    }

    static func allFiles(_ folder: URL) -> [URL] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e where (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            out.append(u)
        }
        return out.sorted { $0.path < $1.path }
    }

    static func fileSize(_ u: URL) -> Int64 {
        Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func folderSize(_ u: URL) -> Int64 { allFiles(u).reduce(0) { $0 + fileSize($1) } }

    static var freeBytes: Int64 {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let v = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

/// Appends lines/bytes to a file on its own serial queue; never blocks the caller.
final class AppendFile {
    private let fh: FileHandle?
    private let q: DispatchQueue
    private(set) var bytes: Int64 = 0

    init(_ url: URL, label: String) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        fh = try? FileHandle(forWritingTo: url)
        q = DispatchQueue(label: "strata.append.\(label)", qos: .utility)
    }

    func append(_ d: Data) {
        q.async { self.writeOnQueue(d) }
    }

    func append(_ s: String) { append(Data(s.utf8)) }

    /// Produces data on this file's queue and writes it in the same block, so `close()` (which
    /// drains the queue) can never run between producing and writing.
    func appendProduced(_ produce: @escaping () -> Data?) {
        q.async { if let d = produce() { self.writeOnQueue(d) } }
    }

    private func writeOnQueue(_ d: Data) {
        guard !closed else { return }
        try? fh?.write(contentsOf: d)
        bytes += Int64(d.count)
    }

    private var closed = false

    func close() {
        q.sync {
            guard !closed else { return }
            closed = true
            try? self.fh?.synchronize()
            try? self.fh?.close()
        }
    }
}

/// Diagnostics log that ships inside every capture (log.txt).
final class CaptureLog {
    private let file: AppendFile
    private let start = Date()
    init(_ folder: URL) { file = AppendFile(folder.appendingPathComponent("log.txt"), label: "log") }
    func write(_ msg: String) {
        let line = String(format: "[%8.3f] ", Date().timeIntervalSince(start)) + msg + "\n"
        file.append(line)
        #if DEBUG
        print(line, terminator: "")
        #endif
    }
    func close() { file.close() }
}
