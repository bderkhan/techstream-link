import Foundation

/// What this connection can and cannot do, known once it is open.
public struct LinkLimits: Equatable, Sendable {
    /// Longest message to an ECU without an extra byte. Use `longestSend(to:)`.
    public var longestSend: Int
    public var longestReply: Int
    /// False when the adapter can only send messages that fit one CAN frame.
    public var splitsLongMessages: Bool
    public var extendedIDs: Bool
    /// This connection is on the K-line.
    public var kLine: Bool
    /// Never proven on a real car. Say so wherever its values are shown.
    public var isExperimental: Bool

    public init(longestSend: Int, longestReply: Int = 4095, splitsLongMessages: Bool = true, extendedIDs: Bool = false, kLine: Bool = false, isExperimental: Bool = false) {
        self.longestSend = longestSend; self.longestReply = longestReply; self.splitsLongMessages = splitsLongMessages
        self.extendedIDs = extendedIDs; self.kLine = kLine; self.isExperimental = isExperimental
    }

    public func longestSend(to ecu: ECUAddress) -> Int { splitsLongMessages || ecu.extra == nil ? longestSend : longestSend - 1 }
}

/// Is this message the answer to that request?
package enum Verdict: Equatable, Sendable {
    case answer, pending, stray

    package static func on(_ reply: [UInt8], to request: [UInt8]) -> Verdict {
        guard let service = request.first, let head = reply.first else { return .stray }
        if head == 0x7F {
            guard reply.count >= 3, reply[1] == service else { return .stray }
            return reply[2] == 0x78 ? .pending : .answer
        }
        guard head == service &+ 0x40 else { return .stray }
        // How many bytes after the service come back unchanged. Session control is left out:
        // some Toyota ECUs answer 10 5F with 50 01, or with a bare 50.
        let echoed: Int
        // Several data identifiers in one request: an ECU leaves out the ones it does not have.
        if service == 0x22, request.count > 3, reply.count >= 3 {
            return stride(from: 1, to: request.count - 1, by: 2).contains { request[$0] == reply[1] && request[$0 + 1] == reply[2] } ? .answer : .stray
        }
        switch service {
        case 0x22, 0x2E, 0x2F: echoed = 2
        case 0x31: echoed = 3
        case 0x01, 0x09, 0x19, 0x1A, 0x21, 0x3B, 0xA4: echoed = 1
        default: echoed = 0
        }
        let sent = request.dropFirst().prefix(echoed), back = reply.dropFirst().prefix(sent.count)
        return sent.elementsEqual(back) ? .answer : .stray
    }
}

/// Services that only read. They answer fast or say "still working"; anything else may act and gets longer.
package func isRead(_ service: UInt8) -> Bool { [0x01, 0x03, 0x09, 0x13, 0x19, 0x1A, 0x21, 0x22, 0x3E, 0xA4].contains(service) }

/// One kind of adapter, below queueing, state and reply rules. Calls never overlap, except `close`.
/// Errors: `lost` when the adapter is gone; `noReply` when it is unclear what the ECU did.
package protocol LinkChannel: Sendable {
    var kind: LinkKind { get }
    func open(_ bus: LinkBus, lost: @escaping @Sendable (String) -> Void) async throws -> (name: String, limits: LinkLimits)
    func close() async
    /// Sends once, waits through "still working" and returns the answer, refusals included.
    func exchange(_ payload: [UInt8], with ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8]
    func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply]
    /// Sends one short message that gets no answer.
    func tell(_ payload: [UInt8], to ecu: ECUAddress) async throws
}

/// The `Link` behind every driver: one message at a time, connection state and the session keep-alive.
public actor DiagnosticLink: Link {
    public let kind: LinkKind
    public private(set) var adapter = ""
    public private(set) var limits = LinkLimits(longestSend: 0)

    private let channel: any LinkChannel
    private var state = LinkState.closed
    private var watchers: [UUID: AsyncStream<LinkState>.Continuation] = [:]
    private var busy = false
    private var queue: [(id: UUID, go: CheckedContinuation<Bool, Never>)] = []
    private var kept: [ECUAddress] = []
    private var keeper: Task<Void, Never>?
    private var recent: [Duration] = []
    private let beat: Duration
    private var stops: [ECUAddress: [UInt8]] = [:]
    private var closer: Task<Void, Never>?
    /// Stops macOS from slowing the app down in the background, which would let ECU sessions lapse.
    private var activity: (any NSObjectProtocol)?

    /// ISO 14229 ECUs leave their session after 5 s of silence, so `beat` leaves room for one slow request.
    package init(_ channel: any LinkChannel, beat: Duration = .seconds(2)) { self.channel = channel; kind = channel.kind; self.beat = beat }

    /// Measured over the last 20 answered requests; nil until there are 5.
    public var requestsPerSecond: Double? {
        guard recent.count >= 5 else { return nil }
        return Double(recent.count) / (recent.reduce(.zero, +) / .seconds(1))
    }

    // MARK: State

    nonisolated public func states() -> AsyncStream<LinkState> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { _ in Task { await self.unwatch(id) } }
            Task { await self.watch(id, continuation) }
        }
    }
    private func watch(_ id: UUID, _ continuation: AsyncStream<LinkState>.Continuation) { watchers[id] = continuation; continuation.yield(state) }
    private func unwatch(_ id: UUID) { watchers[id] = nil }
    private func move(to new: LinkState) {
        guard new != state else { return }
        state = new
        for watcher in watchers.values { watcher.yield(new) }
    }

    public func open(_ bus: LinkBus) async throws {
        if case .lost(let why) = state { throw LinkError.lost(why) }
        if state != .closed { await close() }
        move(to: .opening)
        do {
            let (name, limits) = try await channel.open(bus) { [weak self] why in Task { await self?.lose(why) } }
            guard state == .opening else { throw LinkError.notOpen }
            adapter = name
            self.limits = limits
            recent = []
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Connected to a car")
            move(to: .open)
        } catch {
            await channel.close()
            if state == .opening { move(to: .closed) }
            throw error
        }
    }

    public func stopOnClose(_ stop: [UInt8]?, to ecu: ECUAddress) { if state == .open || stop == nil { stops[ecu] = stop } }

    /// Stops running tests first, which takes one short exchange each. After 4 s it closes anyway;
    /// an ECU left alone ends its test by its own session timeout.
    public func close() async {
        if let closer { return await closer.value }
        if state == .open, !stops.isEmpty {
            let task = Task { await stopTests() }
            closer = task
            await task.value
            closer = nil
        }
        await shut()
    }
    private func stopTests() async {
        stopKeeping()
        let limit = Task { [channel] in try await Task.sleep(for: .seconds(4)); await channel.close() }
        for (ecu, stop) in stops {
            for message in [stop, [0x10, 0x01]] {
                _ = try? await turn(timed: false, whileClosing: true) { [channel] _ in try await channel.exchange(message, with: ecu, timing: LinkTiming()) }
            }
        }
        limit.cancel()
    }

    private func shut() async {
        stops = [:]
        stopKeeping()
        relax()
        if case .lost = state {} else { move(to: .closed) }
        await channel.close()
    }

    /// Final: the ECUs have forgotten their session, so a new connection has to start over.
    private func lose(_ why: String) async {
        guard state == .open else { return }
        stops = [:]
        stopKeeping()
        relax()
        move(to: .lost(why))
        await channel.close()
    }

    // MARK: Messages

    public func request(_ payload: [UInt8], to ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8] {
        let reply = try await turn { [channel] limits in
            guard !payload.isEmpty else { throw LinkError.unsupported("The message is empty.") }
            let longest = limits.longestSend(to: ecu)
            guard payload.count <= longest else {
                throw LinkError.unsupported("This adapter can send at most \(longest) bytes to this ECU. The message has \(payload.count).")
            }
            return try await channel.exchange(payload, with: ecu, timing: timing)
        }
        if reply.count >= 3, reply[0] == 0x7F { throw LinkError.refused(service: reply[1], code: reply[2]) }
        return reply
    }

    public func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply] {
        try await turn(timed: false) { [channel] _ in
            guard (1...7).contains(payload.count) else { throw LinkError.unsupported("A broadcast has 1 to 7 bytes.") }
            return try await channel.broadcast(payload, to: functional, window: window)
        }
    }

    /// Waits for its place, then runs to the end even if the caller is cancelled:
    /// a message that is already on its way may act, and its answer must not reach the next request.
    private func turn<T: Sendable>(timed: Bool = true, whileClosing: Bool = false, _ work: @escaping @Sendable (LinkLimits) async throws -> T) async throws -> T {
        try await enter()
        defer { leave() }
        switch state {
        case .open: if closer != nil, !whileClosing { throw LinkError.notOpen }
        case .lost(let why): throw LinkError.lost(why)
        default: throw LinkError.notOpen
        }
        let limits = limits, start = ContinuousClock.now
        do {
            let value = try await Task { try await work(limits) }.value
            if timed { recent = (recent + [ContinuousClock.now - start]).suffix(20) }
            return value
        } catch LinkError.lost(let why) {
            await lose(why)
            throw LinkError.lost(why)
        }
    }

    private func enter() async throws {
        try Task.checkCancellation()
        guard busy else { busy = true; return }
        let id = UUID()
        let mine = await withTaskCancellationHandler {
            await withCheckedContinuation { go in
                if Task.isCancelled { go.resume(returning: false) } else { queue.append((id, go)) }
            }
        } onCancel: { Task { await self.abandon(id) } }
        guard mine else { throw CancellationError() }
        if Task.isCancelled { leave(); throw CancellationError() }
    }
    private func leave() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().go.resume(returning: true) }
    }
    private func abandon(_ id: UUID) {
        guard let at = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: at).go.resume(returning: false)
    }

    // MARK: Keep-alive

    /// Sent from here and never by a timer inside the adapter, so it stops with the app.
    public func keepAlive(_ ecus: [ECUAddress]) {
        guard state == .open, !ecus.isEmpty else { return stopKeeping() }
        kept = ecus
        guard keeper == nil else { return }
        keeper = Task { [weak self, beat] in
            while true {
                do { try await Task.sleep(for: beat) } catch { return }
                guard await self?.keepOnce() == true else { return }
            }
        }
    }
    private func stopKeeping() { kept = []; keeper?.cancel(); keeper = nil }
    private func relax() { activity.map(ProcessInfo.processInfo.endActivity); activity = nil }
    private func keepOnce() async -> Bool {
        for ecu in kept {
            _ = try? await turn(timed: false) { [channel, weak self] _ in
                guard await self?.kept.contains(ecu) == true else { return }
                try await channel.tell([0x3E, 0x80], to: ecu)
            }
        }
        return state == .open && !kept.isEmpty
    }
}
