import AVFoundation
import CoreVideo
import Foundation

/// Real-time HEVC writer for camera pixel buffers.
///
/// Camera buffers (ARKit's especially) come from a small fixed pool: holding them starves the
/// camera. So `append` copies each frame into this writer's own pool synchronously (a few ms
/// of memcpy) and the caller can drop its reference immediately.
final class VideoWriter {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var pool: CVPixelBufferPool?
    private let q = DispatchQueue(label: "strata.video", qos: .userInitiated)
    private var t0: Double?
    private var lastT: Double = -1
    private(set) var appended = 0
    private(set) var dropped = 0
    private var failed = false
    let width: Int, height: Int

    init(url: URL, width: Int, height: Int, fps: Double, bitsPerPixel: Double) throws {
        self.url = url
        self.width = width
        self.height = height
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let bitrate = Double(width * height) * fps * bitsPerPixel
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
                AVVideoMaxKeyFrameIntervalKey: Int(fps.rounded()),
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(input) else { throw NSError(domain: "VideoWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot add video input"]) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "VideoWriter", code: 2) }
        writer.startSession(atSourceTime: .zero)
    }

    /// Copies `src` and queues it. Returns false if the frame was dropped (the caller must then
    /// not write a metadata line for it, so video frame n stays = metadata line n).
    func append(_ src: CVPixelBuffer, time t: Double) -> Bool {
        guard !failed, t > lastT else { dropped += 1; return false }
        guard input.isReadyForMoreMediaData, let copy = copyBuffer(src) else { dropped += 1; return false }
        if t0 == nil { t0 = t }
        lastT = t
        let pts = CMTime(seconds: t - (t0 ?? t), preferredTimescale: 1_000_000)
        appended += 1
        q.async {
            if !self.adaptor.append(copy, withPresentationTime: pts) {
                self.failed = true
            }
        }
        return true
    }

    private func copyBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if pool == nil { pool = adaptor.pixelBufferPool }
        guard let pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        guard CVPixelBufferGetWidth(src) == width, CVPixelBufferGetHeight(src) == height,
              CVPixelBufferGetPixelFormatType(src) == CVPixelBufferGetPixelFormatType(dst) else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        let planes = CVPixelBufferGetPlaneCount(src)
        guard planes == CVPixelBufferGetPlaneCount(dst), planes > 0 else { return nil }
        for p in 0..<planes {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, p), let d = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { return nil }
            let sbpr = CVPixelBufferGetBytesPerRowOfPlane(src, p), dbpr = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
            // never trust the source's layout for the destination: cameras (the ultra-wide especially) can
            // hand over planes with more rows or a wider stride than the writer's pool buffers
            let rows = min(CVPixelBufferGetHeightOfPlane(src, p), CVPixelBufferGetHeightOfPlane(dst, p))
            if sbpr == dbpr {
                memcpy(d, s, sbpr * rows)
            } else {
                let n = min(sbpr, dbpr)
                for r in 0..<rows { memcpy(d + r * dbpr, s + r * sbpr, n) }
            }
        }
        if let att = CVBufferCopyAttachments(src, .shouldPropagate) {
            CVBufferSetAttachments(dst, att, .shouldPropagate)
        }
        return dst
    }

    var error: Error? { failed ? (writer.error ?? NSError(domain: "VideoWriter", code: 3)) : nil }

    func finish(_ done: @escaping () -> Void) {
        q.async {
            self.input.markAsFinished()
            if self.writer.status == .writing {
                self.writer.finishWriting { done() }
            } else {
                done()
            }
        }
    }
}
