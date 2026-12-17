import Foundation

/// Raw-DEFLATE compressor. iOS plugs in the Compression framework (COMPRESSION_ZLIB is raw
/// DEFLATE); tests and Linux use `StoredDeflate`, which is valid DEFLATE with no compression.
public protocol Deflater: Sendable {
    func deflate(_ data: Data) -> Data
}

/// DEFLATE "stored" blocks (RFC 1951 §3.2.4): any inflater reads them. Used for tests and as fallback.
public struct StoredDeflate: Deflater {
    public init() {}
    public func deflate(_ data: Data) -> Data {
        var out = Data(capacity: data.count + data.count / 65535 * 5 + 5)
        var off = 0
        repeat {
            let n = min(65535, data.count - off)
            let final: UInt8 = off + n >= data.count ? 1 : 0
            out.append(final)                                   // BFINAL, BTYPE=00, byte aligned
            out.append(UInt8(n & 0xff)); out.append(UInt8(n >> 8))
            out.append(UInt8(~n & 0xff)); out.append(UInt8((~n >> 8) & 0xff))
            out.append(data.subdata(in: off..<off + n))
            off += n
        } while off < data.count
        return out
    }
}

/// Encodes one `depth.bin` record (docs/FORMAT.md). Depth is converted to float16 here
/// unless the caller already supplies float16 bytes (the app does it with vImage).
public enum DepthRecord {
    public static let magic: [UInt8] = Array("SDP1".utf8)
    public static let headerSize = 28

    public static func encode(index: UInt32, t: Double, width: Int, height: Int,
                              depthF16: Data, confidence: Data?, deflater: Deflater) -> Data {
        precondition(depthF16.count == width * height * 2, "depth must be w*h float16")
        if let c = confidence { precondition(c.count == width * height, "confidence must be w*h bytes") }
        let d = deflater.deflate(depthF16)
        let c = confidence.map { deflater.deflate($0) } ?? Data()
        var out = Data(capacity: headerSize + d.count + c.count)
        out.append(contentsOf: magic)
        out.appendLE(index)
        out.appendLE(t.bitPattern)
        out.appendLE(UInt16(width))
        out.appendLE(UInt16(height))
        out.appendLE(UInt32(d.count))
        out.appendLE(UInt32(c.count))
        out.append(d)
        out.append(c)
        return out
    }

    /// Portable float32 -> float16 (round-to-nearest-even), for platforms without vImage.
    public static func float16(_ values: [Float]) -> Data {
        var out = Data(count: values.count * 2)
        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            for (k, v) in values.enumerated() { p[k] = halfBits(v).littleEndian }
        }
        return out
    }

    public static func halfBits(_ f: Float) -> UInt16 {
        let x = f.bitPattern
        let sign = UInt16((x >> 16) & 0x8000)
        let exp = Int((x >> 23) & 0xff)
        var mant = x & 0x7fffff
        if exp == 0xff { return sign | 0x7c00 | (mant != 0 ? 0x200 : 0) }        // inf / nan
        var e = exp - 127 + 15
        if e >= 0x1f { return sign | 0x7c00 }                                     // overflow -> inf
        if e <= 0 {                                                               // subnormal / zero
            if e < -10 { return sign }
            mant |= 0x800000
            let shift = UInt32(14 - e)
            var h = mant >> shift
            let rem = mant & ((1 << shift) - 1), half = UInt32(1) << (shift - 1)
            if rem > half || (rem == half && (h & 1) == 1) { h += 1 }
            return sign | UInt16(h)
        }
        var h = UInt32(e << 10) | (mant >> 13)
        let rem = mant & 0x1fff
        if rem > 0x1000 || (rem == 0x1000 && (h & 1) == 1) { h += 1 }             // may carry into exponent: correct
        e = Int(h >> 10)
        return sign | UInt16(h & 0x7fff)
    }
}

extension Data {
    @inline(__always) mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
