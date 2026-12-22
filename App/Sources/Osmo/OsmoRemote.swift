import CoreBluetooth
import Foundation
import StrataCore

/// Bluetooth remote control for a DJI Osmo 360 (DJI's documented R SDK protocol, see OsmoProtocol).
/// Everything runs on the main queue: traffic is a few small packets a second.
final class OsmoRemote: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    enum Link: Equatable {
        case off(String)            // Bluetooth unavailable: why
        case searching
        case connecting
        case pairing(String?)       // code to confirm on the camera (nil = it should know this phone)
        case ready
        case failed(String)
    }

    struct Found: Identifiable, Equatable { let id: UUID; let name: String }

    @Published private(set) var link: Link = .searching
    @Published private(set) var found: [Found] = []
    @Published private(set) var status: OsmoStatus?
    @Published private(set) var modeName: String?
    @Published private(set) var cameraName: String?

    /// Every status push, and the answer to a shutter press (accepted?).
    var onStatus: ((OsmoStatus) -> Void)?
    var onShutterAnswer: ((Bool) -> Void)?

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var camera: CBPeripheral?
    private var toCamera: CBCharacteristic?
    private var decoder = OsmoProtocol.Decoder()
    private var seq: UInt16 = 0
    private var shutterSeq: UInt16?
    private var statusAt = Date.distantPast
    private var attempt = 0                  // invalidates timeouts of earlier connection attempts
    private var askForCode = false
    private var wanted = false

    private static let service = CBUUID(string: "FFF0")
    private static let notifyID = CBUUID(string: "FFF4")
    private static let writeID = CBUUID(string: "FFF5")
    private static let knownKey = "osmo.camera", addressKey = "osmo.address", pairedKey = "osmo.paired"

    /// The camera recognises a remote by this made-up address, so it has to stay the same.
    private let address: [UInt8] = {
        if let d = UserDefaults.standard.data(forKey: OsmoRemote.addressKey), d.count == 6 { return [UInt8](d) }
        var a = (0..<6).map { _ in UInt8.random(in: 0...255) }
        a[0] = (a[0] & 0xFC) | 0x02          // locally administered, unicast
        UserDefaults.standard.set(Data(a), forKey: OsmoRemote.addressKey)
        return a
    }()

    /// Photo mode, awake, not busy, not overheated, and still talking to us.
    var canShoot: Bool {
        guard link == .ready, let s = status, Date().timeIntervalSince(statusAt) < 4 else { return false }
        return isPhotoMode && !s.isBusy && !s.asleep && s.temperature < 2 && !s.isFull
    }

    var isPhotoMode: Bool {
        guard let s = status else { return false }
        return s.isPhotoMode || (modeName?.uppercased().contains("PHOTO") ?? false)
    }

    // MARK: connection

    /// Asks for Bluetooth permission the first time.
    func open() {
        wanted = true
        if let c = central { if c.state == .poweredOn { search() } } else { central = CBCentralManager(delegate: self, queue: .main) }
    }

    func close() {
        wanted = false
        attempt += 1
        central?.stopScan()
        if let p = camera { central?.cancelPeripheralConnection(p) }
        clearCamera()
    }

    func connect(_ f: Found) {
        guard let p = peripherals[f.id] else { return }
        connect(p)
    }

    /// After a failure or to pick another camera.
    func searchAgain() {
        attempt += 1
        if let p = camera { central?.cancelPeripheralConnection(p) }
        clearCamera()
        UserDefaults.standard.removeObject(forKey: Self.knownKey)
        search()
    }

    private func search() {
        guard let central, central.state == .poweredOn, camera == nil else { return }
        found = []
        link = .searching
        // the camera is recognised by its manufacturer data; it doesn't advertise the service id
        central.scanForPeripherals(withServices: nil, options: nil)
    }

    private func connect(_ p: CBPeripheral) {
        guard let central, central.state == .poweredOn else { return }
        central.stopScan()
        clearCamera()
        camera = p
        cameraName = p.name ?? "Osmo"
        p.delegate = self
        askForCode = UserDefaults.standard.string(forKey: Self.pairedKey) != p.identifier.uuidString
        link = .connecting
        attempt += 1
        central.connect(p, options: nil)
        after(12, while: .connecting) { $0.fail("Couldn't reach the camera. Is it switched on and close by?") }
    }

    private func clearCamera() {
        camera?.delegate = nil
        camera = nil
        toCamera = nil
        status = nil
        modeName = nil
        shutterSeq = nil
        decoder = OsmoProtocol.Decoder()
    }

    private func fail(_ why: String) {
        Diagnostics.log("osmo: \(why)")
        attempt += 1
        if let p = camera { central?.cancelPeripheralConnection(p) }
        clearCamera()
        link = .failed(why)
    }

    /// Runs `body` after `s` seconds if this connection attempt is still in the same step.
    private func after(_ s: Double, while step: Link, _ body: @escaping (OsmoRemote) -> Void) {
        let a = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self, self.attempt == a, self.link == step else { return }
            body(self)
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            if wanted { search() }
        case .poweredOff: attempt += 1; clearCamera(); link = .off("Turn on Bluetooth to control the camera.")
        case .unauthorized: link = .off("Allow Bluetooth for Strata in the Settings app.")
        case .unsupported: link = .off("This device has no Bluetooth LE.")
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        guard camera == nil, let d = ad[CBAdvertisementDataManufacturerDataKey] as? Data,
              OsmoProtocol.isCamera(manufacturerData: [UInt8](d)) else { return }
        peripherals[p.identifier] = p
        let name = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "DJI camera"
        if !found.contains(where: { $0.id == p.identifier }) { found.append(Found(id: p.identifier, name: name)) }
        // the camera used last time connects by itself; a new one waits for a tap
        if UserDefaults.standard.string(forKey: Self.knownKey) == p.identifier.uuidString { connect(p) }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === camera else { return }
        p.discoverServices([Self.service])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p === camera else { return }
        fail("Couldn't connect: \(error?.localizedDescription ?? "unknown reason")")
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p === camera else { return }
        Diagnostics.log("osmo: disconnected (\(error?.localizedDescription ?? "no error"))")
        attempt += 1
        clearCamera()
        // also happens when the camera sleeps or wakes: look for it again
        if wanted { search() }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === camera else { return }
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else { fail("This camera doesn't offer remote control."); return }
        p.discoverCharacteristics([Self.notifyID, Self.writeID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === camera else { return }
        guard let n = s.characteristics?.first(where: { $0.uuid == Self.notifyID }),
              let w = s.characteristics?.first(where: { $0.uuid == Self.writeID }) else { fail("This camera doesn't offer remote control."); return }
        toCamera = w
        p.setNotifyValue(true, for: n)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard p === camera, ch.uuid == Self.notifyID else { return }
        if let error { fail("Couldn't listen to the camera: \(error.localizedDescription)"); return }
        // DJI's demo gives the camera 2 s before the first request
        after(2, while: .connecting) { $0.requestPairing() }
    }

    private func requestPairing() {
        let code = UInt16.random(in: 1000...9999)
        link = .pairing(askForCode ? String(code) : nil)
        send(.connect, type: OsmoProtocol.FrameType.mustReply,
             OsmoProtocol.connectRequest(address: address, ask: askForCode, code: code))
        after(35, while: link) { $0.fail("The camera didn't confirm the connection. Try again and accept it on the camera's screen.") }
    }

    // MARK: traffic

    @discardableResult
    private func send(_ c: OsmoProtocol.Command, type: UInt8, seq s: UInt16? = nil, _ payload: [UInt8]) -> UInt16? {
        guard let camera, let ch = toCamera else { return nil }
        if s == nil { seq &+= 1 }
        let n = s ?? seq
        let quiet = type & 0x1F == 0 && ch.properties.contains(.writeWithoutResponse)
        camera.writeValue(Data(OsmoProtocol.encode(c, type: type, seq: n, payload: payload)), for: ch,
                          type: quiet || !ch.properties.contains(.write) ? .withoutResponse : .withResponse)
        return n
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard p === camera, let d = ch.value else { return }
        for f in decoder.feed([UInt8](d)) { handle(f) }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        if let error { Diagnostics.log("osmo: write failed: \(error.localizedDescription)") }
    }

    private func handle(_ f: OsmoProtocol.Frame) {
        switch f.command {
        case .connect:
            guard let ok = OsmoProtocol.connectVerdict(f) else { return }
            if link == .ready, ok {          // our answer got lost: repeat it
                send(.connect, type: OsmoProtocol.FrameType.answer, seq: f.seq, OsmoProtocol.connectAnswer)
                return
            }
            guard case .pairing = link else { return }
            if ok {
                send(.connect, type: OsmoProtocol.FrameType.answer, seq: f.seq, OsmoProtocol.connectAnswer)
                if let id = camera?.identifier.uuidString {
                    UserDefaults.standard.set(id, forKey: Self.knownKey)
                    UserDefaults.standard.set(id, forKey: Self.pairedKey)
                }
                link = .ready
                Diagnostics.log("osmo: connected to \(cameraName ?? "camera")")
                subscribe()
            } else {
                UserDefaults.standard.removeObject(forKey: Self.pairedKey)      // next time, show a code
                fail("The camera declined. Try again and accept it on the camera's screen.")
            }
        case .status:
            guard let s = OsmoStatus(f.payload) else { return }
            statusAt = Date()
            if s.mode != status?.mode {
                modeName = nil
                Diagnostics.log(String(format: "osmo: camera mode 0x%02X", Int(s.mode)))
            }
            if s != status { status = s }
            onStatus?(s)
        case .modeName:
            if let n = OsmoProtocol.modeName(f.payload), n != modeName { modeName = n }
        case .key:
            guard f.isAnswer, f.seq == shutterSeq else { return }
            shutterSeq = nil
            onShutterAnswer?((f.payload.first ?? 0) == 0)
        case .switchMode:
            if f.isAnswer, let r = f.payload.first, r != 0 { Diagnostics.log("osmo: mode switch refused (\(r))") }
        default: break
        }
    }

    private func subscribe() {
        send(.subscribe, type: OsmoProtocol.FrameType.noReply, OsmoProtocol.subscribeStatus)
        after(3, while: .ready) { if $0.status == nil { $0.subscribe() } }
    }

    // MARK: commands

    /// Presses the shutter. Refused unless the camera is known to be in a photo mode (in a video
    /// mode the same press would start a recording).
    func pressShutter() -> Bool {
        guard canShoot, let n = send(.key, type: OsmoProtocol.FrameType.reply, OsmoProtocol.shutterPress) else { return false }
        shutterSeq = n
        return true
    }

    func switchToPhoto() {
        send(.switchMode, type: OsmoProtocol.FrameType.reply, OsmoProtocol.modeSwitch(OsmoProtocol.panoramicPhoto))
    }
}
