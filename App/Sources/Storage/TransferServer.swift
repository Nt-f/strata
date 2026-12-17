import Foundation
import Network
import StrataCore
import UIKit

/// Tiny LAN HTTP server so the PC can pull captures straight off the phone:
///   GET /?k=KEY                     HTML index (for a browser)
///   GET /api/captures?k=KEY         JSON list
///   GET /c/<name>.zip?k=KEY         the capture as a streamed ZIP64 (no temp file)
///   GET /api/projects?k=KEY         JSON list of projects
///   GET /p/<project-id>.zip?k=KEY   a whole project (project.json + every asset)
/// Also advertised over Bonjour as _strata._tcp. Every request needs the key shown in the app.
final class TransferServer: ObservableObject {
    static let shared = TransferServer()
    @Published private(set) var running = false
    @Published private(set) var url = ""
    @Published private(set) var activity = ""
    let key: String = {
        if let k = UserDefaults.standard.string(forKey: "transferKey") { return k }
        let k = String((0..<6).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! })
        UserDefaults.standard.set(k, forKey: "transferKey")
        return k
    }()
    private var listener: NWListener?
    private let q = DispatchQueue(label: "strata.http", qos: .userInitiated, attributes: .concurrent)
    let port: UInt16 = 8642

    func start() {
        guard listener == nil else { return }
        do {
            let p = NWParameters.tcp
            p.allowLocalEndpointReuse = true
            let l = try NWListener(using: p, on: NWEndpoint.Port(rawValue: port)!)
            l.service = NWListener.Service(name: UIDevice.current.name, type: "_strata._tcp")
            l.newConnectionHandler = { [weak self] c in self?.handle(c) }
            l.stateUpdateHandler = { [weak self] st in
                DispatchQueue.main.async {
                    switch st {
                    case .ready: self?.running = true
                    case .failed(let e): self?.activity = "Server failed: \(e.localizedDescription)"; self?.stop()
                    case .cancelled: self?.running = false
                    default: break
                    }
                }
            }
            l.start(queue: q)
            listener = l
            url = "http://\(TransferServer.wifiAddress() ?? "<phone-ip>"):\(port)/?k=\(key)"
            UIApplication.shared.isIdleTimerDisabled = true
        } catch {
            activity = "Cannot start server: \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: q)
        receiveHeader(c, buffer: Data())
    }

    private func receiveHeader(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                self.q.async { self.respond(c, head: head) }
            } else if done || err != nil || buf.count > 65536 {
                c.cancel()
            } else {
                self.receiveHeader(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, head: String) {
        let first = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else { return send(c, 405, "text/plain", Data("method not allowed".utf8)) }
        guard let comps = URLComponents(string: String(parts[1])) else { return send(c, 400, "text/plain", Data("bad request".utf8)) }
        guard comps.queryItems?.first(where: { $0.name == "k" })?.value == key else {
            return send(c, 403, "text/plain", Data("missing or wrong key (?k=...)".utf8))
        }
        let path = comps.path.removingPercentEncoding ?? comps.path
        let store = CaptureStore.shared
        let items = (try? FileManager.default.contentsOfDirectory(at: store.root, includingPropertiesForKeys: nil))?.filter(\.hasDirectoryPath) ?? []
        let projects = (try? FileManager.default.contentsOfDirectory(at: ProjectStore.shared.root, includingPropertiesForKeys: nil))?.filter(\.hasDirectoryPath) ?? []
        if path == "/" {
            var html = "<!doctype html><meta charset=utf-8><title>Strata</title><style>body{font:15px system-ui;margin:2em}td{padding:4px 12px}</style><h2>Projects</h2><table>"
            for u in projects.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                let n = u.lastPathComponent
                let display = ProjectItem(url: u).name
                let size = ByteCountFormatter.string(fromByteCount: CaptureStore.folderSize(u), countStyle: .file)
                let href = "/p/\(n.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? n).zip?k=\(key)"
                html += "<tr><td><a href=\"\(href)\">\(display.replacingOccurrences(of: "<", with: "&lt;"))</a></td><td>\(n)</td><td>\(size)</td></tr>"
            }
            html += "</table><h2>Quick captures</h2><table>"
            for u in items.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                let n = u.lastPathComponent
                let size = ByteCountFormatter.string(fromByteCount: CaptureStore.folderSize(u), countStyle: .file)
                let href = "/c/\(n.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? n).zip?k=\(key)"
                var grade = ""
                if let d = try? Data(contentsOf: u.appendingPathComponent("quality.json")),
                   let q = try? JSONDecoder().decode(QualityReport.self, from: d) {
                    let col = ["A": "#2a2", "B": "#4a8", "C": "#d80", "D": "#d33"][q.grade] ?? "#d33"
                    grade = "<b style=\"color:\(col)\" title=\"\(q.issues.map(\.text).joined(separator: "; ").replacingOccurrences(of: "\"", with: "'"))\">\(q.grade)</b>"
                }
                html += "<tr><td><a href=\"\(href)\">\(n)</a></td><td>\(size)</td><td>\(grade)</td></tr>"
            }
            html += "</table><p>Pull into the pipeline:<br><code>ingest.py 'http://HOST:\(port)/c/NAME.zip?k=\(key)' -o out/NAME</code></p>"
            return send(c, 200, "text/html; charset=utf-8", Data(html.utf8))
        }
        if path == "/api/captures" {
            let list: [[String: Any]] = items.map { ["name": $0.lastPathComponent, "bytes": CaptureStore.folderSize($0)] }
            let d = (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8)
            return send(c, 200, "application/json", d)
        }
        if path == "/api/diag" {
            return send(c, 200, "text/plain; charset=utf-8", Data(Diagnostics.text().utf8))
        }
        if path == "/api/projects" {
            let list: [[String: Any]] = projects.map { ["id": $0.lastPathComponent, "name": ProjectItem(url: $0).name,
                                                        "bytes": CaptureStore.folderSize($0)] }
            let d = (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8)
            return send(c, 200, "application/json", d)
        }
        if path.hasPrefix("/p/"), path.hasSuffix(".zip") {
            let name = String(path.dropFirst(3).dropLast(4))
            guard !name.contains("/"), let folder = projects.first(where: { $0.lastPathComponent == name }) else {
                return send(c, 404, "text/plain", Data("no such project".utf8))
            }
            ProjectStore.shared.reconcile(ProjectItem(url: folder))
            return streamZip(c, folder: folder, headOnly: parts[0] == "HEAD")
        }
        if path.hasPrefix("/c/"), path.hasSuffix(".zip") {
            let name = String(path.dropFirst(3).dropLast(4))
            guard !name.contains("/"), let folder = items.first(where: { $0.lastPathComponent == name }) else {
                return send(c, 404, "text/plain", Data("no such capture".utf8))
            }
            return streamZip(c, folder: folder, headOnly: parts[0] == "HEAD")
        }
        send(c, 404, "text/plain", Data("not found".utf8))
    }

    private func streamZip(_ c: NWConnection, folder: URL, headOnly: Bool) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Disposition: attachment; filename=\"\(folder.lastPathComponent).zip\"\r\nConnection: close\r\n\r\n"
        let sink = ConnectionSink(c)
        do {
            try sink.write(Data(head.utf8))
            if !headOnly {
                post("Sending \(folder.lastPathComponent)…")
                try CaptureStore.writeZip(of: folder, to: sink) { p in self.post(String(format: "Sending %@ — %.0f%%", folder.lastPathComponent, p * 100)) }
                post("Sent \(folder.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: Int64(sink.sent), countStyle: .file)))")
            }
        } catch {
            post("Transfer of \(folder.lastPathComponent) failed: \(error.localizedDescription)")
        }
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }

    private func send(_ c: NWConnection, _ code: Int, _ type: String, _ body: Data) {
        let reason = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"][code] ?? "Error"
        var d = Data("HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        d.append(body)
        c.send(content: d, completion: .contentProcessed { _ in c.cancel() })
    }

    private func post(_ s: String) { DispatchQueue.main.async { self.activity = s } }

    static func wifiAddress() -> String? {
        var addr: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: i.ifa_name)
            guard name == "en0" || (addr == nil && name.hasPrefix("en")) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                addr = String(cString: host)
                if name == "en0" { break }
            }
        }
        return addr
    }
}

/// Blocking sink over an NWConnection (runs on the server's worker queue): one chunk in flight.
final class ConnectionSink: ZipSink {
    private let c: NWConnection
    private(set) var sent = 0
    init(_ c: NWConnection) { self.c = c }
    func write(_ data: Data) throws {
        let sem = DispatchSemaphore(value: 0)
        var failure: NWError?
        c.send(content: data, completion: .contentProcessed { e in failure = e; sem.signal() })
        sem.wait()
        if let failure { throw failure }
        sent += data.count
    }
}
