import Foundation

package struct CANFrame: Equatable, Sendable {
    package let id: UInt32, data: [UInt8]
    package init(id: UInt32, data: [UInt8]) { self.id = id; self.data = data }
}

/// An adapter that moves single CAN frames and nothing more.
package protocol CANPort: Sendable {
    /// Connects and returns what is received. The stream ends when the adapter goes away.
    func open(bitrate: Int) async throws -> (name: String, frames: AsyncStream<CANFrame>)
    /// Returns once the frames are out. Throws `noReply` when no ECU took them off the bus, `lost` when the adapter is gone.
    func send(_ frames: [CANFrame]) async throws
    func close() async
}

/// Splits and joins messages for adapters that only move CAN frames, such as J2534 cables.
/// Doing it here gives every cable the same behavior, also for the extra byte of gateway ECUs, which cables rarely support.
package actor CANChannel: LinkChannel {
    package let kind: LinkKind
    private let port: any CANPort
    private var isOpen = false, isLost = false
    private var reader: Task<Void, Never>?
    private var inbox: [CANFrame] = []
    private var waiter: (id: Int, go: CheckedContinuation<Void, Never>)?
    private var tickets = 0, connection = 0

    package init(_ port: any CANPort, kind: LinkKind) { self.port = port; self.kind = kind }

    package func open(_ bus: LinkBus, lost: @escaping @Sendable (String) -> Void) async throws -> (name: String, limits: LinkLimits) {
        switch bus {
        case .can(let bitrate, extendedIDs: false):
            let (name, frames) = try await port.open(bitrate: bitrate)
            isOpen = true; isLost = false; inbox = []
            connection += 1
            let mine = connection
            reader = Task { [weak self] in
                for await frame in frames { await self?.received(frame) }
                if await self?.ended(mine) == true { lost(Self.gone) }
            }
            return (name, LinkLimits(longestSend: ISOTP.longest))
        case .can: throw LinkError.unsupported("29-bit addresses are not supported.")
        case .kLine: throw LinkError.unsupported("The K-line is not supported with this adapter. Its driver has never been answered by a K-line ECU either.")
        }
    }
    private static let gone = "The connection to the adapter dropped."

    package func close() async {
        isOpen = false
        reader?.cancel()
        reader = nil
        wakeUp()
        await port.close()
    }
    private func ended(_ which: Int) -> Bool {
        guard isOpen, which == connection else { return false }
        isLost = true
        wakeUp()
        return true
    }
    private func received(_ frame: CANFrame) { inbox.append(frame); wakeUp() }
    private func wakeUp() { let go = waiter?.go; waiter = nil; go?.resume() }

    private func check() throws {
        if isLost { throw LinkError.lost(Self.gone) }
        if !isOpen { throw LinkError.notOpen }
    }

    /// The next frame, or nil at the deadline.
    private func next(by deadline: ContinuousClock.Instant) async throws -> CANFrame? {
        while true {
            try check()
            if !inbox.isEmpty { return inbox.removeFirst() }
            guard ContinuousClock.now < deadline else { return nil }
            tickets += 1
            let id = tickets
            let timer = Task { try? await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous); expire(id) }
            await withCheckedContinuation { waiter = (id, $0) }
            timer.cancel()
        }
    }
    private func expire(_ id: Int) { if waiter?.id == id { wakeUp() } }

    private func send(_ frames: some Sequence<[UInt8]>, to id: UInt32) async throws {
        try check()
        try await port.send(frames.map { CANFrame(id: id, data: $0) })
    }

    // MARK: Messages

    /// Between the frames of one message ISO 15765-2 allows a second.
    private static let step = Duration.seconds(1)

    package func exchange(_ payload: [UInt8], with ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8] {
        guard let response = ecu.response else { throw LinkError.unsupported("This ECU is on the K-line, which is not supported with this adapter.") }
        let frames = ISOTP.frames(payload, extra: ecu.extra)
        var ear = Ear(request: payload, response: response, extra: ecu.extra, stopAtFirst: true)
        inbox = []
        try await send(frames.prefix(1), to: ecu.request)
        var at = 1
        while at < frames.count, ear.answer == nil {
            guard let frame = try await next(by: .now + Self.step) else { throw LinkError.noReply }
            ear.hear((frame.id, frame.data))
            guard let flow = ear.takeFlow(), flow.status != 1 else { continue }
            guard flow.status == 0 else { throw LinkError.unsupported("The ECU has no room for a message of \(payload.count) bytes.") }
            let end = flow.block == 0 ? frames.count : min(frames.count, at + flow.block)
            // 1 to 127 ms, or F1 to F9 for less than one.
            let gap = flow.gap == 0 ? 0 : flow.gap < 0x80 ? Int(flow.gap) : 1
            if gap == 0 { try await send(frames[at..<end], to: ecu.request) }
            else { for frame in frames[at..<end] { try await nap(.milliseconds(gap)); try await send([frame], to: ecu.request) } }
            at = end
        }
        ear.sending = false

        // Real Toyota ECUs have been seen taking over 200 ms, and writes longer.
        var deadline = ContinuousClock.now + max(timing.reply, isRead(payload[0]) ? ELM327Channel.shortest : Self.step)
        while true {
            if let answer = ear.answer { return answer }
            if ear.broken { throw LinkError.noReply }
            if ear.owesFlow {
                ear.owesFlow = false
                try await send([ISOTP.flow(extra: ecu.extra)], to: ecu.request)
                deadline = .now + Self.step
            }
            guard let frame = try await next(by: deadline) else { throw LinkError.noReply }
            let before = ear.pendingSince
            ear.hear((frame.id, frame.data))
            if let pending = ear.pendingSince, pending != before { deadline = pending + timing.pending }
            else if frame.id == response, ear.expects > 0, !ear.owesFlow { deadline = max(deadline, .now + Self.step) }
        }
    }

    package func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply] {
        inbox = []
        try await send(ISOTP.frames(payload, extra: nil).prefix(1), to: functional)
        let end = ContinuousClock.now + window
        var ears: [UInt32: Ear] = [:]
        // Long replies that started in time may finish.
        while let frame = try await next(by: ears.values.contains { $0.expects > 0 && $0.answer == nil } ? end + Self.step : end) {
            guard frame.id != functional, frame.id >= 0x708 else { continue }
            var ear = ears[frame.id] ?? Ear(request: payload, response: frame.id, extra: nil, stopAtFirst: true)
            ear.hear((frame.id, frame.data))
            if ear.owesFlow { ear.owesFlow = false; try await send([ISOTP.flow(extra: nil)], to: frame.id - 8) }
            ears[frame.id] = ear
            if ContinuousClock.now >= end, !ears.values.contains(where: { $0.expects > 0 && $0.answer == nil }) { break }
        }
        return ears.sorted { $0.key < $1.key }.compactMap { id, ear in ear.answer.map { LinkReply(source: id, payload: $0) } }
    }

    package func tell(_ payload: [UInt8], to ecu: ECUAddress) async throws { try await send(ISOTP.frames(payload, extra: ecu.extra).prefix(1), to: ecu.request) }
}
