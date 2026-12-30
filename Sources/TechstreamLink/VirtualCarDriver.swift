import Foundation

/// A made-up car for trying the app without an adapter. What is written stays written until the app quits.
public final class VirtualCarDriver: LinkDriver {
    public static let kind: LinkKind = LinkKind(id: "virtual", name: "Virtual car", isSimulated: true)
    public let kind: LinkKind = VirtualCarDriver.kind

    /// Everything works.
    public static let car = LinkPort(kind: kind, id: "virtual", name: "Virtual car")
    /// One silent, one slow and one refusing ECU, and one that loses the reply to a write.
    public static let faultyCar = LinkPort(kind: kind, id: "virtual.faults", name: "Virtual car with faults")

    static let faults: [String: VirtualCar.Fault] = [
        "ABS_P5": .silent, "A_C_P5": .slow(times: 2, each: .milliseconds(700)), "FRC_P5": .refuse(0x22), "SMART_P5": .loseWriteReply
    ]
    package let good = VirtualCar(), faulty = VirtualCar(faults: VirtualCarDriver.faults)

    public init() {}

    public func ports() -> AsyncStream<[LinkPort]> { AsyncStream { $0.yield([Self.car, Self.faultyCar]) } }

    public func link(to port: LinkPort) throws -> any Link {
        switch port.id {
        case Self.car.id: return DiagnosticLink(VirtualChannel(good))
        case Self.faultyCar.id: return DiagnosticLink(VirtualChannel(faulty))
        default: throw LinkError.unsupported("There is no virtual car called \(port.id).")
        }
    }

    /// Ends every open connection to the virtual cars, as if the adapter was pulled out.
    public func unplug() async { await good.unplug(); await faulty.unplug() }
}

/// Whole messages straight to the virtual car, with its reply times.
package actor VirtualChannel: LinkChannel {
    package let kind = VirtualCarDriver.kind
    private let car: VirtualCar
    private let id = UUID()
    private var end: LinkError? = .notOpen

    package init(_ car: VirtualCar) { self.car = car }

    package func open(_ bus: LinkBus, lost: @escaping @Sendable (String) -> Void) async throws -> (name: String, limits: LinkLimits) {
        guard bus == .can(bitrate: 500_000, extendedIDs: false) else {
            throw LinkError.unsupported("The virtual car only has a 500 kbit/s CAN bus with 11-bit addresses.")
        }
        end = nil
        await car.onUnplug(id) { [weak self] in
            Task { await self?.pulled(); lost(Self.pulledText) }
        }
        return ("Virtual car, made-up values", LinkLimits(longestSend: ISOTP.longest))
    }
    private static let pulledText = "The virtual adapter was unplugged."
    private func pulled() { end = .lost(Self.pulledText) }

    package func close() async {
        if end == nil { end = .notOpen }
        await car.onUnplug(id, nil)
    }

    package func exchange(_ payload: [UInt8], with ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8] {
        if let end { throw end }
        let start = ContinuousClock.now
        var patience = timing.reply, last = Duration.zero
        for reply in await car.receive(payload, at: ecu.request, extra: ecu.extra) {
            guard reply.after - last <= patience else { break }
            try await wait(until: start + reply.after)
            switch Verdict.on(reply.payload, to: payload) {
            case .answer: return reply.payload
            case .pending: patience = timing.pending; last = reply.after
            case .stray: break
            }
        }
        try await wait(until: start + last + patience)
        throw LinkError.noReply
    }

    package func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply] {
        if let end { throw end }
        let start = ContinuousClock.now
        let replies = await car.receive(payload, at: functional, extra: nil).filter { $0.after <= window && Verdict.on($0.payload, to: payload) == .answer }
        try await wait(until: start + window)
        return replies.map { LinkReply(source: $0.source, extra: $0.extra, payload: $0.payload) }.sorted { $0.source < $1.source }
    }

    package func tell(_ payload: [UInt8], to ecu: ECUAddress) async throws {
        if let end { throw end }
        _ = await car.receive(payload, at: ecu.request, extra: ecu.extra)
    }

    /// Short steps, so closing or unplugging is noticed at once.
    private func wait(until time: ContinuousClock.Instant) async throws {
        while true {
            if let end { throw end }
            let left = time - .now
            guard left > .zero else { return }
            try await nap(min(left, .milliseconds(20)))
        }
    }
}
