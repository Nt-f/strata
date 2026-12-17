import AVFoundation
import CoreMotion
import Foundation
import ImageIO
import simd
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
    @Published private(set) var ready = false          // main-thread mirror of `configured`
    private var hasDepth = false
    /// The viewfinder. A multi-cam session never connects a preview layer by itself.
    weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var previewConnected = false
    private var wideInput: AVCaptureDeviceInput?

    private var folder: URL?
    private var log: CaptureLog?
    private var wideWriter: VideoWriter?
    private var ultraWriter: VideoWriter?
    private var wideJSON: AppendFile?
    private var ultraJSON: AppendFile?
    private var armed = false              // capture handlers write only while armed (set/cleared on q)
    private var depthWriter: DepthStreamWriter?
    private var wi = 0, ui = 0
    private let imu = IMULogger()
    private var lastPublish = Date.distantPast

    // MARK: setup

    func configure() {
        guard supported, !configured else { if !supported { status = "Multi-camera capture is not supported on this device" }; return }
        q.async { self.buildSession() }
    }

    /// Picks a (wide-ish, ultra-wide) pair that the device lists as a supported multi-cam set,
    /// preferring the LiDAR depth camera as the "wide" side.
    private func pickDevices() -> (wide: AVCaptureDevice, ultra: AVCaptureDevice)? {
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInLiDARDepthCamera, .builtInWideAngleCamera, .builtInUltraWideCamera],
                                                  mediaType: .video, position: .back)
        let sets = ds.supportedMultiCamDeviceSets
        var desc: [String] = []
        for set in sets {
            let names: [String] = set.map { $0.deviceType.rawValue }.sorted()
            desc.append("[" + names.joined(separator: ", ") + "]")
        }
        Diagnostics.log("rig: multi-cam sets: " + desc.joined(separator: " "))
        for wideType in [AVCaptureDevice.DeviceType.builtInLiDARDepthCamera, .builtInWideAngleCamera] {
            for set in sets {
                if let w = set.first(where: { $0.deviceType == wideType }),
                   let u = set.first(where: { $0.deviceType == .builtInUltraWideCamera }) {
                    return (w, u)
                }
            }
        }
        return nil
    }

    private func buildSession() {
        guard let pair = pickDevices() else {
            post(status: "This device has no supported wide + ultra-wide multi-camera pair")
            Diagnostics.log("rig: no supported wide+ultra pair")
            return
        }
        Diagnostics.logNow("rig: using \(pair.wide.deviceType.rawValue) + \(pair.ultra.deviceType.rawValue)")
        wideDev = pair.wide
        ultraDev = pair.ultra
        let wantDepth = pair.wide.deviceType == .builtInLiDARDepthCamera && settings.rigRecordDepth
        // AVFoundation throws Objective-C exceptions for configurations it rejects: catch them, and
        // fall back to no LiDAR depth, then give up with a message instead of crashing the app.
        var problem = attemptBuild(pair.wide, pair.ultra, depth: wantDepth)
        if let p = problem, wantDepth {
            Diagnostics.logNow("rig: setup with depth failed (\(p)); retrying without LiDAR depth")
            teardown()
            problem = attemptBuild(pair.wide, pair.ultra, depth: false)
        }
        if let p = problem {
            teardown()
            post(status: "Rig setup failed: \(p)")
            Diagnostics.logNow("rig setup failed: \(p)")
            return
        }
        configured = true
        DispatchQueue.main.async { self.ready = true }
        let wd = CMVideoFormatDescriptionGetDimensions(pair.wide.activeFormat.formatDescription)
        let ud = CMVideoFormatDescriptionGetDimensions(pair.ultra.activeFormat.formatDescription)
        post(status: "wide \(wd.width)×\(wd.height)\(hasDepth ? " + LiDAR" : "") · ultra \(ud.width)×\(ud.height) · cost \(String(format: "%.2f", session.hardwareCost))")
        Diagnostics.logNow("rig: configured (depth \(hasDepth))")
    }

    /// One configuration attempt. Returns what went wrong, or nil on success.
    private func attemptBuild(_ wide: AVCaptureDevice, _ ultra: AVCaptureDevice, depth wantDepth: Bool) -> String? {
        var failure: String?
        let exception = StrataCatchException {
            self.session.beginConfiguration()
            do {
                try self.configureSession(wide, ultra, depth: wantDepth)
            } catch {
                failure = error.localizedDescription
            }
            self.session.commitConfiguration()
        }
        return exception ?? failure
    }

    private func configureSession(_ wide: AVCaptureDevice, _ ultra: AVCaptureDevice, depth wantDepth: Bool) throws {
        Diagnostics.logNow("rig: formats (depth \(wantDepth))")
        try pickFormat(wide, maxWidth: 1920, depth: wantDepth)
        try pickFormat(ultra, maxWidth: 1920, depth: false)
        Diagnostics.logNow("rig: inputs")
        let wIn = try AVCaptureDeviceInput(device: wide)
        let uIn = try AVCaptureDeviceInput(device: ultra)
        guard session.canAddInput(wIn), session.canAddInput(uIn) else { throw RigError("cannot add camera inputs") }
        session.addInputWithNoConnections(wIn)
        session.addInputWithNoConnections(uIn)
        Diagnostics.logNow("rig: outputs")
        for o in [wideOut, ultraOut] {
            o.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            o.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(o) else { throw RigError("cannot add video output") }
            session.addOutputWithNoConnections(o)
        }
        Diagnostics.logNow("rig: connections")
        try connect(wIn, wide, .video, to: wideOut)
        try connect(uIn, ultra, .video, to: ultraOut)
        wideInput = wIn
        Diagnostics.logNow("rig: preview")
        connectPreview(wIn, wide)
        hasDepth = false
        if wantDepth, session.canAddOutput(depthOut) {
            Diagnostics.logNow("rig: depth output")
            session.addOutputWithNoConnections(depthOut)
            depthOut.isFilteringEnabled = false
            depthOut.alwaysDiscardsLateDepthData = true
            if (try? connect(wIn, wide, .depthData, to: depthOut)) != nil { hasDepth = true }
        }
        if hasDepth {
            sync = AVCaptureDataOutputSynchronizer(dataOutputs: [wideOut, depthOut])
            sync?.setDelegate(self, queue: q)
        } else {
            sync = nil
            wideOut.setSampleBufferDelegate(self, queue: q)
        }
        ultraOut.setSampleBufferDelegate(self, queue: uq)
        // hardwareCost is only meaningful once inputs and connections exist: step formats down until it fits
        for maxW in [1440, 1280, 960, 640] where session.hardwareCost > 1.0 {
            Diagnostics.logNow(String(format: "rig: hardware cost %.2f, trying %d px", session.hardwareCost, maxW))
            try pickFormat(wide, maxWidth: maxW, depth: hasDepth)
            try pickFormat(ultra, maxWidth: maxW, depth: false)
        }
        if session.hardwareCost > 1.0 { throw RigError(String(format: "multi-camera hardware cost %.2f > 1 even at 640 px", session.hardwareCost)) }
    }

    /// Removes everything from the session (after a failed attempt).
    private func teardown() {
        let e = StrataCatchException {
            self.session.beginConfiguration()
            for c in self.session.connections { self.session.removeConnection(c) }
            for i in self.session.inputs { self.session.removeInput(i) }
            for o in self.session.outputs { self.session.removeOutput(o) }
            self.session.commitConfiguration()
        }
        if let e { Diagnostics.logNow("rig: teardown: \(e)") }
        sync = nil
        hasDepth = false
        wideInput = nil
        previewConnected = false
    }

    private func connectPreview(_ input: AVCaptureDeviceInput, _ dev: AVCaptureDevice) {
        guard let layer = DispatchQueue.main.sync(execute: { () -> AVCaptureVideoPreviewLayer? in
            guard let l = self.previewLayer else { return nil }
            if let e = StrataCatchException({ l.setSessionWithNoConnection(self.session) }) {
                Diagnostics.logNow("rig: preview layer: \(e)")
                return nil
            }
            return l
        }) else { Diagnostics.log("rig: no preview layer yet"); return }
        guard let port = input.ports(for: .video, sourceDeviceType: dev.deviceType, sourceDevicePosition: .back).first else { return }
        let c = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        if session.canAddConnection(c) { session.addConnection(c); previewConnected = true } else { Diagnostics.log("rig: cannot connect preview") }
    }

    private func pickFormat(_ dev: AVCaptureDevice, maxWidth: Int, depth: Bool) throws {
        let fmts = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return f.isMultiCamSupported && Int(d.width) <= maxWidth
                && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
                && (!depth || !f.supportedDepthDataFormats.isEmpty)
        }
        guard let best = fmts.max(by: { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription), db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }) else { throw RigError("no multi-cam format ≤ \(maxWidth) for \(dev.localizedName)") }
        try dev.lockForConfiguration()
        dev.activeFormat = best
        if best.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
            dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        }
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
        q.async {
            guard self.configured else { return }
            // the preview view can appear after the session was built: connect it late
            if !self.previewConnected, let wIn = self.wideInput, let dev = self.wideDev {
                if let e = StrataCatchException({
                    self.session.beginConfiguration()
                    self.connectPreview(wIn, dev)
                    self.session.commitConfiguration()
                }) { Diagnostics.logNow("rig: late preview: \(e)") }
            }
            Diagnostics.logNow("rig: starting session")
            if !self.session.isRunning {
                if let e = StrataCatchException({ self.session.startRunning() }) {
                    Diagnostics.logNow("rig: start failed: \(e)")
                    self.post(status: "Rig could not start: \(e)")
                    DispatchQueue.main.async { self.ready = false }
                    return
                }
            }
            Diagnostics.log("rig: running \(self.session.isRunning), preview \(self.previewConnected)")
        }
    }

    func stopPreview() {
        if recording { stop() }
        q.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    // MARK: recording

    func start(name: String) {
        guard !recording else { return }
        guard ready else {
            message = status.isEmpty ? "Cameras not ready yet" : status
            return
        }
        do { folder = try CaptureStore.shared.newCapture(name: name) } catch { message = error.localizedDescription; return }
        guard let folder else { return }
        let rig = folder.appendingPathComponent("rig")
        try? FileManager.default.createDirectory(at: rig, withIntermediateDirectories: true)
        UIApplication.shared.isIdleTimerDisabled = true
        q.async {
            self.log = CaptureLog(folder)
            self.log?.write("rig start: \(self.status), system pressure cost \(self.session.systemPressureCost)")
            self.wideJSON = AppendFile(rig.appendingPathComponent("wide.jsonl"), label: "wide")
            self.ultraJSON = AppendFile(rig.appendingPathComponent("ultrawide.jsonl"), label: "ultra")
            self.depthWriter = self.hasDepth ? DepthStreamWriter(url: rig.appendingPathComponent("depth.bin")) : nil
            self.wi = 0
            self.ui = 0
            self.writeCalibration(rig)
            self.writeMeta(final: false)
            self.uq.sync { self.ultraWriter = nil }
            self.wideWriter = nil
            self.imu.start(url: rig.appendingPathComponent("imu.bin"))
            self.armed = true                                    // last: arms the capture handlers
            DispatchQueue.main.async { self.recording = true }
        }
    }

    func stop() {
        guard recording else { return }
        recording = false
        q.async {
            // disarming stops both capture handlers; uq.sync drains the ultra-wide one
            self.armed = false
            let imuSummary = self.imu.stop()
            let g = DispatchGroup()
            let uw: VideoWriter? = self.uq.sync { let w = self.ultraWriter; self.ultraWriter = nil; return w }
            for w in [self.wideWriter, uw].compactMap({ $0 }) { g.enter(); w.finish { g.leave() } }
            self.wideWriter = nil
            g.notify(queue: self.q) {
                self.wideJSON?.close()
                self.ultraJSON?.close()
                self.log?.write(imuSummary)
                self.depthWriter?.close()
                self.writeMeta(final: true)
                self.log?.write("rig stop: wide \(self.wi), ultra \(self.ui), depth \(self.depthWriter?.count ?? 0)")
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
    private var recordingFlag: Bool { armed }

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

    private func writeCalibration(_ rig: URL) {
        var cal: [String: Any] = ["note": "extrinsic: 4x3 column-major matrix from AVCaptureDevice.extrinsicMatrix(from: ultrawide, to: wide); translation in millimetres"]
        if let w = wideDev { cal["wide"] = ["device": w.deviceType.rawValue, "name": w.localizedName] }
        if let u = ultraDev { cal["ultrawide"] = ["device": u.deviceType.rawValue, "name": u.localizedName] }
        if let w = wideDev, let u = ultraDev, let d = AVCaptureDevice.extrinsicMatrix(from: u, to: w), d.count >= 48 {
            let m: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(12)) }
            cal["extrinsic_ultrawide_to_wide"] = m.map { Double($0) }
        } else {
            log?.write("extrinsics unavailable; the PC will estimate the rig")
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
        CaptureStore.shared.decorate(&meta, folder: folder)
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
