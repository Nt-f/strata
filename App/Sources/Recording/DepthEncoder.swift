import Accelerate
import Compression
import CoreVideo
import Foundation
import StrataCore

/// Raw DEFLATE via the Compression framework (COMPRESSION_ZLIB emits raw DEFLATE, RFC 1951).
struct AppleDeflate: Deflater {
    func deflate(_ data: Data) -> Data {
        let cap = data.count + data.count / 8 + 1024
        var out = Data(count: cap)
        let n = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, cap,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        if n == 0 { return StoredDeflate().deflate(data) }
        out.count = n
        return out
    }
}

/// A LiDAR depth frame copied out of the camera's buffers (so they can be released at once).
struct DepthFrame {
    let width: Int, height: Int
    let f16: Data          // float16 metres, row-major, tightly packed
    let confidence: Data?  // u8 per pixel

    /// Copies a DepthFloat32 (or DepthFloat16) buffer and an optional OneComponent8 confidence buffer.
    init?(depth: CVPixelBuffer, confidence: CVPixelBuffer?) {
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let fmt = CVPixelBufferGetPixelFormatType(depth)
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return nil }
        let rb = CVPixelBufferGetBytesPerRow(depth)
        var out = Data(count: w * h * 2)
        let ok: Bool = out.withUnsafeMutableBytes { dst in
            var d = vImage_Buffer(data: dst.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 2)
            switch fmt {
            case kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_DisparityFloat32:
                var s = vImage_Buffer(data: base, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rb)
                return vImageConvert_PlanarFtoPlanar16F(&s, &d, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            case kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat16:
                for r in 0..<h { memcpy(dst.baseAddress! + r * w * 2, base + r * rb, w * 2) }
                return true
            default:
                return false
            }
        }
        guard ok else { return nil }
        width = w
        height = h
        f16 = out
        if let c = confidence, CVPixelBufferGetWidth(c) == w, CVPixelBufferGetHeight(c) == h {
            CVPixelBufferLockBaseAddress(c, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(c, .readOnly) }
            if let cb = CVPixelBufferGetBaseAddress(c) {
                let crb = CVPixelBufferGetBytesPerRow(c)
                var cd = Data(count: w * h)
                cd.withUnsafeMutableBytes { dst in
                    for r in 0..<h { memcpy(dst.baseAddress! + r * w, cb + r * crb, w) }
                }
                self.confidence = cd
            } else {
                self.confidence = nil
            }
        } else {
            self.confidence = nil
        }
    }

    /// Depth in metres at (x, y) (for the live preview), 0 if invalid.
    func metres(x: Int, y: Int) -> Float {
        let bits: UInt16 = f16.withUnsafeBytes { $0.load(fromByteOffset: (y * width + x) * 2, as: UInt16.self) }
        let v = Float(Float16(bitPattern: bits))
        return v.isFinite ? v : 0
    }

    func conf(x: Int, y: Int) -> UInt8 {
        guard let c = confidence else { return 2 }
        return c[y * width + x]
    }
}

/// Appends depth.bin records on a background queue.
final class DepthStreamWriter {
    private let file: AppendFile
    private let deflater = AppleDeflate()
    private(set) var count = 0

    init(url: URL) { file = AppendFile(url, label: "depth." + url.deletingLastPathComponent().lastPathComponent) }

    func write(index: Int, t: Double, frame: DepthFrame) {
        count += 1
        let deflater = self.deflater
        file.async { [file] in
            let rec = DepthRecord.encode(index: UInt32(index), t: t, width: frame.width, height: frame.height,
                                         depthF16: frame.f16, confidence: frame.confidence, deflater: deflater)
            file.append(rec)
        }
    }

    var bytes: Int64 { file.bytes }
    func close() { file.close() }
}
