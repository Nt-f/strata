import Foundation

public protocol ZipSink: AnyObject {
    func write(_ data: Data) throws
}

/// Streaming, store-only (no compression: the payload is HEVC/JPEG/deflated depth already)
/// ZIP64 writer. Memory use is one chunk; any size of archive and member. Every member uses a
/// data descriptor, so nothing is read twice and no seeking is needed.
public final class ZipWriter {
    private struct Entry { let name: [UInt8]; let crc: UInt32; let size: UInt64; let offset: UInt64; let dosTime: UInt16; let dosDate: UInt16 }
    private let sink: ZipSink
    private var offset: UInt64 = 0
    private var entries: [Entry] = []
    private var finished = false

    public init(sink: ZipSink) { self.sink = sink }

    public private(set) var bytesWritten: UInt64 {
        get { offset }
        set { offset = newValue }
    }

    private func emit(_ d: Data) throws {
        try sink.write(d)
        offset += UInt64(d.count)
    }

    /// Adds one member. `next` returns successive chunks of its content, nil at the end.
    public func add(name: String, modified: Date = Date(), next: () throws -> Data?) throws {
        precondition(!finished)
        let nameBytes = Array(name.utf8)
        let (dt, dd) = dosDateTime(modified)
        let start = offset
        var h = Data()
        h.appendLE(UInt32(0x04034b50))
        h.appendLE(UInt16(45))                 // version needed: ZIP64
        h.appendLE(UInt16(0x0808))             // bit 3: data descriptor; bit 11: UTF-8 name
        h.appendLE(UInt16(0))                  // stored
        h.appendLE(dt); h.appendLE(dd)
        h.appendLE(UInt32(0))                  // crc (in descriptor)
        h.appendLE(UInt32(0xffffffff)); h.appendLE(UInt32(0xffffffff))
        h.appendLE(UInt16(nameBytes.count))
        h.appendLE(UInt16(20))                 // zip64 extra
        h.append(contentsOf: nameBytes)
        h.appendLE(UInt16(0x0001)); h.appendLE(UInt16(16)); h.appendLE(UInt64(0)); h.appendLE(UInt64(0))
        try emit(h)
        var crc = CRC32()
        var size: UInt64 = 0
        // One autorelease pool per chunk: on Apple platforms FileHandle reads come back autoreleased,
        // and a whole archive streams inside one dispatch block, so without this every chunk stays
        // alive until the transfer ends (a 6 GB project got the app jetsam-killed near 3 GB).
        while try drainingPool({ () throws -> Bool in
            guard let chunk = try next() else { return false }
            if chunk.isEmpty { return true }
            crc.update(chunk)
            size += UInt64(chunk.count)
            try emit(chunk)
            return true
        }) {}
        var desc = Data()
        desc.appendLE(UInt32(0x08074b50))
        desc.appendLE(crc.value)
        desc.appendLE(size); desc.appendLE(size)
        try emit(desc)
        entries.append(Entry(name: nameBytes, crc: crc.value, size: size, offset: start, dosTime: dt, dosDate: dd))
    }

    public func add(name: String, data: Data, modified: Date = Date()) throws {
        var sent = false
        try add(name: name, modified: modified) {
            if sent { return nil }
            sent = true
            return data
        }
    }

    /// Adds a file from disk, streamed in 4 MiB chunks.
    public func add(name: String, fileURL: URL, modified: Date? = nil) throws {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        let date = modified ?? ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date) ?? Date()
        try add(name: name, modified: date) {
            let d = try fh.read(upToCount: 4 << 20)
            return (d?.isEmpty ?? true) ? nil : d
        }
    }

    public func finish() throws {
        precondition(!finished)
        finished = true
        let cdStart = offset
        for e in entries {
            var c = Data()
            c.appendLE(UInt32(0x02014b50))
            c.appendLE(UInt16(0x032d))             // made by: unix, 4.5
            c.appendLE(UInt16(45))
            c.appendLE(UInt16(0x0808))
            c.appendLE(UInt16(0))
            c.appendLE(e.dosTime); c.appendLE(e.dosDate)
            c.appendLE(e.crc)
            c.appendLE(UInt32(0xffffffff)); c.appendLE(UInt32(0xffffffff))
            c.appendLE(UInt16(e.name.count))
            c.appendLE(UInt16(28))
            c.appendLE(UInt16(0))                  // comment
            c.appendLE(UInt16(0))                  // disk
            c.appendLE(UInt16(0))                  // internal attrs
            c.appendLE(UInt32(0o100644) << 16)     // -rw-r--r--
            c.appendLE(UInt32(0xffffffff))         // offset in zip64 extra
            c.append(contentsOf: e.name)
            c.appendLE(UInt16(0x0001)); c.appendLE(UInt16(24))
            c.appendLE(e.size); c.appendLE(e.size); c.appendLE(e.offset)
            try emit(c)
        }
        let cdSize = offset - cdStart
        let z64 = offset
        var t = Data()
        t.appendLE(UInt32(0x06064b50)); t.appendLE(UInt64(44))
        t.appendLE(UInt16(0x032d)); t.appendLE(UInt16(45))
        t.appendLE(UInt32(0)); t.appendLE(UInt32(0))
        t.appendLE(UInt64(entries.count)); t.appendLE(UInt64(entries.count))
        t.appendLE(cdSize); t.appendLE(cdStart)
        t.appendLE(UInt32(0x07064b50)); t.appendLE(UInt32(0)); t.appendLE(z64); t.appendLE(UInt32(1))
        t.appendLE(UInt32(0x06054b50)); t.appendLE(UInt16(0)); t.appendLE(UInt16(0))
        t.appendLE(UInt16(0xffff)); t.appendLE(UInt16(0xffff))
        t.appendLE(UInt32(0xffffffff)); t.appendLE(UInt32(0xffffffff))
        t.appendLE(UInt16(0))
        try emit(t)
    }

    private func dosDateTime(_ d: Date) -> (UInt16, UInt16) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        let year: Int = max(1980, c.year ?? 1980) - 1980
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let month: Int = c.month ?? 1, day: Int = c.day ?? 1
        let time: Int = (hour << 11) | (minute << 5) | (second / 2)
        let date: Int = (year << 9) | (month << 5) | day
        return (UInt16(truncatingIfNeeded: time), UInt16(truncatingIfNeeded: date))
    }
}

/// Runs `body` in an autorelease pool where one exists (Apple platforms); plain call on Linux.
@inline(__always)
func drainingPool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}

/// CRC-32 (IEEE), slicing-by-8.
public struct CRC32 {
    private static let tables: [[UInt32]] = {
        var t = [[UInt32]](repeating: [UInt32](repeating: 0, count: 256), count: 8)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1 }
            t[0][i] = c
        }
        for i in 0..<256 { for k in 1..<8 { t[k][i] = (t[k - 1][i] >> 8) ^ t[0][Int(t[k - 1][i] & 0xff)] } }
        return t
    }()

    private var crc: UInt32 = 0xffffffff
    public init() {}
    public var value: UInt32 { crc ^ 0xffffffff }

    public mutating func update(_ data: Data) {
        let T = CRC32.tables
        var c = crc
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var p = base
            var n = raw.count
            T[0].withUnsafeBufferPointer { t0 in T[1].withUnsafeBufferPointer { t1 in T[2].withUnsafeBufferPointer { t2 in
            T[3].withUnsafeBufferPointer { t3 in T[4].withUnsafeBufferPointer { t4 in T[5].withUnsafeBufferPointer { t5 in
            T[6].withUnsafeBufferPointer { t6 in T[7].withUnsafeBufferPointer { t7 in
                while n >= 8 {
                    let a = c ^ (UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24)
                    c = t7[Int(a & 0xff)] ^ t6[Int((a >> 8) & 0xff)] ^ t5[Int((a >> 16) & 0xff)] ^ t4[Int(a >> 24)]
                        ^ t3[Int(p[4])] ^ t2[Int(p[5])] ^ t1[Int(p[6])] ^ t0[Int(p[7])]
                    p += 8; n -= 8
                }
                while n > 0 {
                    c = t0[Int((c ^ UInt32(p[0])) & 0xff)] ^ (c >> 8)
                    p += 1; n -= 1
                }
            } } } } } } } }
        }
        crc = c
    }
}

/// Writes to a file.
public final class FileSink: ZipSink {
    private let fh: FileHandle
    public init(url: URL) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        fh = try FileHandle(forWritingTo: url)
    }
    public func write(_ data: Data) throws { try fh.write(contentsOf: data) }
    public func close() throws { try fh.close() }
}
