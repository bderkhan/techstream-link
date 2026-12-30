import Foundation

/// J2534 cables, through a driver library with the 14 PassThru functions of J2534-1 version 04.04.
/// Written for github.com/bisak/openport-j2534 (Tactrix OpenPort 2.0, native on macOS). The app does not contain that library.
/// Only single CAN frames go through it; everything else happens in `CANChannel`.
///
/// Library validation blocks this in a signed app unless the library is signed by the same team
/// or the app has the entitlement com.apple.security.cs.disable-library-validation.
public final class J2534Driver: LinkDriver {
    public static let usualLibraries = ["/opt/homebrew/lib/libj2534.dylib", "/usr/local/lib/libj2534.dylib"]
    public let kind = LinkKind(id: "j2534", name: "J2534 cable")
    private let libraries: [String]
    public init(libraries: [String] = J2534Driver.usualLibraries) { self.libraries = libraries }

    /// One port per installed library. Whether a cable is plugged in shows when it is opened.
    public func ports() -> AsyncStream<[LinkPort]> {
        AsyncStream { $0.yield(libraries.filter(FileManager.default.fileExists).map { LinkPort(kind: kind, id: $0, name: "J2534 cable (\(URL(filePath: $0).lastPathComponent))") }) }
    }
    public func link(to port: LinkPort) throws -> any Link { DiagnosticLink(CANChannel(J2534Port(library: port.id), kind: kind)) }
}

/// Every call into the library runs on one queue: not every library can be called from two threads at once.
package final class J2534Port: CANPort, @unchecked Sendable {
    // On 64-bit macOS every number in J2534 is an 8-byte `unsigned long`.
    private typealias Number = CUnsignedLong
    private typealias Message = UnsafeMutableRawPointer
    private struct Functions {
        let open: @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<Number>) -> CLong
        let close: @convention(c) (Number) -> CLong
        let connect: @convention(c) (Number, Number, Number, Number, UnsafeMutablePointer<Number>) -> CLong
        let disconnect: @convention(c) (Number) -> CLong
        let read: @convention(c) (Number, Message, UnsafeMutablePointer<Number>, Number) -> CLong
        let write: @convention(c) (Number, UnsafeRawPointer, UnsafeMutablePointer<Number>, Number) -> CLong
        let filter: @convention(c) (Number, Number, UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer?, UnsafeMutablePointer<Number>) -> CLong
        let version: @convention(c) (Number, UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>) -> CLong
        let lastError: @convention(c) (UnsafeMutablePointer<CChar>) -> CLong

        init(_ path: String) throws {
            guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { throw LinkError.unsupported("The J2534 driver could not be loaded: \(String(cString: dlerror()))") }
            func find<T>(_ name: String) throws -> T {
                guard let symbol = dlsym(library, name) else { throw LinkError.unsupported("\(path) is not a J2534 driver (it has no \(name)).") }
                return unsafeBitCast(symbol, to: T.self)
            }
            open = try find("PassThruOpen"); close = try find("PassThruClose")
            connect = try find("PassThruConnect"); disconnect = try find("PassThruDisconnect")
            read = try find("PassThruReadMsgs"); write = try find("PassThruWriteMsgs")
            filter = try find("PassThruStartMsgFilter"); version = try find("PassThruReadVersion"); lastError = try find("PassThruGetLastError")
        }
    }
    private enum Code { static let ok = 0, timeout = 9, empty = 0x10, overflow = 0x12 }
    private static let can: Number = 5, passFilter: Number = 1
    /// ProtocolID, RxStatus, TxFlags, Timestamp, DataSize, ExtraDataIndex, then 4128 bytes.
    private static let head = 6 * MemoryLayout<Number>.size, size = head + 4128

    private let library: String
    private let queue = DispatchQueue(label: "techstream.j2534", qos: .userInitiated)
    private var functions: Functions?
    private var device: Number = 0, channel: Number = 0
    private var output: AsyncStream<CANFrame>.Continuation?

    package init(library: String) { self.library = library }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in queue.async { done.resume(with: Swift.Result { try work() }) } }
    }

    package func open(bitrate: Int) async throws -> (name: String, frames: AsyncStream<CANFrame>) {
        try await onQueue { [self] in
            // Loaded once and never unloaded: libraries leave threads behind.
            let f = try functions ?? Functions(library)
            functions = f
            func check(_ code: CLong, _ what: String) throws {
                guard code == Code.ok else { throw LinkError.lost("The J2534 cable could not \(what): \(explain(code)).") }
            }
            try check(f.open(nil, &device), "be opened")
            do {
                try check(f.connect(device, Self.can, 0, Number(bitrate), &channel), "connect to the CAN bus")
                do {
                    // Diagnostic replies only, 700 to 7FF. Without a filter a cable passes nothing on.
                    let mask = Self.message(id: 0x700, []), pattern = Self.message(id: 0x700, [])
                    defer { mask.deallocate(); pattern.deallocate() }
                    var filter: Number = 0
                    try check(f.filter(channel, Self.passFilter, mask, pattern, nil, &filter), "set its filter")
                } catch { _ = f.disconnect(channel); throw error }
            } catch { _ = f.close(device); throw error }
            var firmware = [CChar](repeating: 0, count: 256), driver = firmware, api = firmware
            _ = f.version(device, &firmware, &driver, &api)
            let (stream, continuation) = AsyncStream.makeStream(of: CANFrame.self)
            output = continuation
            listen(f)
            return ("J2534 cable, firmware \(Self.text(firmware)), driver \(Self.text(driver))", stream)
        }
    }

    /// Waits for frames in short turns, so that a message to send never waits long.
    private func listen(_ f: Functions) {
        queue.async { [weak self] in
            guard let self, let output else { return }
            let message = UnsafeMutableRawPointer.allocate(byteCount: Self.size, alignment: 8)
            defer { message.deallocate() }
            for turn in 0..<64 {
                memset(message, 0, Self.head)
                var count: Number = 1
                let code = f.read(channel, message, &count, turn == 0 ? 4 : 0)
                if count == 1, code == Code.ok || code == Code.timeout || code == Code.overflow {
                    let status = message.load(fromByteOffset: 8, as: Number.self), length = Int(message.load(fromByteOffset: 32, as: Number.self))
                    let bytes = [UInt8](UnsafeRawBufferPointer(start: message + Self.head, count: min(max(length, 0), 12)))
                    // Bit 0 is our own frame coming back, bit 3 the note that it is out.
                    if status & 0x09 == 0, bytes.count > 4 { output.yield(CANFrame(id: bytes.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }, data: Array(bytes.dropFirst(4)))) }
                } else if code == Code.ok || code == Code.empty || code == Code.timeout || code == Code.overflow {
                    break
                } else {
                    return stop()
                }
            }
            listen(f)
        }
    }

    package func send(_ frames: [CANFrame]) async throws {
        try await onQueue { [self] in
            guard let f = functions, output != nil else { throw LinkError.lost("The connection to the adapter dropped.") }
            for frame in frames {
                let message = Self.message(id: frame.id, frame.data)
                defer { message.deallocate() }
                var count: Number = 1
                switch f.write(channel, message, &count, 200) {
                case Code.ok: break
                // On CAN every frame is acknowledged by some ECU. None at all: ignition off or nothing connected.
                case Code.timeout: throw LinkError.noReply
                case let code:
                    let why = explain(code)
                    stop()
                    throw LinkError.lost("The J2534 cable stopped working: \(why).")
                }
            }
        }
    }

    package func close() async { try? await onQueue { [self] in stop() } }

    private func stop() {
        guard let output else { return }
        self.output = nil
        if let f = functions { _ = f.disconnect(channel); _ = f.close(device) }
        output.finish()
    }

    private func explain(_ code: CLong) -> String {
        var text = [CChar](repeating: 0, count: 256)
        guard let f = functions, f.lastError(&text) == Code.ok, text[0] != 0 else { return "error \(code)" }
        return "\(Self.text(text)) (\(code))"
    }
    private static func text(_ characters: [CChar]) -> String { String(decoding: characters.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) }

    private static func message(id: UInt32, _ data: [UInt8]) -> UnsafeMutableRawPointer {
        let message = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        memset(message, 0, size)
        message.storeBytes(of: can, as: Number.self)
        let bytes = (0..<4).map { UInt8(truncatingIfNeeded: id >> (24 - 8 * $0)) } + data
        message.storeBytes(of: Number(bytes.count), toByteOffset: 32, as: Number.self)
        (message + head).copyMemory(from: bytes, byteCount: bytes.count)
        return message
    }
}
