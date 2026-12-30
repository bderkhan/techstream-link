import CoreBluetooth
import Foundation
import Network

// MARK: - Serial port: USB adapters, and Bluetooth Classic ones once paired in System Settings

package final class SerialWire: LinkWire, @unchecked Sendable {
    private let path: String, baud: Int
    private let queue = DispatchQueue(label: "techstream.serial")
    private var file: Int32 = -1
    private var source: DispatchSourceRead?
    private var continuation: AsyncStream<[UInt8]>.Continuation?

    package init(path: String, baud: Int) { self.path = path; self.baud = baud }

    package func open() async throws -> AsyncStream<[UInt8]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { done.resume(with: Swift.Result { try self.start(continuation) }) }
        }
        return stream
    }
    private func start(_ continuation: AsyncStream<[UInt8]>.Continuation) throws {
        let file = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard file >= 0 else { throw LinkError.lost("\(path): \(String(cString: strerror(errno)))") }
        // Another program on the same port would mix its commands with ours.
        guard ioctl(file, TIOCEXCL) == 0, flock(file, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(file)
            throw LinkError.lost("\(path) is in use by another app.")
        }
        var settings = termios()
        tcgetattr(file, &settings)
        cfmakeraw(&settings)
        settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&settings, speed_t(baud))
        guard tcsetattr(file, TCSANOW, &settings) == 0 else {
            Darwin.close(file)
            throw LinkError.lost("\(path) does not accept \(baud) baud.")
        }
        tcflush(file, TCIOFLUSH)
        self.file = file
        self.continuation = continuation
        let source = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(file, &buffer, buffer.count)
            if count > 0 { continuation.yield(Array(buffer.prefix(count))) }
            else if count == 0 || (errno != EAGAIN && errno != EINTR) { self?.stop() }
        }
        source.setCancelHandler { Darwin.close(file) }
        source.resume()
        self.source = source
    }
    private func stop() {
        source?.cancel()
        source = nil
        file = -1
        continuation?.finish()
        continuation = nil
    }
    package func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                var rest = bytes[...]
                while !rest.isEmpty {
                    let count = self.file < 0 ? -1 : rest.withUnsafeBytes { Darwin.write(self.file, $0.baseAddress, $0.count) }
                    if count > 0 { rest = rest.dropFirst(count) }
                    else if self.file >= 0, errno == EAGAIN { usleep(2000) }
                    else { return done.resume(throwing: LinkError.lost("The port is gone.")) }
                }
                done.resume()
            }
        }
    }
    package func close() async { queue.sync { stop() } }
}

/// Serial ports, checked every 2 s. Any port is offered: only opening it shows whether an ELM327 is behind it.
public final class SerialELMDriver: LinkDriver {
    public let kind = LinkKind(id: "elm327.serial", name: "ELM327 on a serial port")
    public init() {}

    public func ports() -> AsyncStream<[LinkPort]> {
        AsyncStream { continuation in
            let task = Task { [kind] in
                var last: [LinkPort]?
                while !Task.isCancelled {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
                    let ports = names.filter { $0.hasPrefix("cu.") && !["cu.Bluetooth-Incoming-Port", "cu.debug-console", "cu.wlan-debug"].contains($0) }
                        .sorted().map { LinkPort(kind: kind, id: "/dev/\($0)", name: String($0.dropFirst(3))) }
                    if ports != last { last = ports; continuation.yield(ports) }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func link(to port: LinkPort) throws -> any Link {
        // Bluetooth ports ignore the speed. USB adapters ship at 38400 or 115200.
        DiagnosticLink(ELM327Channel([38400, 115_200].map { baud in { SerialWire(path: port.id, baud: baud) } }, kind: kind,
                                     setup: AdapterInfo.find(name: port.name)?.setup ?? []))
    }
}

// MARK: - Wi-Fi adapters

package final class SocketWire: LinkWire, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "techstream.socket")
    private let patience: Duration

    package init(host: String, port: UInt16, patience: Duration = .seconds(5)) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .init(tls: nil, tcp: tcp))
        self.patience = patience
    }

    package func open() async throws -> AsyncStream<[UInt8]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        let timer = Task { [connection, patience] in
            try await Task.sleep(for: patience)
            connection.cancel()
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            // Only touched on `queue`.
            nonisolated(unsafe) var waiting: CheckedContinuation<Void, Error>? = done
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: waiting?.resume(); waiting = nil
                case .failed, .cancelled:
                    waiting?.resume(throwing: LinkError.lost("The Wi-Fi adapter does not answer. Is the Mac on the adapter's network?"))
                    waiting = nil
                    continuation.finish()
                default: break
                }
            }
            connection.start(queue: queue)
        }
        listen(continuation)
        return stream
    }
    private func listen(_ continuation: AsyncStream<[UInt8]>.Continuation) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isLast, error in
            if let data, !data.isEmpty { continuation.yield(Array(data)) }
            if isLast || error != nil { continuation.finish() } else { self?.listen(continuation) }
        }
    }
    package func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }
    package func close() async { connection.cancel() }
}

/// Wi-Fi adapters make their own network and cannot be discovered, so the app passes in the address to use.
/// Most copies are at 192.168.0.10:35000.
public final class WiFiELMDriver: LinkDriver {
    public static let usualAddress = "192.168.0.10:35000"
    public let kind = LinkKind(id: "elm327.wifi", name: "ELM327 over Wi-Fi")
    private let addresses: [String]
    public init(addresses: [String]) { self.addresses = addresses }

    public func ports() -> AsyncStream<[LinkPort]> {
        AsyncStream { $0.yield(addresses.map { LinkPort(kind: kind, id: $0, name: "Wi-Fi adapter at \($0)") }) }
    }
    public func link(to port: LinkPort) throws -> any Link {
        let parts = port.id.split(separator: ":")
        guard parts.count == 2, let number = UInt16(parts[1]), number > 0 else { throw LinkError.unsupported("Use an address such as \(Self.usualAddress).") }
        let host = String(parts[0])
        return DiagnosticLink(ELM327Channel([{ SocketWire(host: host, port: number) }], kind: kind))
    }
}

// MARK: - Bluetooth LE adapters

/// Finds LE adapters by name or service. Creating it asks the user for Bluetooth permission, so do that
/// when they look for an adapter, not at launch.
public final class BluetoothELMDriver: NSObject, LinkDriver, CBCentralManagerDelegate, @unchecked Sendable {
    public let kind = LinkKind(id: "elm327.ble", name: "ELM327 over Bluetooth LE")
    private let queue = DispatchQueue(label: "techstream.bluetooth")
    private var central: CBCentralManager!
    private var found: [UUID: (device: CBPeripheral, name: String)] = [:]
    private var watchers: [UUID: AsyncStream<[LinkPort]>.Continuation] = [:]
    private var wires: [UUID: BluetoothWire] = [:]

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    public func ports() -> AsyncStream<[LinkPort]> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in self?.queue.async { self?.watchers[id] = nil; self?.scan() } }
            queue.async { self.watchers[id] = continuation; continuation.yield(self.list); self.scan() }
        }
    }
    private var list: [LinkPort] { found.map { LinkPort(kind: kind, id: $0.key.uuidString, name: $0.value.name) }.sorted { $0.name < $1.name } }

    /// Scans only while someone looks at the list: a scan slows down open connections.
    private func scan() {
        guard central.state == .poweredOn else { return }
        if watchers.isEmpty { central.stopScan() } else { central.scanForPeripherals(withServices: nil) }
    }

    public func link(to port: LinkPort) throws -> any Link {
        let wire = try wire(to: port)
        return DiagnosticLink(ELM327Channel([{ wire }], kind: kind, setup: AdapterInfo.find(name: port.name)?.setup ?? []))
    }
    package func wire(to port: LinkPort) throws -> any LinkWire {
        guard let id = UUID(uuidString: port.id) else { throw LinkError.unsupported("Unknown Bluetooth adapter.") }
        return BluetoothWire(driver: self, id: id, prefer: AdapterInfo.find(name: port.name)?.service)
    }

    fileprivate func connect(_ wire: BluetoothWire, _ id: UUID) {
        queue.async { [self] in
            guard central.state == .poweredOn else { return wire.fail(central.state == .unauthorized ? "Allow Bluetooth for this app in System Settings." : "Bluetooth is off.") }
            guard let device = found[id]?.device ?? central.retrievePeripherals(withIdentifiers: [id]).first else { return wire.fail("The Bluetooth adapter is not in range.") }
            wires[id] = wire
            wire.device = device
            device.delegate = wire
            central.connect(device)
        }
    }
    fileprivate func disconnect(_ id: UUID) {
        queue.async { [self] in if let device = wires.removeValue(forKey: id)?.device { central.cancelPeripheralConnection(device) } }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        scan()
        guard central.state != .poweredOn else { return }
        found = [:]
        for watcher in watchers.values { watcher.yield([]) }
        for wire in wires.values { wire.fail("Bluetooth is off.") }
        wires = [:]
    }
    public func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? device.name ?? ""
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
        guard found[device.identifier]?.name != name, AdapterInfo.find(name: name) != nil || AdapterInfo.isKnown(services: services) else { return }
        found[device.identifier] = (device, name.isEmpty ? "Bluetooth adapter" : name)
        for watcher in watchers.values { watcher.yield(list) }
    }
    public func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) { device.discoverServices(nil) }
    public func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        wires.removeValue(forKey: device.identifier)?.fail(error?.localizedDescription ?? "The Bluetooth adapter refused the connection.")
    }
    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        wires.removeValue(forKey: device.identifier)?.fail("The Bluetooth adapter disconnected.")
    }
}

/// Bluetooth LE has no serial port. Adapters imitate one with a characteristic that notifies and one that is written.
private final class BluetoothWire: NSObject, LinkWire, CBPeripheralDelegate, @unchecked Sendable {
    private let driver: BluetoothELMDriver, id: UUID, prefer: String?
    fileprivate var device: CBPeripheral?
    private let lock = NSLock()
    private var opening: CheckedContinuation<Void, Error>?
    private var output: AsyncStream<[UInt8]>.Continuation?
    private var unread = 0
    private var notify: CBCharacteristic?, send: CBCharacteristic?

    init(driver: BluetoothELMDriver, id: UUID, prefer: String?) { self.driver = driver; self.id = id; self.prefer = prefer }

    func open() async throws -> AsyncStream<[UInt8]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        output = continuation
        let timer = Task { try await Task.sleep(for: .seconds(15)); fail("The Bluetooth adapter does not answer.") }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { done in
            lock.withLock { opening = done }
            driver.connect(self, id)
        }
        return stream
    }
    func close() async { driver.disconnect(id); output?.finish() }

    fileprivate func fail(_ why: String) { finish(.failure(LinkError.lost(why))); output?.finish() }
    private func finish(_ result: Swift.Result<Void, Error>) {
        let done = lock.withLock { defer { opening = nil }; return opening }
        done?.resume(with: result)
    }

    func write(_ bytes: [UInt8]) async throws {
        guard let device, let send, device.state == .connected else { throw LinkError.lost("The Bluetooth adapter disconnected.") }
        let type: CBCharacteristicWriteType = send.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let size = max(20, device.maximumWriteValueLength(for: type))
        for at in stride(from: 0, to: bytes.count, by: size) { device.writeValue(Data(bytes[at..<min(at + size, bytes.count)]), for: send, type: type) }
    }

    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        let services = device.services ?? []
        unread = services.count
        if services.isEmpty { fail("The Bluetooth adapter offers no services.") }
        for service in services { device.discoverCharacteristics(nil, for: service) }
    }
    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        unread -= 1
        guard unread == 0 else { return }
        // The adapter's usual service first, then other known ones, then anything that can carry text both ways.
        func rank(_ service: CBService) -> Int { service.uuid.uuidString == prefer ? 0 : AdapterInfo.isKnown(services: [service.uuid.uuidString]) ? 1 : 2 }
        for service in (device.services ?? []).sorted(by: { rank($0) < rank($1) }) {
            let all = service.characteristics ?? []
            guard let notify = all.first(where: { !$0.properties.isDisjoint(with: [.notify, .indicate]) }) else { continue }
            let writable = all.filter { !$0.properties.isDisjoint(with: [.write, .writeWithoutResponse]) }
            guard let send = writable.first(where: { $0 !== notify }) ?? writable.first else { continue }
            self.notify = notify
            self.send = send
            return device.setNotifyValue(true, for: notify)
        }
        fail("This Bluetooth device is not an OBD adapter.")
    }
    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { fail(error.localizedDescription) } else { finish(.success(())) }
    }
    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic === notify, let value = characteristic.value { output?.yield(Array(value)) }
    }
}
