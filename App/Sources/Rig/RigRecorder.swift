import AVFoundation
import CoreMotion
import Foundation
import StrataCore
import UIKit

/// Rig mode (experimental): wide (+ LiDAR depth) and ultra-wide recorded simultaneously with
/// AVCaptureMultiCamSession. ARKit can't run alongside a second camera, so there are no live
/// poses: the PC solves both streams as one rigid rig (shared frame pose + factory extrinsics),
/// and LiDAR depth fixes metric scale.
final class RigRecorder: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var supported = AVCaptureMultiCamSession.isMultiCamSupported
    @Published private(set) var recording = false
    @Published private(set) var status = ""
    @Published private(set) var counts = (wide: 0, ultra: 0, depth: 0)
    @Published var message: String?

    let session = AVCaptureMultiCamSession()
    var settings = CaptureSettings()
    private let q = DispatchQueue(label: "strata.rig.wide", qos: .userInteractive)
    private let uq = DispatchQueue(label: "strata.rig.ultra", qos: .userInteractive)
    private var wideDev: AVCaptureDevice?
    private var ultraDev: AVCaptureDevice?
    private let wideOut = AVCaptureVideoDataOutput()
    private let ultraOut = AVCaptureVideoDataOutput()
    private let depthOut = AVCaptureDepthDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    private var configured = false
    private var hasDepth = false

    private var folder: URL?
    private var log: CaptureLog?
    private var wideWriter: VideoWriter?
    private var ultraWriter: VideoWriter?
    private var wideJSON: AppendFile?
    private var ultraJSON: AppendFile?
    private var motionFile: AppendFile?
    private var depthWriter: DepthStreamWriter?
    private var wi = 0, ui = 0
    private let motion = CMMotionManager()
    private var lastPublish = Date.distantPast

    // MARK: setup

    func configure() {
        guard supported, !configured else { if !supported { status = "Multi-camera capture is not supported on this device" }; return }
        q.async { self.buildSession() }
    }

    private func buildSession() {
        let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        guard let wide = lidar ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let ultra = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) else {
            post(status: "Needs wide + ultra-wide cameras")
            return
        }
        wideDev = wide
        ultraDev = ultra
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        do {
            let wantDepth = lidar != nil && settings.rigRecordDepth
            for maxW in [1920, 1440, 1280, 640] {
                try pickFormat(wide, maxWidth: maxW, depth: wantDepth)
                try pickFormat(ultra, maxWidth: maxW, depth: false)
                if session.hardwareCost <= 1.0 || maxW == 640 { break }
            }
            let wIn = try AVCaptureDeviceInput(device: wide)
            let uIn = try AVCaptureDeviceInput(device: ultra)
            guard session.canAddInput(wIn), session.canAddInput(uIn) else { throw RigError("cannot add camera inputs") }
            session.addInputWithNoConnections(wIn)
            session.addInputWithNoConnections(uIn)
            for o in [wideOut, ultraOut] {
                o.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                o.alwaysDiscardsLateVideoFrames = true
                guard session.canAddOutput(o) else { throw RigError("cannot add video output") }
                session.addOutputWithNoConnections(o)
            }
            try connect(wIn, wide, .video, to: wideOut)
            try connect(uIn, ultra, .video, to: ultraOut)
            hasDepth = false
            if wantDepth, session.canAddOutput(depthOut) {
                session.addOutputWithNoConnections(depthOut)
                depthOut.isFilteringEnabled = false
                depthOut.alwaysDiscardsLateDepthData = true
                if (try? connect(wIn, wide, .depthData, to: depthOut)) != nil { hasDepth = true }
            }
            if hasDepth {
                sync = AVCaptureDataOutputSynchronizer(dataOutputs: [wideOut, depthOut])
                sync?.setDelegate(self, queue: q)
            } else {
                wideOut.setSampleBufferDelegate(self, queue: q)
            }
            ultraOut.setSampleBufferDelegate(self, queue: uq)
            configured = true
            let wd = CMVideoFormatDescriptionGetDimensions(wide.activeFormat.formatDescription)
            let ud = CMVideoFormatDescriptionGetDimensions(ultra.activeFormat.formatDescription)
            post(status: "wide \(wd.width)×\(wd.height)\(hasDepth ? " + LiDAR" : "") · ultra \(ud.width)×\(ud.height) · cost \(String(format: "%.2f", session.hardwareCost))")
        } catch {
            post(status: "Rig setup failed: \(error.localizedDescription)")
        }
    }

    private func pickFormat(_ dev: AVCaptureDevice, maxWidth: Int, depth: Bool) throws {
        let fmts = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return f.isMultiCamSupported && Int(d.width) <= maxWidth
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
                && (!depth || !f.supportedDepthDataFormats.isEmpty)
        }
        guard let best = fmts.max(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }) else { throw RigError("no multi-cam format ≤ \(maxWidth) for \(dev.localizedName)") }
        try dev.lockForConfiguration()
        dev.activeFormat = best
        dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        if depth {
            let df = best.supportedDepthDataFormats
                .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32 }
                .max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
            if let df { dev.activeDepthDataFormat = df }
        }
        dev.unlockForConfiguration()
    }

    private func connect(_ input: AVCaptureDeviceInput, _ dev: AVCaptureDevice, _ type: AVMediaType, to out: AVCaptureOutput) throws {
        guard let port = input.ports(for: type, sourceDeviceType: dev.deviceType, sourceDevicePosition: .back).first else {
            throw RigError("no \(type.rawValue) port on \(dev.localizedName)")
        }
        let c = AVCaptureConnection(inputPorts: [port], output: out)
        guard session.canAddConnection(c) else { throw RigError("cannot connect \(type.rawValue) of \(dev.localizedName)") }
        session.addConnection(c)
        if type == .video, c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = true }
    }

    func startPreview() {
        configure()
        q.async { if self.configured, !self.session.isRunning { self.session.startRunning() } }
    }

    func stopPreview() {
        if recording { stop() }
        q.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    // MARK: recording

    func start(name: String) {
        guard configured, !recording else { return }
        do { folder = try CaptureStore.shared.newCapture(name: name) } catch { message = error.localizedDescription; return }
        guard let folder else { return }
        let rig = folder.appendingPathComponent("rig")
        try? FileManager.default.createDirectory(at: rig, withIntermediateDirectories: true)
        UIApplication.shared.isIdleTimerDisabled = true
        q.async {
            self.log = CaptureLog(folder)
            self.log?("rig start: \(self.status), system pressure cost \(self.session.systemPressureCost)")
            self.wideJSON = AppendFile(rig.appendingPathComponent("wide.jsonl"), label: "wide")
            self.ultraJSON = AppendFile(rig.appendingPathComponent("ultrawide.jsonl"), label: "ultra")
            self.depthWriter = self.hasDepth ? DepthStreamWriter(url: rig.appendingPathComponent("depth.bin")) : nil
            self.wi = 0
            self.ui = 0
            self.writeCalibration(rig)
            self.writeMeta(final: false)
            self.uq.sync { self.ultraWriter = nil }
            self.wideWriter = nil
            self.motionFile = AppendFile(rig.appendingPathComponent("motion.jsonl"), label: "motion")   // last: arms the handlers
            self.startMotion()
            DispatchQueue.main.async { self.recording = true }
        }
    }

    func stop() {
        guard recording else { return }
        recording = false
        motion.stopDeviceMotionUpdates()
        q.async {
            // clearing motionFile stops both capture handlers (recordingFlag); uq.sync drains the ultra-wide one
            let mf = self.motionFile
            self.motionFile = nil
            let g = DispatchGroup()
            let uw: VideoWriter? = self.uq.sync { let w = self.ultraWriter; self.ultraWriter = nil; return w }
            for w in [self.wideWriter, uw].compactMap({ $0 }) { g.enter(); w.finish { g.leave() } }
            self.wideWriter = nil
            g.notify(queue: self.q) {
                self.wideJSON?.close()
                self.ultraJSON?.close()
                mf?.close()
                self.depthWriter?.close()
                self.writeMeta(final: true)
                self.log?("rig stop: wide \(self.wi), ultra \(self.ui), depth \(self.depthWriter?.count ?? 0)")
                self.log?.close()
                CaptureStore.shared.refresh()
                DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
            }
        }
    }

    // MARK: delegates

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer, didOutput c: AVCaptureSynchronizedDataCollection) {
        guard let v = c.synchronizedData(for: wideOut) as? AVCaptureSynchronizedSampleBufferData, !v.sampleBufferWasDropped else { return }
        var depth: AVDepthData?
        if let d = c.synchronizedData(for: depthOut) as? AVCaptureSynchronizedDepthData, !d.depthDataWasDropped { depth = d.depthData }
        handleWide(v.sampleBuffer, depth: depth)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === wideOut { handleWide(sb, depth: nil) } else if output === ultraOut { handleUltra(sb) }
    }

    private func handleWide(_ sb: CMSampleBuffer, depth: AVDepthData?) {
        guard wideJSON != nil, recordingFlag, let folder, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        if wideWriter == nil {
            wideWriter = try? VideoWriter(url: folder.appendingPathComponent("rig/wide.mov"), width: CVPixelBufferGetWidth(px),
                                          height: CVPixelBufferGetHeight(px), fps: 30, bitsPerPixel: settings.videoQuality.bitsPerPixel)
        }
        guard let w = wideWriter, w.append(px, time: t) else { return }
        let i = wi
        wi += 1
        var d = false
        if let depth, let dw = depthWriter {
            let conv = depth.depthDataType == kCVPixelFormatType_DepthFloat32 ? depth : depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
            if let f = DepthFrame(depth: conv.depthDataMap, confidence: nil) { dw.write(index: i, t: t, frame: f); d = true }
        }
        wideJSON?.append(line(i: i, t: t, sb: sb, w: CVPixelBufferGetWidth(px), h: CVPixelBufferGetHeight(px), depth: d))
        publishCounts()
    }

    private func handleUltra(_ sb: CMSampleBuffer) {
        guard ultraJSON != nil, recordingFlag, let folder, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        if ultraWriter == nil {
            ultraWriter = try? VideoWriter(url: folder.appendingPathComponent("rig/ultrawide.mov"), width: CVPixelBufferGetWidth(px),
                                           height: CVPixelBufferGetHeight(px), fps: 30, bitsPerPixel: settings.videoQuality.bitsPerPixel)
        }
        guard let w = ultraWriter, w.append(px, time: t) else { return }
        let i = ui
        ui += 1
        ultraJSON?.append(line(i: i, t: t, sb: sb, w: CVPixelBufferGetWidth(px), h: CVPixelBufferGetHeight(px), depth: false))
    }

    /// Recording flag mirrored for the capture queues (set/cleared with the files).
    private var recordingFlag: Bool { motionFile != nil }

    private func line(i: Int, t: Double, sb: CMSampleBuffer, w: Int, h: Int, depth: Bool) -> String {
        var s = "{\"i\":\(i),\"t\":\(fmt(t, 6)),\"w\":\(w),\"h\":\(h)"
        if let k = RigRecorder.intrinsics(sb) { s += ",\"K\":\(fmtArray(k, 3))" }
        if let att = CMGetAttachment(sb, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? [String: Any] {
            if let e = att[kCGImagePropertyExifExposureTime as String] as? Double { s += ",\"exp\":\(fmt(e, 7))" }
            if let iso = (att[kCGImagePropertyExifISOSpeedRatings as String] as? [Double])?.first { s += ",\"iso\":\(fmt(iso, 0))" }
        }
        return s + ",\"d\":\(depth)}\n"
    }

    static func intrinsics(_ sb: CMSampleBuffer) -> [Double]? {
        guard let d = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
              d.count >= MemoryLayout<matrix_float3x3>.size else { return nil }
        let m = d.withUnsafeBytes { $0.load(as: matrix_float3x3.self) }
        return [Double(m.columns.0.x), Double(m.columns.1.y), Double(m.columns.2.x), Double(m.columns.2.y)]
    }

    private func publishCounts() {
        guard Date().timeIntervalSince(lastPublish) > 0.25 else { return }
        lastPublish = Date()
        let c = (wi, ui, depthWriter?.count ?? 0)
        DispatchQueue.main.async { self.counts = c }
    }

    // MARK: files

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.01
        motion.startDeviceMotionUpdates(using: .xArbitraryCorrectedZVertical, to: OperationQueue()) { [weak self] m, _ in
            guard let self, let m else { return }
            let q = m.attitude.quaternion
            self.motionFile?.append("{\"t\":\(fmt(m.timestamp, 5)),\"q\":[\(fmt(q.x, 6)),\(fmt(q.y, 6)),\(fmt(q.z, 6)),\(fmt(q.w, 6))],\"g\":[\(fmt(m.gravity.x, 5)),\(fmt(m.gravity.y, 5)),\(fmt(m.gravity.z, 5))],\"rot\":[\(fmt(m.rotationRate.x, 4)),\(fmt(m.rotationRate.y, 4)),\(fmt(m.rotationRate.z, 4))],\"acc\":[\(fmt(m.userAcceleration.x, 4)),\(fmt(m.userAcceleration.y, 4)),\(fmt(m.userAcceleration.z, 4))]}\n")
        }
    }

    private func writeCalibration(_ rig: URL) {
        var cal: [String: Any] = ["note": "extrinsic: 4x3 column-major matrix from AVCaptureDevice.extrinsicMatrix(from: ultrawide, to: wide); translation in millimetres"]
        if let w = wideDev { cal["wide"] = ["device": w.deviceType.rawValue, "name": w.localizedName] }
        if let u = ultraDev { cal["ultrawide"] = ["device": u.deviceType.rawValue, "name": u.localizedName] }
        if let w = wideDev, let u = ultraDev, let d = AVCaptureDevice.extrinsicMatrix(from: u, to: w), d.count >= 48 {
            let m: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(12)) }
            cal["extrinsic_ultrawide_to_wide"] = m.map { Double($0) }
        } else {
            log?("extrinsics unavailable; the PC will estimate the rig")
        }
        if let d = try? JSONSerialization.data(withJSONObject: cal, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: rig.appendingPathComponent("calibration.json"))
        }
    }

    private func writeMeta(final: Bool) {
        guard let folder else { return }
        var meta: [String: Any] = [
            "format": "strata-capture", "version": 1, "mode": "rig", "app": AppInfo.version,
            "device": ARRecorder.deviceId(), "os": "iOS \(UIDevice.current.systemVersion)",
            "name": folder.lastPathComponent, "settings": settings.asJSONObject, "rig": status,
        ]
        if final { meta["wide_frames"] = wi; meta["ultrawide_frames"] = ui; meta["finished"] = true }
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: folder.appendingPathComponent("capture.json"), options: .atomic)
        }
    }

    private func post(status s: String) { DispatchQueue.main.async { self.status = s } }
}

struct RigError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}
