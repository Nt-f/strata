import AVFoundation
import CoreMotion
import Foundation
import StrataCore
import UIKit

enum Lens: String, CaseIterable, Identifiable {
    case ultraWide = "0.5×", wide = "1×", wide2x = "2×", tele = "Tele", lidar = "1× + LiDAR"
    var id: String { rawValue }
    var jsonName: String {
        switch self {
        case .ultraWide: return "ultrawide"
        case .wide: return "wide"
        case .wide2x: return "wide-2x-crop"
        case .tele: return "tele"
        case .lidar: return "wide-lidar"
        }
    }
    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide, .wide2x: return .builtInWideAngleCamera
        case .tele: return .builtInTelephotoCamera
        case .lidar: return .builtInLiDARDepthCamera
        }
    }
}

/// Pro Camera mode: plain AVFoundation on any lens: max-resolution / ProRAW stills with
/// CoreMotion attitude, LiDAR photo depth (on the LiDAR device), interval shooting, and video.
/// No ARKit poses here: COLMAP solves them on the PC.
final class ProCamera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    @Published private(set) var lens: Lens = .wide
    @Published private(set) var available: [Lens] = []
    @Published private(set) var shots = 0
    @Published private(set) var recordingVideo = false
    @Published private(set) var active = false
    @Published private(set) var info = ""
    @Published var message: String?

    var settings = CaptureSettings()
    private let q = DispatchQueue(label: "strata.pro")
    private let photo = AVCapturePhotoOutput()
    private let movie = AVCaptureMovieFileOutput()
    private var input: AVCaptureDeviceInput?
    private var folder: URL?
    private var log: CaptureLog?
    private var jsonl: AppendFile?
    private var motionFile: AppendFile?
    private var depthWriter: DepthStreamWriter?
    private let motion = CMMotionManager()
    private var lastShotAttitude: CMAttitude?
    private var lastShotTime = Date.distantPast
    private var intervalTimer: Timer?
    private var index = 0
    private var videoIndex = 0
    private var pendingMotion: [Int64: (q: [Double], g: [Double])] = [:]
    private let pendingLock = NSLock()

    override init() {
        super.init()
        let all: [Lens] = [.ultraWide, .wide, .wide2x, .tele, .lidar]
        available = all.filter { AVCaptureDevice.default($0.deviceType, for: .video, position: .back) != nil }
    }

    // MARK: session

    func configure(lens: Lens) {
        q.async {
            guard let dev = AVCaptureDevice.default(lens.deviceType, for: .video, position: .back) else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            if let i = self.input { self.session.removeInput(i) }
            guard let inp = try? AVCaptureDeviceInput(device: dev), self.session.canAddInput(inp) else {
                self.session.commitConfiguration()
                self.post("Cannot open \(lens.rawValue) camera")
                return
            }
            self.session.addInput(inp)
            self.input = inp
            if !self.session.outputs.contains(self.photo), self.session.canAddOutput(self.photo) { self.session.addOutput(self.photo) }
            if !self.session.outputs.contains(self.movie), self.session.canAddOutput(self.movie) { self.session.addOutput(self.movie) }
            self.session.commitConfiguration()

            // highest photo resolution the format allows (48 MP on Pro wide cameras)
            let dims = dev.activeFormat.supportedMaxPhotoDimensions
            if self.settings.proMaxResolution, let best = dims.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
                self.photo.maxPhotoDimensions = best
            }
            self.photo.maxPhotoQualityPrioritization = .quality
            self.photo.isAppleProRAWEnabled = self.photo.isAppleProRAWSupported
            let wantDepth = lens == .lidar && self.settings.proLiDARDepth
            self.photo.isDepthDataDeliveryEnabled = wantDepth && self.photo.isDepthDataDeliverySupported
            if lens == .wide2x {
                try? dev.lockForConfiguration()
                dev.videoZoomFactor = min(2, dev.maxAvailableVideoZoomFactor)
                dev.unlockForConfiguration()
            }
            if !self.session.isRunning { self.session.startRunning() }
            let d = self.photo.maxPhotoDimensions
            let txt = "\(lens.rawValue) · \(d.width)×\(d.height)" + (self.photo.isAppleProRAWEnabled ? " · ProRAW" : "")
                + (self.photo.isDepthDataDeliveryEnabled ? " · LiDAR depth" : "")
            DispatchQueue.main.async {
                self.lens = lens
                self.info = txt
            }
        }
    }

    func startSession() { configure(lens: lens) }

    func stopSession() {
        if active { end() }
        q.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    // MARK: capture lifecycle

    func begin(name: String) {
        guard !active else { return }
        do { folder = try CaptureStore.shared.newCapture(name: name) } catch { post(error.localizedDescription); return }
        guard let folder else { return }
        let pro = folder.appendingPathComponent("pro")
        try? FileManager.default.createDirectory(at: pro, withIntermediateDirectories: true)
        log = CaptureLog(folder)
        log?("pro mode start, lens \(lens.jsonName), \(info)")
        jsonl = AppendFile(pro.appendingPathComponent("pro.jsonl"), label: "pro")
        motionFile = AppendFile(pro.appendingPathComponent("motion.jsonl"), label: "motion")
        depthWriter = DepthStreamWriter(url: pro.appendingPathComponent("depth.bin"))
        index = 0
        videoIndex = 0
        writeMeta(final: false)
        startMotion()
        UIApplication.shared.isIdleTimerDisabled = true
        if settings.proIntervalShooting {
            intervalTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.intervalTick() }
        }
        active = true
        shots = 0
    }

    func end() {
        guard active else { return }
        intervalTimer?.invalidate()
        intervalTimer = nil
        if recordingVideo { movie.stopRecording() }
        motion.stopDeviceMotionUpdates()
        active = false
        UIApplication.shared.isIdleTimerDisabled = false
        q.asyncAfter(deadline: .now() + 1.5) {          // let in-flight photos land
            self.writeMeta(final: true)
            self.jsonl?.close()
            self.motionFile?.close()
            self.depthWriter?.close()
            self.log?("pro mode end: \(self.index) photos, \(self.videoIndex) videos")
            self.log?.close()
            CaptureStore.shared.refresh()
        }
    }

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.01
        motion.startDeviceMotionUpdates(using: .xArbitraryCorrectedZVertical, to: OperationQueue()) { [weak self] m, _ in
            guard let self, let m else { return }
            let q = m.attitude.quaternion
            let line = "{\"t\":\(fmt(m.timestamp, 5)),\"q\":[\(fmt(q.x, 6)),\(fmt(q.y, 6)),\(fmt(q.z, 6)),\(fmt(q.w, 6))],\"g\":[\(fmt(m.gravity.x, 5)),\(fmt(m.gravity.y, 5)),\(fmt(m.gravity.z, 5))],\"rot\":[\(fmt(m.rotationRate.x, 4)),\(fmt(m.rotationRate.y, 4)),\(fmt(m.rotationRate.z, 4))],\"acc\":[\(fmt(m.userAcceleration.x, 4)),\(fmt(m.userAcceleration.y, 4)),\(fmt(m.userAcceleration.z, 4))]}\n"
            self.motionFile?.append(line)
        }
    }

    /// Fires when the phone has turned `proIntervalDeg` since the last shot, or after `proIntervalSeconds`
    /// if it is steady.
    private func intervalTick() {
        guard active, let m = motion.deviceMotion else { return }
        let rate = sqrt(m.rotationRate.x * m.rotationRate.x + m.rotationRate.y * m.rotationRate.y + m.rotationRate.z * m.rotationRate.z)
        guard rate < 0.5 else { return }                                 // too fast for a sharp frame
        var turned = Double.infinity
        if let last = lastShotAttitude {
            let a = m.attitude.copy() as! CMAttitude
            a.multiply(byInverseOf: last)
            let q = a.quaternion
            turned = 2 * acos(min(1, abs(q.w))) * 180 / .pi
        }
        let dt = Date().timeIntervalSince(lastShotTime)
        if turned >= settings.proIntervalDeg || dt >= settings.proIntervalSeconds { shoot() }
    }

    func shoot() {
        guard active else { return }
        lastShotAttitude = motion.deviceMotion?.attitude.copy() as? CMAttitude
        lastShotTime = Date()
        let fmtChoice = settings.proPhotoFormat
        let s: AVCapturePhotoSettings
        let rawType = photo.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        switch fmtChoice {
        case .proRAW where rawType != nil:
            s = AVCapturePhotoSettings(rawPixelFormatType: rawType!)
        case .rawPlusHEIC where rawType != nil:
            s = AVCapturePhotoSettings(rawPixelFormatType: rawType!, processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc])
        case .jpeg:
            s = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        default:
            s = photo.availablePhotoCodecTypes.contains(.hevc)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()
        }
        s.maxPhotoDimensions = photo.maxPhotoDimensions
        if rawType == nil || fmtChoice == .heic || fmtChoice == .jpeg {
            s.photoQualityPrioritization = .quality
        }
        s.isDepthDataDeliveryEnabled = photo.isDepthDataDeliveryEnabled
        s.embedsDepthDataInPhoto = false
        if let m = motion.deviceMotion {
            let q = m.attitude.quaternion
            pendingLock.lock()
            pendingMotion[s.uniqueID] = ([q.x, q.y, q.z, q.w], [m.gravity.x, m.gravity.y, m.gravity.z])
            pendingLock.unlock()
        }
        photo.capturePhoto(with: s, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) {
        guard let folder, error == nil, let data = p.fileDataRepresentation() else {
            log?("photo failed: \(error?.localizedDescription ?? "no data")")
            return
        }
        q.async {
            let i = self.index
            self.index += 1
            let ext = p.isRawPhoto ? "dng" : (self.settings.proPhotoFormat == .jpeg ? "jpg" : "heic")
            let file = String(format: "%06d.", i) + ext
            do { try data.write(to: folder.appendingPathComponent("pro").appendingPathComponent(file)) } catch {
                self.log?("write \(file): \(error.localizedDescription)")
                return
            }
            var K: [Double]?
            if let cal = p.cameraCalibrationData {
                let k = cal.intrinsicMatrix, ref = cal.intrinsicMatrixReferenceDimensions
                let w = Double(p.resolvedSettings.photoDimensions.width)
                let s = ref.width > 0 ? w / Double(ref.width) : 1
                K = [Double(k.columns.0.x) * s, Double(k.columns.1.y) * s, Double(k.columns.2.x) * s, Double(k.columns.2.y) * s]
            }
            var hasDepth = false
            if let dd = p.depthData {
                let conv = dd.depthDataType == kCVPixelFormatType_DepthFloat32 ? dd : dd.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
                if let df = DepthFrame(depth: conv.depthDataMap, confidence: nil) {
                    self.depthWriter?.write(index: i, t: p.timestamp.seconds, frame: df)
                    hasDepth = true
                }
            }
            self.pendingLock.lock()
            let mo = self.pendingMotion.removeValue(forKey: p.resolvedSettings.uniqueID)
            self.pendingLock.unlock()
            let dims = p.resolvedSettings.photoDimensions
            let meta = p.metadata["{Exif}"] as? [String: Any]
            let rec = StillRecord(i: i, file: file, t: p.timestamp.seconds, pose: nil, K: K,
                                  w: Int(dims.width), h: Int(dims.height), track: nil,
                                  exposure: meta?["ExposureTime"] as? Double,
                                  iso: (meta?["ISOSpeedRatings"] as? [Double])?.first,
                                  hasDepth: hasDepth, source: "pro", lens: self.lens.jsonName,
                                  attitude: mo?.q, gravity: mo?.g)
            self.jsonl?.append(rec.jsonLine)
            DispatchQueue.main.async { self.shots += 1 }
        }
    }

    // MARK: video

    func toggleVideo() {
        guard active, let folder else { return }
        if movie.isRecording { movie.stopRecording(); return }
        if movie.availableVideoCodecTypes.contains(.hevc), let c = movie.connection(with: .video) {
            movie.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: c)
        }
        let url = folder.appendingPathComponent("pro").appendingPathComponent(String(format: "video_%03d.mov", videoIndex))
        videoIndex += 1
        movie.startRecording(to: url, recordingDelegate: self)
        recordingVideo = true
        log?("video start \(url.lastPathComponent)")
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async { self.recordingVideo = false }
        log?("video end \(url.lastPathComponent) \(error?.localizedDescription ?? "ok")")
    }

    // MARK: misc

    private func writeMeta(final: Bool) {
        guard let folder else { return }
        var meta: [String: Any] = [
            "format": "strata-capture", "version": 1, "mode": "pro", "app": AppInfo.version,
            "device": ARRecorder.deviceId(), "os": "iOS \(UIDevice.current.systemVersion)",
            "name": folder.lastPathComponent, "settings": settings.asJSONObject,
        ]
        if final { meta["photos"] = index; meta["videos"] = videoIndex; meta["finished"] = true }
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: folder.appendingPathComponent("capture.json"), options: .atomic)
        }
    }

    private func post(_ m: String) { DispatchQueue.main.async { self.message = m } }
}
