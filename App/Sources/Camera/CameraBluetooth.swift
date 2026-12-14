import CoreBluetooth
import Foundation
import GRKit
import UIKit

/// Bluetooth side of the GR IV: pairing, waking the camera, turning its Wi-Fi on, and the
/// Custom 1–3 Image Control slots.
///
/// UUIDs and sequences: jeph/gr-photo research/protocol/ble.md and power-on-grworld.md (GR WORLD
/// 2.0.0 static analysis, checked on a GR IV HDF fw 1.20). Every custom characteristic needs a
/// bonded, encrypted link; on iOS the first encrypted read starts the system pairing dialog, and
/// the camera must be showing MENU → Bluetooth → Pairing → Execute Pairing at that moment.
///
/// All CoreBluetooth callbacks arrive on the main queue, so the whole class is main-actor bound.
@MainActor
final class CameraBluetooth: NSObject, ObservableObject {
    enum BLEError: LocalizedError, Equatable {
        case bluetoothOff, unauthorized, notPaired, timeout(String), disconnected
        case missing(String), failed(String), valueTooLong(Int, Int)

        var errorDescription: String? {
            switch self {
            case .bluetoothOff: return "Bluetooth is off."
            case .unauthorized: return "Bluetooth access is off for GR Import in Settings."
            case .notPaired: return "No camera is paired yet."
            case .timeout(let what): return "The camera didn't answer (\(what))."
            case .disconnected: return "The Bluetooth link to the camera dropped."
            case .missing(let what): return "The camera doesn't offer \(what)."
            case .failed(let m): return m
            case .valueTooLong(let n, let max):
                return "Bluetooth can only send \(max) bytes at once here; the look needs \(n)."
            }
        }

        /// The link went away under the operation (or before it: its characteristics are gone).
        var isLinkDrop: Bool {
            switch self {
            case .disconnected, .missing: return true
            default: return false
            }
        }

        var isTimeout: Bool {
            if case .timeout = self { return true }
            return false
        }
    }

    struct Discovered: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    struct WLANCredentials: Equatable {
        var ssid: String
        var passphrase: String
    }

    // MARK: UUIDs

    enum UUIDs {
        static let cameraInfoService = CBUUID(string: "9A5ED1C5-74CC-4C50-B5B6-66A48E7CCFF1")
        static let cameraControlService = CBUUID(string: CustomSlot.serviceUUID)
        static let cameraStateService = CBUUID(string: "4B445988-CAA0-4DD3-941D-37B4F52ACA86")
        static let wlanService = CBUUID(string: "F37F568F-9071-445D-A938-5441F2E82399")
        static let registrationService = CBUUID(string: "0F291746-0C80-4726-87A7-3C501FD3B4B6")

        static let modelNumber = CBUUID(string: "35FE6272-6AA5-44D9-88E1-F09427F51A71")
        static let serialNumber = CBUUID(string: "0D2FC4D5-5CB3-4CDE-B519-445E599957D8")
        static let firmware = CBUUID(string: "B4EB8905-7411-40A6-A367-2834C2157EA7")

        static let operationMode = CBUUID(string: "1452335A-EC7F-4877-B8AB-0F72E18BB295")
        static let cameraPower = CBUUID(string: "B58CE84C-0666-4DE9-BEC8-2D27B27B3211")
        static let battery = CBUUID(string: "875FC41D-4980-434C-A653-FD4A4D4410C4")

        static let wlanOnOff = CBUUID(string: "9111CDD0-9F01-45C4-A2D4-E09E8FB0424D")
        static let wlanSSID = CBUUID(string: "90638E5A-E77D-409D-B550-78F7E1CA5AB4")
        static let wlanPassphrase = CBUUID(string: "0F38279C-FE9E-461B-8596-81287E8C9A81")

        static let clientName = CBUUID(string: "FE3A32F8-A189-42DE-A391-BC81AE4DAA76")

        static let services: [CBUUID] = [cameraInfoService, cameraControlService, cameraStateService,
                                         wlanService, registrationService]
    }

    private static let pairedIDKey = "pairedCameraPeripheralID"
    private static let pairedNameKey = "pairedCameraName"

    // MARK: State

    @Published private(set) var managerState: CBManagerState = .unknown
    @Published private(set) var discovered: [Discovered] = []
    @Published private(set) var isScanning = false
    @Published private(set) var pairedID: UUID? = nil
    @Published private(set) var pairedName: String? = nil
    @Published private(set) var isLinked = false

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var scanned: [UUID: CBPeripheral] = [:]
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var servicesLeft = 0

    private var poweredOnWaiters: [(Result<Void, Error>) -> Void] = []
    private var connectWaiters: [(Result<Void, Error>) -> Void] = []
    private var discoveryWaiters: [(Result<Void, Error>) -> Void] = []
    private var readWaiters: [CBUUID: [(Result<Data, Error>) -> Void]] = [:]
    private var writeWaiters: [CBUUID: [(Result<Void, Error>) -> Void]] = [:]

    var isPaired: Bool { pairedID != nil }

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        if let s = defaults.string(forKey: Self.pairedIDKey) { pairedID = UUID(uuidString: s) }
        pairedName = defaults.string(forKey: Self.pairedNameKey)
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    // MARK: Pairing

    func startScan() {
        discovered = []
        scanned = [:]
        guard managerState == .poweredOn else { return }
        isScanning = true
        // The camera advertises Camera Information while on (ble.md, "Identifying a camera").
        central.scanForPeripherals(withServices: [UUIDs.cameraInfoService, UUIDs.registrationService],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScan() {
        if central.isScanning { central.stopScan() }
        isScanning = false
    }

    /// Connects to a camera found by `startScan`, bonds (the first encrypted read makes iOS show the
    /// pairing code; the user also presses OK on the camera), registers the phone's name and
    /// remembers the camera.
    func pair(with id: UUID) async throws {
        stopScan()
        guard let p = scanned[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            throw BLEError.notPaired
        }
        try await link(p, attempts: 2)
        // Reading a custom characteristic needs encryption, which triggers pairing. Give the user
        // time to compare the code and press OK on the camera.
        let model = try await read(UUIDs.modelNumber, timeout: 90)
        let name = String(decoding: model.prefix { $0 != 0 }, as: UTF8.self)
        try? await write(UUIDs.clientName, value: Data(Self.phoneName().utf8))
        pairedID = p.identifier
        pairedName = name.isEmpty ? "GR" : name
        UserDefaults.standard.set(p.identifier.uuidString, forKey: Self.pairedIDKey)
        UserDefaults.standard.set(pairedName, forKey: Self.pairedNameKey)
    }

    func forget() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        pairedID = nil
        pairedName = nil
        UserDefaults.standard.removeObject(forKey: Self.pairedIDKey)
        UserDefaults.standard.removeObject(forKey: Self.pairedNameKey)
    }

    /// Phone name for the camera's paired-devices list: printable ASCII, at most 32 characters.
    static func phoneName() -> String {
        let raw = UIDevice.current.name
        let cleaned = String(raw.unicodeScalars.map { (0x20...0x7E).contains($0.value) ? Character($0) : "?" })
        let trimmed = String(cleaned.prefix(32)).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "iPhone" : trimmed
    }

    // MARK: Wake + Wi-Fi

    /// Connects to the paired camera (waking it if it's off), turns its Wi-Fi on and returns the
    /// credentials to join. Order follows GR WORLD's Import path: WLAN on first, then the
    /// Operation Mode check (power-on-grworld.md §7).
    func wakeAndEnableWiFi() async throws -> WLANCredentials {
        // `link` only retries drops during connect and discovery. A waking camera can also drop
        // the link during the reads and writes below; that is part of the wake, not a failure
        // (power-on-grworld.md §3), so link again and start over.
        var attempt = 0
        while true {
            do {
                return try await wakeAndEnableWiFiOnce()
            } catch let error as BLEError where attempt < 2 && error.isLinkDrop {
                attempt += 1
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func wakeAndEnableWiFiOnce() async throws -> WLANCredentials {
        try await connectPaired()
        let ssidData = try await read(UUIDs.wlanSSID)
        let passData = try await read(UUIDs.wlanPassphrase)
        let ssid = Self.string(ssidData)
        let pass = Self.string(passData)
        try await write(UUIDs.wlanOnOff, value: Data([0x01]))
        var mode: Data?
        do {
            mode = try await read(UUIDs.operationMode)
        } catch {
            // A drop here would silently skip the power-on below and leave an off camera off
            // (its Wi-Fi never comes up); start over instead.
            if Task.isCancelled { throw error }
            if !isLinked { throw BLEError.disconnected }
        }
        if mode?.first == 0x02 {
            // 02 = bleStartup (camera off). 01 = playback wakes it without extending the lens.
            try? await write(UUIDs.operationMode, value: Data([0x01]))
        }
        return WLANCredentials(ssid: ssid, passphrase: pass)
    }

    /// Turns the camera's Wi-Fi off again (it stays reachable over Bluetooth).
    func disableWiFi() async {
        guard isLinked else { return }
        try? await write(UUIDs.wlanOnOff, value: Data([0x00]))
    }

    func batteryLevel() async -> Int? {
        guard let d = try? await read(UUIDs.battery), let b = d.first else { return nil }
        return Int(Int8(bitPattern: b))
    }

    // MARK: Custom slots

    func readSlot(_ slot: CustomSlot) async throws -> ImageControlLook {
        try await withSlotLink {
            let nameData = try await read(CBUUID(string: slot.nameUUID))
            let blob = try await read(CBUUID(string: slot.dataUUID))
            return try ImageControlLook.decode(blob, name: ImageControlLook.decodeName(nameData))
        }
    }

    /// Writes a look into a Custom slot and reads it back to confirm the camera kept it.
    /// Returns the look as the camera now reports it.
    @discardableResult
    func writeSlot(_ slot: CustomSlot, look: ImageControlLook) async throws -> ImageControlLook {
        let blob = try look.encode()
        let name = try look.encodedName()
        return try await withSlotLink {
            let dataID = CBUUID(string: slot.dataUUID)
            let nameID = CBUUID(string: slot.nameUUID)
            // Read first: confirms the link is encrypted and keeps byte 1 as the camera wrote it.
            let current = try await read(dataID)
            var toWrite = look
            if current.count > 1 { toWrite.reserved = current[1] }
            let finalBlob = try current.count > 1 ? toWrite.encode() : blob
            try await write(dataID, value: finalBlob)
            try await write(nameID, value: name)
            let back = try await read(dataID)
            // Compare what the look means (base + every parameter value), not raw bytes: the camera
            // re-encodes the record on read, e.g. a GR IV Monochrome reports format version 2 for
            // what we wrote as version 1 (image-control.md §6, "Which looks are the same").
            let decoded = try? ImageControlLook.decode(back)
            guard let stored = decoded, stored.base == toWrite.base,
                  toWrite.base.parameters.allSatisfy({ stored.values[$0] == toWrite.value($0) }) else {
                throw BLEError.failed("The camera didn't keep the new look. Is it in a menu? Close the menu and try again.")
            }
            let backName = ImageControlLook.decodeName((try? await read(nameID)) ?? name)
            return try ImageControlLook.decode(back, name: backName)
        }
    }

    /// Links for a slot operation. The slots are served by the camera's main firmware, not the
    /// Bluetooth-only state of a camera that is off, so an off camera is turned on first, into
    /// playback (lens stays in); a camera that is on keeps its mode (image-control.md §6).
    /// Returns true when it turned the camera on.
    private func linkForSlots() async throws -> Bool {
        try await connectPaired()
        guard let mode = try? await read(UUIDs.operationMode), mode.first == 0x02 else { return false }
        return (try? await write(UUIDs.operationMode, value: Data([0x01]))) != nil
    }

    /// Runs a slot operation, linking again and retrying while a camera that was just turned on
    /// boots: its link can drop during the wake, and its main firmware needs a moment to answer
    /// (until then a slot read or write can also fail with an ATT error). Other errors on a camera
    /// that was already on are not retried: an encryption failure must not be repeated.
    private func withSlotLink<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        var woke = false
        while true {
            do {
                if try await linkForSlots() { woke = true }
                return try await operation()
            } catch let error as BLEError where attempt < 3 && (error.isLinkDrop || error.isTimeout || woke) {
                attempt += 1
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    // MARK: Link plumbing

    private func connectPaired() async throws {
        guard let id = pairedID else { throw BLEError.notPaired }
        if let p = peripheral, p.identifier == id, p.state == .connected, !characteristics.isEmpty { return }
        try await waitPoweredOn()
        guard let p = central.retrievePeripherals(withIdentifiers: [id]).first else { throw BLEError.notPaired }
        // An off camera drops the first link ~5.5 s in while it wakes; reconnect at once.
        try await link(p, attempts: 3)
    }

    private func link(_ p: CBPeripheral, attempts: Int) async throws {
        try await waitPoweredOn()
        peripheral = p
        p.delegate = self
        var lastError: Error = BLEError.disconnected
        for attempt in 0..<attempts {
            do {
                if p.state != .connected {
                    let _: Void = try await waitFor(35, "connect") { done in
                        self.connectWaiters.append(done)
                        self.central.connect(p, options: nil)
                    }
                }
                characteristics = [:]
                let _: Void = try await waitFor(15, "service discovery") { done in
                    self.discoveryWaiters.append(done)
                    p.discoverServices(UUIDs.services)
                }
                isLinked = true
                return
            } catch {
                if Task.isCancelled { throw error }
                lastError = error
                if attempt + 1 < attempts { try? await Task.sleep(nanoseconds: 300_000_000) }
            }
        }
        throw lastError
    }

    private func waitPoweredOn() async throws {
        switch managerState {
        case .poweredOn: return
        case .unauthorized: throw BLEError.unauthorized
        case .poweredOff: throw BLEError.bluetoothOff
        default:
            let _: Void = try await waitFor(5, "Bluetooth") { done in self.poweredOnWaiters.append(done) }
        }
    }

    func read(_ uuid: CBUUID, timeout: TimeInterval = 10) async throws -> Data {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BLEError.missing(uuid.uuidString) }
        return try await waitFor(timeout, "read") { done in
            self.readWaiters[uuid, default: []].append(done)
            p.readValue(for: c)
        }
    }

    func write(_ uuid: CBUUID, value: Data) async throws {
        guard let p = peripheral, let c = characteristics[uuid] else { throw BLEError.missing(uuid.uuidString) }
        let max = p.maximumWriteValueLength(for: .withResponse)
        guard value.count <= max else { throw BLEError.valueTooLong(value.count, max) }
        let _: Void = try await waitFor(10, "write") { done in
            self.writeWaiters[uuid, default: []].append(done)
            p.writeValue(value, for: c, type: .withResponse)
        }
    }

    /// Bridges a callback-style operation to async with a timeout. Everything runs on the main
    /// actor, so the one-shot flag needs no lock. Cancelling the calling task ends the wait at
    /// once (pausing an import, or Disconnect, while a wake is still connecting).
    private func waitFor<T>(_ timeout: TimeInterval, _ label: String,
                            _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let cancel = CancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                let once = OneShot()
                let finish: (Result<T, Error>) -> Void = { result in
                    guard once.fire() else { return }
                    cont.resume(with: result)
                }
                cancel.action = { finish(.failure(CancellationError())) }
                start(finish)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    finish(.failure(BLEError.timeout(label)))
                }
            }
        } onCancel: {
            // Any thread: hop to main, where `finish` lives. That runs after the body above has
            // set `action`, also when the task was cancelled before the wait began.
            DispatchQueue.main.async { cancel.fire() }
        }
    }

    private func failAll(_ error: Error) {
        let c = connectWaiters; connectWaiters = []
        let d = discoveryWaiters; discoveryWaiters = []
        let r = readWaiters; readWaiters = [:]
        let w = writeWaiters; writeWaiters = [:]
        c.forEach { $0(.failure(error)) }
        d.forEach { $0(.failure(error)) }
        r.values.forEach { list in list.forEach { $0(.failure(error)) } }
        w.values.forEach { list in list.forEach { $0(.failure(error)) } }
    }

    static func string(_ d: Data) -> String {
        String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func describe(_ error: Error?) -> Error {
        guard let error else { return BLEError.failed("Unknown Bluetooth error") }
        let ns = error as NSError
        if ns.domain == CBATTErrorDomain,
           ns.code == CBATTError.insufficientAuthentication.rawValue || ns.code == CBATTError.insufficientEncryption.rawValue {
            return BLEError.failed("The camera refused: pairing isn't complete. Pair again from Settings.")
        }
        if ns.domain == CBErrorDomain, ns.code == CBError.peerRemovedPairingInformation.rawValue {
            return BLEError.failed("The camera forgot this iPhone. Forget the camera in iOS Bluetooth settings, then pair again.")
        }
        // A waking camera drops its first link with a supervision timeout; callers retry on
        // `.disconnected`, so report these drops as that rather than as an opaque failure.
        if ns.domain == CBErrorDomain,
           ns.code == CBError.connectionTimeout.rawValue || ns.code == CBError.peripheralDisconnected.rawValue {
            return BLEError.disconnected
        }
        return BLEError.failed(error.localizedDescription)
    }
}

/// The cancel action of one `waitFor`; only touched on the main queue.
private final class CancelBox: @unchecked Sendable {
    var action: (() -> Void)?
    func fire() {
        let a = action
        action = nil
        a?()
    }
}

/// A flag that can be set once.
private final class OneShot {
    private var fired = false
    func fire() -> Bool {
        if fired { return false }
        fired = true
        return true
    }
}

// MARK: - CoreBluetooth delegates (main queue)

extension CameraBluetooth: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            managerState = central.state
            if central.state == .poweredOn {
                let w = poweredOnWaiters; poweredOnWaiters = []
                w.forEach { $0(.success(())) }
            } else if central.state == .poweredOff || central.state == .unauthorized {
                let err: BLEError = central.state == .unauthorized ? .unauthorized : .bluetoothOff
                let w = poweredOnWaiters; poweredOnWaiters = []
                w.forEach { $0(.failure(err)) }
                isLinked = false
                failAll(err)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        MainActor.assumeIsolated {
            scanned[peripheral.identifier] = peripheral
            let name = advName ?? peripheral.name ?? "Ricoh GR"
            let item = Discovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
            if let i = discovered.firstIndex(where: { $0.id == item.id }) {
                discovered[i] = item
            } else {
                discovered.append(item)
            }
            discovered.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            let w = connectWaiters; connectWaiters = []
            w.forEach { $0(.success(())) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            let e = Self.describe(error)
            let w = connectWaiters; connectWaiters = []
            w.forEach { $0(.failure(e)) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            isLinked = false
            characteristics = [:]
            failAll(error.map { Self.describe($0) } ?? BLEError.disconnected)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        MainActor.assumeIsolated {
            if let error {
                let w = discoveryWaiters; discoveryWaiters = []
                w.forEach { $0(.failure(Self.describe(error))) }
                return
            }
            servicesLeft = services.count
            if services.isEmpty {
                let w = discoveryWaiters; discoveryWaiters = []
                w.forEach { $0(.failure(BLEError.missing("the GR services"))) }
                return
            }
            for s in services { peripheral.discoverCharacteristics(nil, for: s) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let found = service.characteristics ?? []
        MainActor.assumeIsolated {
            for c in found { characteristics[c.uuid] = c }
            servicesLeft -= 1
            if servicesLeft <= 0 {
                let w = discoveryWaiters; discoveryWaiters = []
                w.forEach { $0(.success(())) }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid
        let value = characteristic.value ?? Data()
        MainActor.assumeIsolated {
            guard var list = readWaiters[uuid], !list.isEmpty else { return }
            let first = list.removeFirst()
            readWaiters[uuid] = list
            if let error { first(.failure(Self.describe(error))) } else { first(.success(value)) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = characteristic.uuid
        MainActor.assumeIsolated {
            guard var list = writeWaiters[uuid], !list.isEmpty else { return }
            let first = list.removeFirst()
            writeWaiters[uuid] = list
            if let error { first(.failure(Self.describe(error))) } else { first(.success(())) }
        }
    }
}
