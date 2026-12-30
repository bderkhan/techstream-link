import Foundation

/// The one interface between the app and a car. The app sends whole diagnostic messages
/// ("22 10 37") and gets whole replies ("62 10 37 00 1A"). Drivers hide everything below that:
/// CAN frames, ISO-TP segments and flow control, adapter commands, and 7F xx 78 "still working".

// MARK: - Finding an adapter

/// Named by the driver, so a new kind of adapter needs no change here or in the app.
public struct LinkKind: Hashable, Sendable {
    /// Stable, for saved settings: "elm327.ble".
    public let id: String
    /// For the adapter list: "ELM327 Bluetooth".
    public let name: String
    /// True when the values are made up. The app labels these; it never guesses from `id`.
    public let isSimulated: Bool
    public init(id: String, name: String, isSimulated: Bool = false) { self.id = id; self.name = name; self.isSimulated = isSimulated }
}

public struct LinkPort: Identifiable, Hashable, Sendable {
    public let kind: LinkKind
    /// Stable between launches, so the last adapter can be offered again: "/dev/cu.OBDII", "192.168.0.10:35000".
    public let id: String
    public let name: String
    public init(kind: LinkKind, id: String, name: String) { self.kind = kind; self.id = id; self.name = name }
}

public protocol LinkDriver: Sendable {
    var kind: LinkKind { get }
    /// Ports as they come and go, starting with the current list.
    func ports() -> AsyncStream<[LinkPort]>
    func link(to port: LinkPort) throws -> any Link
}

// MARK: - Addressing

public enum LinkBus: Hashable, Sendable {
    /// ISO 15765 over CAN. `extendedIDs` means 29-bit identifiers.
    case can(bitrate: Int, extendedIDs: Bool)
    /// ISO 14230 (KWP2000) or ISO 9141 on the K-line. Experimental: never tried on a car, and the data does not
    /// confirm the start or the header. The baud differs per ECU (`ecu_comm.baud`), so reopen to change it.
    case kLine(baud: Int, start: KLineStart = .fast)
}

/// How a K-line connection is woken up, before the first message to each ECU.
public enum KLineStart: String, Hashable, Sendable, CaseIterable {
    /// 25 ms low, 25 ms high, then 81 (ISO 14230).
    case fast
    /// The ECU's address at 5 baud, then KWP2000 messages.
    case slow
    /// The ECU's address at 5 baud, then ISO 9141-2 messages.
    case slow9141
}

public struct ECUAddress: Hashable, Sendable {
    /// CAN identifier, or the ECU's K-line address.
    public let request: UInt32
    /// CAN identifier the ECU answers on; nil on the K-line.
    public let response: UInt32?
    /// Toyota gateway ECUs share request 750 and differ by this byte, sent ahead of the ISO-TP header.
    public let extra: UInt8?
    public init(request: UInt32, response: UInt32?, extra: UInt8? = nil) {
        self.request = request; self.response = response; self.extra = extra
    }
}

public struct LinkTiming: Hashable, Sendable {
    /// Longest wait for the first reply. Real adapters wait at least 400 ms, because Toyota ECUs have been
    /// seen taking over 200 ms. A `broadcast` window is used as given, so pass 500 ms or more there.
    public var reply: Duration
    /// Longest wait after each 7F xx 78.
    public var pending: Duration
    public init(reply: Duration = .milliseconds(75), pending: Duration = .milliseconds(5530)) { self.reply = reply; self.pending = pending }
}

// MARK: - Talking

public struct LinkReply: Hashable, Sendable {
    /// Who answered: the CAN identifier, and the extra byte for gateway ECUs.
    public let source: UInt32
    public let extra: UInt8?
    public let payload: [UInt8]
    public init(source: UInt32, extra: UInt8? = nil, payload: [UInt8]) { self.source = source; self.extra = extra; self.payload = payload }
}

public enum LinkState: Equatable, Sendable { case closed, opening, open, lost(String) }

public enum LinkError: Error, Equatable, Sendable {
    /// Nothing usable came back in time: silence, or a reply that was garbled or cut off.
    /// For a write this means "unknown", not "failed".
    case noReply
    /// The ECU refused: 7F <service> <code>.
    case refused(service: UInt8, code: UInt8)
    /// The adapter cannot do this at all, such as a long message or the K-line.
    case unsupported(String)
    case notOpen
    case lost(String)
}

public protocol Link: AnyObject, Sendable {
    /// The driver that made this connection. Label made-up values from here, not from the picked port.
    var kind: LinkKind { get }
    /// Adapter name and firmware once open, for the connection details.
    var adapter: String { get async }
    /// Known once open. Check `longestSend(to:)` before offering a test or an option.
    var limits: LinkLimits { get async }
    /// Measured over the last answered requests; nil until there are enough.
    var requestsPerSecond: Double? { get async }
    /// Current state first, then every change.
    func states() -> AsyncStream<LinkState>

    func open(_ bus: LinkBus) async throws
    /// Safe to call at any time, in any state.
    func close() async

    /// Sends one message and returns the positive reply.
    /// - One at a time: calls queue in order, and a cancelled call that is still queued is never sent.
    /// - Throws `refused` for 7F, except code 78, which only extends the wait.
    /// - Sends exactly once. The driver never repeats a message; only the app knows which ones are safe to repeat.
    func request(_ payload: [UInt8], to ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8]

    /// Sends to a functional address (7DF) and returns everything that answers within `window`,
    /// refusals included. An empty result is not an error.
    func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply]

    /// Keeps these ECUs in their diagnostic session with 3E 80, fitted between requests.
    /// Replaces the previous list. An empty list, `close` or a lost adapter stops it, so an ECU
    /// left alone falls back to normal by its own session timeout.
    func keepAlive(_ ecus: [ECUAddress]) async

    /// The message that stops the test running on this ECU, or nil once it has stopped. `close` sends it first,
    /// so a test never outlives the connection. `startTest` and `stopTest` take care of this.
    func stopOnClose(_ stop: [UInt8]?, to ecu: ECUAddress) async
}

public extension Link {
    func stopOnClose(_ stop: [UInt8]?, to ecu: ECUAddress) async {}
}
