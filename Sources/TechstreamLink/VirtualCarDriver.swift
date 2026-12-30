import Foundation

/// A made-up car for trying the app without an adapter. What is written stays written until the app quits.
public final class VirtualCarDriver: LinkDriver, @unchecked Sendable {
    public static let kind: LinkKind = LinkKind(id: "virtual", name: "Virtual car", isSimulated: true)
    public let kind: LinkKind = VirtualCarDriver.kind

    /// Everything works.
    public static let car = LinkPort(kind: kind, id: "virtual", name: "Virtual car")
    /// One silent, one slow and one refusing ECU, and one that loses the reply to a write.
    public static let faultyCar = LinkPort(kind: kind, id: "virtual.faults", name: "Virtual car with faults")

    /// Nearly every kind of ECU, engine and cruise control on one address, two old ones on the K-line.
    /// The camera refuses, the air conditioning is slow and the key ECU loses replies to writes.
    public static let bigCar = LinkPort(kind: kind, id: CarProfile.big.id, name: CarProfile.big.name)
    /// The ECUs of real models with known VIN patterns.
    public static let namedCars = CarProfile.all.dropFirst(2).map { LinkPort(kind: kind, id: $0.id, name: $0.name) }
    static let ports = [car, faultyCar, bigCar] + namedCars

    private static let faults: [String: [String: VirtualCar.Fault]] = [
        faultyCar.id: ["ABS_P5": .silent, "A_C_P5": .slow(times: 2, each: .milliseconds(700)), "FRC_P5": .refuse(0x22), "SMART_P5": .loseWriteReply],
        bigCar.id: ["A_C_P5": .slow(times: 2, each: .milliseconds(700)), "FRC_P5": .refuse(0x22), "SMART_P5": .loseWriteReply]
    ]
    private let lock = NSLock()
    nonisolated(unsafe) private var cars: [String: VirtualCar] = [:]

    public init() {}

    public func ports() -> AsyncStream<[LinkPort]> { AsyncStream { $0.yield(Self.ports) } }

    /// The same car every time, so what was written is still there after a reconnect.
    package func car(at port: LinkPort) throws -> VirtualCar {
        guard let profile = port.id == Self.faultyCar.id ? .standard : CarProfile.all.first(where: { $0.id == port.id }) else {
            throw LinkError.unsupported("There is no virtual car called \(port.id).")
        }
        return lock.withLock {
            if let car = cars[port.id] { return car }
            let car = VirtualCar(profile, faults: Self.faults[port.id] ?? [:])
            cars[port.id] = car
            return car
        }
    }
    public func link(to port: LinkPort) throws -> any Link { DiagnosticLink(VirtualChannel(try car(at: port))) }

    /// Ends every open connection to the virtual cars, as if the adapter was pulled out.
    public func unplug() async { for car in lock.withLock({ Array(cars.values) }) { await car.unplug() } }
}

/// Whole messages straight to the virtual car, with its reply times.
package actor VirtualChannel: LinkChannel {
    package let kind = VirtualCarDriver.kind
    private let car: VirtualCar
    private let id = UUID()
    private var end: LinkError? = .notOpen
    /// Set while connected to the K-line.
    private var kLine: (baud: Int, start: KLineStart)?

    package init(_ car: VirtualCar) { self.car = car }

    package func open(_ bus: LinkBus, lost: @escaping @Sendable (String) -> Void) async throws -> (name: String, limits: LinkLimits) {
        var limits = LinkLimits(longestSend: ISOTP.longest)
        switch bus {
        case .can(bitrate: 500_000, extendedIDs: false): kLine = nil
        case .kLine(let baud, let start) where !car.bauds.isEmpty:
            kLine = (baud, start)
            limits = LinkLimits(longestSend: ELM327Channel.longestOnKLine, longestReply: 255, splitsLongMessages: false, kLine: true, isExperimental: true)
        default: throw LinkError.unsupported("This virtual car does not have that bus.")
        }
        end = nil
        await car.onUnplug(id) { [weak self] in
            Task { await self?.pulled(); lost(Self.pulledText) }
        }
        return ("Virtual car, made-up values", limits)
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
        for reply in await deliver(payload, ecu) {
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
        if kLine != nil { throw LinkError.unsupported("Messages to every ECU are not supported on the K-line.") }
        let start = ContinuousClock.now
        let replies = await car.receive(payload, at: functional, extra: nil).filter { $0.after <= window && Verdict.on($0.payload, to: payload) == .answer }
        try await wait(until: start + window)
        return replies.map { LinkReply(source: $0.source, extra: $0.extra, payload: $0.payload) }.sorted { $0.source < $1.source }
    }

    package func tell(_ payload: [UInt8], to ecu: ECUAddress) async throws {
        if let end { throw end }
        _ = await deliver(payload, ecu)
    }

    private func deliver(_ payload: [UInt8], _ ecu: ECUAddress) async -> [VirtualCar.Reply] {
        guard let kLine else { return await car.receive(payload, at: ecu.request, extra: ecu.extra) }
        guard ecu.response == nil, await car.wake(ecu.request, baud: kLine.baud, start: kLine.start.rawValue) else { return [] }
        return await car.receiveOnKLine(payload, at: ecu.request)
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
