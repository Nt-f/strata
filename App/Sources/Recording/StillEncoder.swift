import ARKit
import CoreImage
import Foundation
import ImageIO
import Metal

/// Encodes camera pixel buffers (YUV 420) to JPEG/HEIC files without rotating them, so the
/// intrinsics recorded alongside stay valid.
final class StillEncoder {
    static let shared = StillEncoder()
    private let ctx: CIContext = {
        if let dev = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: dev, options: [.cacheIntermediates: false]) }
        return CIContext(options: [.cacheIntermediates: false])
    }()
    private let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    private let q = DispatchQueue(label: "strata.stills", qos: .userInitiated)
    private let limiter = DispatchSemaphore(value: 2)       // at most 2 full-res images in flight

    /// Encodes synchronously (call off the main thread).
    func encode(_ buffer: CVPixelBuffer, format: StillFormat, quality: Double = 0.95, to url: URL) throws {
        let img = CIImage(cvPixelBuffer: buffer)
        let opts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        switch format {
        case .jpeg: try ctx.writeJPEGRepresentation(of: img, to: url, colorSpace: cs, options: opts)
        case .heic: try ctx.writeHEIFRepresentation(of: img, to: url, format: .RGBA8, colorSpace: cs, options: opts)
        }
    }

    /// Queues an encode; `buffer` is retained only until encoded. Returns false if busy (caller skips the still).
    func encodeAsync(_ buffer: CVPixelBuffer, format: StillFormat, to url: URL, done: @escaping (Error?) -> Void) -> Bool {
        guard limiter.wait(timeout: .now()) == .success else { return false }
        q.async {
            defer { self.limiter.signal() }
            do { try self.encode(buffer, format: format, to: url); done(nil) } catch { done(error) }
        }
        return true
    }
}

/// Writes the ARKit scene-reconstruction mesh as one binary PLY in world coordinates.
enum MeshExporter {
    static func export(anchors: [ARMeshAnchor], to url: URL) throws -> (vertices: Int, faces: Int) {
        var verts = Data(), faces = Data()
        var nv = 0, nf = 0
        for a in anchors {
            let g = a.geometry
            let T = a.transform
            let vs = g.vertices
            let vbase = vs.buffer.contents() + vs.offset
            for k in 0..<vs.count {
                let p = vbase.advanced(by: k * vs.stride).assumingMemoryBound(to: Float.self)
                let w = T * SIMD4<Float>(p[0], p[1], p[2], 1)
                var xyz = (w.x, w.y, w.z)
                withUnsafeBytes(of: &xyz) { verts.append(contentsOf: $0) }
            }
            let f = g.faces
            let fbase = f.buffer.contents()
            for k in 0..<f.count {
                var tri: (UInt8, Int32, Int32, Int32) = (3, 0, 0, 0)
                var idx = [Int32](repeating: 0, count: 3)
                for j in 0..<3 {
                    let off = (k * 3 + j) * f.bytesPerIndex
                    let v: Int = f.bytesPerIndex == 4
                        ? Int(fbase.load(fromByteOffset: off, as: UInt32.self))
                        : Int(fbase.load(fromByteOffset: off, as: UInt16.self))
                    idx[j] = Int32(v + nv)
                }
                tri = (3, idx[0], idx[1], idx[2])
                faces.append(tri.0)
                for v in [tri.1, tri.2, tri.3] {
                    var le = v.littleEndian
                    withUnsafeBytes(of: &le) { faces.append(contentsOf: $0) }
                }
            }
            nv += vs.count
            nf += f.count
        }
        let header = """
        ply
        format binary_little_endian 1.0
        comment Strata ARKit scene mesh, ARKit world (metres, +Y up)
        element vertex \(nv)
        property float x
        property float y
        property float z
        element face \(nf)
        property list uchar int vertex_indices
        end_header

        """
        var out = Data(header.utf8)
        out.append(verts)
        out.append(faces)
        try out.write(to: url)
        return (nv, nf)
    }
}
