import Foundation

/// The byte stream to an adapter: a serial port, a Wi-Fi socket, Bluetooth LE, a recording or a pretend adapter.
package protocol LinkWire: Sendable {
    /// Connects and returns everything received, in any chunks. The stream ends when the adapter goes away.
    func open() async throws -> AsyncStream<[UInt8]>
    func write(_ bytes: [UInt8]) async throws
    func close() async
}

/// Any adapter that speaks the ELM327 text commands, over CAN with 11-bit addresses or, experimentally, the K-line.
///
/// Cheap copies differ most in how they handle long messages, so the adapter only moves single CAN frames
/// (CAF0, CFC0) and the splitting, joining and flow control happen here. A 2023 Toyota with a Veepeak BLE
/// is known to work this way, while the adapter's own extra-byte command (CEA) got no data:
/// github.com/roosht3/tpms-relearn, docs/protocol.md.
///
/// Never send a lone carriage return: it makes an ELM327 repeat the last command, which could be a write.
/// A space ends a wait early and is ignored if the wait was already over.
package actor ELM327Channel: LinkChannel {
    private enum Event { case line(String), prompt, gone }
    private enum End { case stopped, idle, failed(String) }

    /// An ECU's first reply can take over 200 ms on a real Toyota, whatever its published limit.
    /// Finished replies end the wait early, so only silence costs this much.
    package static let shortest = Duration.milliseconds(400)
    /// The adapter's own upper limit is 255 x 4 ms.
    private static let longest = Duration.milliseconds(1020)

    package let kind: LinkKind
    private let wires: [@Sendable () -> any LinkWire]
    private let extraSetup: [String]
    private let tuning: Tuning
    private var wire: (any LinkWire)?
    private var reader: Task<Void, Never>?
    private var onLost: @Sendable (String) -> Void = { _ in }

    private var partial = ""
    private var events: [Event] = []
    private var waiter: (id: Int, go: CheckedContinuation<Event?, Never>)?
    private var tickets = 0
    private var connection = 0

    /// Settings to try out on a real adapter (docs/day-one.md). The defaults are the safe ones.
    package struct Tuning: Sendable {
        /// Wait for the first reply to a read. Shorter is faster on adapters that hold replies back, until replies go missing.
        package var readWait: Duration
        /// Asks the adapter to return right after one reply, with a 1 behind the frame.
        package var oneReply: Bool
        package init(readWait: Duration = ELM327Channel.shortest, oneReply: Bool = false) { self.readWait = readWait; self.oneReply = oneReply }
    }

    // What the adapter is set to, to skip repeated commands.
    private var ready = false
    private var target: UInt32?
    private var waitTicks = 0
    private var long = true
    private var hostFlow = true
    /// Set while connected to the K-line.
    private var kLine: KLineStart?
    private var lastHeard = ContinuousClock.now

    /// Each wire is tried in turn until an adapter answers, for serial ports of unknown speed.
    package init(_ wires: [@Sendable () -> any LinkWire], kind: LinkKind = LinkKind(id: "elm327", name: "ELM327"), setup: [String] = [], tuning: Tuning = Tuning()) {
        self.wires = wires; self.kind = kind; extraSetup = setup; self.tuning = tuning
    }

    // MARK: Opening

    package func open(_ bus: LinkBus, lost: @escaping @Sendable (String) -> Void) async throws -> (name: String, limits: LinkLimits) {
        switch bus {
        case .can(bitrate: 500_000, extendedIDs: false), .kLine(baud: 9600, _), .kLine(baud: 10400, _): break
        case .kLine: throw LinkError.unsupported("ELM327 adapters only run the K-line at 9600 or 10400 baud.")
        default: throw LinkError.unsupported("ELM327 adapters are only supported on 500 kbit/s CAN with 11-bit addresses so far.")
        }
        onLost = lost
        var problem: Error = LinkError.lost("No adapter answered.")
        for make in wires {
            do {
                try await connect(make())
                return try await setUp(bus)
            } catch {
                problem = error
                await close()
                if case LinkError.unsupported = error { break }
            }
        }
        throw problem
    }

    private func connect(_ wire: any LinkWire) async throws {
        self.wire = wire
        let incoming = try await wire.open()
        events = []; partial = ""; target = nil; waitTicks = 0
        connection += 1
        let mine = connection
        reader = Task { [weak self] in
            for await bytes in incoming { await self?.received(bytes) }
            await self?.ended(mine)
        }
    }

    private func setUp(_ bus: LinkBus) async throws -> (name: String, limits: LinkLimits) {
        // The first reset can be swallowed by whatever the adapter was doing.
        var banner = try await command("ATZ", patience: .seconds(3), orNothing: true)
        if !banner.contains(where: { $0.contains("ELM") }) { banner = try await command("ATZ", patience: .seconds(3), orNothing: true) }
        guard !banner.isEmpty else { throw LinkError.lost("The device does not answer like an ELM327 adapter.") }
        _ = try await set("ATE0")
        _ = try await set("ATL0")
        _ = try await set("ATS0")
        if case .kLine(let baud, let start) = bus { return try await setUpKLine(baud, start, banner) }
        kLine = nil
        for (text, purpose) in [("ATSP6", "use this car's CAN bus"), ("ATH1", "show which ECU answers"), ("ATCAF0", "send raw frames")] {
            guard try await set(text) else { throw LinkError.unsupported("This adapter cannot \(purpose) (it refuses \(text)).") }
        }
        long = try await set("ATAL")
        hostFlow = try await set("ATCFC0")
        _ = try await set("ATAT0")
        _ = try await set("ATR1")
        for text in extraSetup { _ = try await set(text) }

        let name = try await identify(banner)
        ready = true
        // Without ATAL a frame holds 7 bytes: no first frame fits, and one byte goes to the length.
        let limits = LinkLimits(longestSend: long ? ISOTP.longest : 6, splitsLongMessages: long)
        return (name, limits)
    }
    private func identify(_ banner: [String]) async throws -> String {
        let claimed = banner.first { $0.contains("ELM") } ?? "ELM327"
        return try await command("STI").first { $0.hasPrefix("STN") }.map { "\($0) (\(claimed))" } ?? claimed
    }

    package func close() async {
        ready = false
        reader?.cancel()
        reader = nil
        let wire = wire
        self.wire = nil
        push(.gone)
        await wire?.close()
    }

    // MARK: Messages

    package func exchange(_ payload: [UInt8], with ecu: ECUAddress, timing: LinkTiming) async throws -> [UInt8] {
        if kLine != nil { return try await exchangeOnKLine(payload, ecu, timing) }
        guard let response = ecu.response else { throw LinkError.unsupported("This ECU is on the K-line. Connect to the K-line to reach it.") }
        try await aim(at: ecu.request, hearing: response)
        // Reads answer fast or say "still working". Anything that acts gets the longest wait the adapter has.
        let onlyReads = isRead(payload[0])
        let wait = min(Self.longest, max(timing.reply, onlyReads ? tuning.readWait : Self.longest))
        let frames = ISOTP.frames(payload, extra: ecu.extra)
        // Some adapters pass a reply on only after their whole wait. In the middle of a long message
        // that must stay well under a second, or the ECU gives up.
        try await setWait(frames.count > 1 ? Self.shortest : wait)

        var ear = Ear(request: payload, response: response, extra: ecu.extra, stopAtFirst: hostFlow)
        try await run(text(frames[0]) + (tuning.oneReply && onlyReads && frames.count == 1 ? "1" : "")) { ear.hear($0) }
        var at = 1
        while at < frames.count, ear.answer == nil {
            guard let flow = ear.takeFlow() else { throw LinkError.noReply }
            if flow.status == 1 { try await run("ATMA", until: .now + .seconds(1)) { ear.hear($0) }; continue }
            guard flow.status == 0 else { throw LinkError.unsupported("The ECU has no room for a message of \(payload.count) bytes.") }
            // Some Toyota ECUs want to confirm every single frame (30 01 00).
            let end = flow.block == 0 ? frames.count : min(frames.count, at + flow.block)
            while at < end {
                ear.sending = at + 1 < frames.count
                if !ear.sending { try await setWait(wait) }
                // Between frames of one block nothing answers, so do not wait for it.
                let quick = at + 1 < end
                if flow.gap > 20, flow.gap < 0x80 { try await nap(.milliseconds(Int(flow.gap))) }
                try await run(text(frames[at]), until: quick ? .now + .milliseconds(30) : nil) { ear.hear($0) }
                at += 1
            }
        }
        ear.sending = false

        while true {
            if let answer = ear.answer { return answer }
            if ear.broken { throw LinkError.noReply }
            if ear.owesFlow {
                ear.owesFlow = false
                // A gap keeps slow Bluetooth links from overflowing the adapter on long replies.
                try await run(text(ISOTP.flow(gap: ear.expects > 100 ? 10 : 0, extra: ecu.extra))) { ear.hear($0) }
                if ear.answer == nil, !ear.owesFlow { ear.broken = true }
            } else if let heard = ear.pendingSince, ContinuousClock.now < heard + timing.pending {
                // The adapter stopped listening before the ECU was done. Listen on without sending again.
                try await run("ATMA", until: heard + timing.pending) { ear.hear($0) }
                if ear.answer == nil, !ear.owesFlow, ear.pendingSince == heard { throw LinkError.noReply }
            } else {
                throw LinkError.noReply
            }
        }
    }

    package func broadcast(_ payload: [UInt8], to functional: UInt32, window: Duration) async throws -> [LinkReply] {
        if kLine != nil { throw LinkError.unsupported("Messages to every ECU are not supported on the K-line.") }
        target = nil
        guard try await set(String(format: "ATSH%03X", functional)), try await set("ATCF700"), try await set("ATCM700") else {
            throw LinkError.unsupported("This adapter cannot listen to several ECUs at once.")
        }
        try await setWait(min(Self.longest, max(window, .milliseconds(100))))
        var ears: [UInt32: Ear] = [:]
        try await run(text(ISOTP.frames(payload, extra: nil)[0]), until: .now + window) { id, data in
            guard id != functional else { return false }
            ears[id, default: Ear(request: payload, response: id, extra: nil, stopAtFirst: true)].hear((id, data))
            return false
        }
        // Long replies wait for their go-ahead, one ECU after the other. Their limit is one second.
        for (id, start) in ears.sorted(by: { $0.key < $1.key }) where start.owesFlow {
            var ear = start
            try await aim(at: id - 8, hearing: id)
            try await run(text(ISOTP.flow(extra: nil))) { ear.hear($0) }
            ears[id] = ear
        }
        return ears.sorted { $0.key < $1.key }.compactMap { id, ear in ear.answer.map { LinkReply(source: id, payload: $0) } }
    }

    package func tell(_ payload: [UInt8], to ecu: ECUAddress) async throws {
        // Old ECUs answer 3E 00; 3E 80 came later.
        if kLine != nil { return _ = try? await exchangeOnKLine([payload[0], 0x00], ecu, LinkTiming()) }
        guard let response = ecu.response else { return }
        try await aim(at: ecu.request, hearing: response)
        try await run(text(ISOTP.frames(payload, extra: ecu.extra)[0]), until: .now + .milliseconds(30)) { _ in false }
    }

    private func text(_ frame: [UInt8]) -> String { hexText(long ? frame : Array(frame.prefix(7))) }

    // MARK: K-line, experimental

    /// The most an ELM327 sends in one K-line message.
    package static let longestOnKLine = 7

    /// From the ELM327 data sheet: protocols 3, 4 and 5, pages 34 to 40. The start and the header are the usual KWP2000 ones;
    /// the data names neither.
    private func setUpKLine(_ baud: Int, _ start: KLineStart, _ banner: [String]) async throws -> (name: String, limits: LinkLimits) {
        let number = switch start { case .fast: "ATSP5"; case .slow: "ATSP4"; case .slow9141: "ATSP3" }
        for text in [number, "ATH1", baud == 9600 ? "ATIB96" : "ATIB10"] {
            guard try await set(text) else { throw LinkError.unsupported("This adapter cannot use this K-line (it refuses \(text)).") }
        }
        // Old ECUs answer the 5 baud start with other bytes than the law asks for.
        if start != .fast { _ = try await set("ATKW0") }
        _ = try await set("ATAL")
        _ = try await set("ATAT0")
        let name = try await identify(banner)
        kLine = start
        ready = true
        return (name + ", K-line (experimental)", LinkLimits(longestSend: Self.longestOnKLine, longestReply: 255, splitsLongMessages: false, kLine: true, isExperimental: true))
    }

    /// Each ECU is woken by itself. After 4 s of silence it may have gone back to sleep, so it is woken again.
    /// The adapter's own keep-alive is off: it would go on when this app is gone.
    private func wake(_ ecu: ECUAddress, _ start: KLineStart) async throws {
        guard target != ecu.request || ContinuousClock.now - lastHeard > .seconds(4) else { return }
        target = nil
        _ = try await set("ATPC")
        let head = start == .slow9141 ? "68" : "80"
        guard try await set(String(format: "ATSH\(head)%02XF1", ecu.request)) else { throw LinkError.unsupported("This adapter cannot address single ECUs (it refuses ATSH).") }
        if start != .fast, try await !set(String(format: "ATIIA%02X", ecu.request)) { throw LinkError.unsupported("This adapter cannot wake single ECUs (it refuses ATIIA).") }
        guard try await command(start == .fast ? "ATFI" : "ATSI", patience: .seconds(8)).contains(where: { $0.hasSuffix("OK") }) else { throw LinkError.noReply }
        _ = try await set("ATSW00")
        target = ecu.request
        lastHeard = .now
    }

    private func exchangeOnKLine(_ payload: [UInt8], _ ecu: ECUAddress, _ timing: LinkTiming) async throws -> [UInt8] {
        guard let kLine, ecu.response == nil, ecu.request <= 0xFF else { throw LinkError.unsupported("This ECU is not on the K-line.") }
        try await wake(ecu, kLine)
        try await setWait(Self.longest)
        var answer: [UInt8]?, pendingSince: ContinuousClock.Instant?
        func hear(_ message: (id: UInt32, data: [UInt8])) -> Bool {
            guard message.id == ecu.request else { return false }
            switch Verdict.on(message.data, to: payload) {
            case .answer: answer = message.data; return true
            case .pending: pendingSince = .now; return false
            case .stray: return false
            }
        }
        try await run(hexText(payload), hear: hear)
        while answer == nil, let since = pendingSince, ContinuousClock.now < since + timing.pending {
            try await run("ATMA", until: since + timing.pending, hear: hear)
            if pendingSince == since { break }
        }
        lastHeard = .now
        guard let answer else { target = nil; throw LinkError.noReply }
        return answer
    }

    /// "84F140C1E98F.." is format and length, receiver, sender, message, checksum. "48 6B .." is ISO 9141-2, without a length.
    package static func kLineMessage(_ line: String) -> (id: UInt32, data: [UInt8])? {
        guard let bytes = hexBytes(line), bytes.count >= 5, bytes.dropLast().reduce(0, &+) == bytes.last else { return nil }
        if bytes[0] == 0x48 { return (UInt32(bytes[2]), Array(bytes[3..<(bytes.count - 1)])) }
        let short = Int(bytes[0] & 0x3F), head = short == 0 ? 4 : 3, count = short == 0 ? Int(bytes[3]) : short
        guard bytes[0] & 0x80 != 0, bytes[1] == 0xF1, count > 0, bytes.count == head + count + 1 else { return nil }
        return (UInt32(bytes[2]), Array(bytes[head..<(head + count)]))
    }

    // MARK: Commands

    private func aim(at request: UInt32, hearing response: UInt32) async throws {
        guard target != request else { return }
        target = nil
        guard try await set(String(format: "ATSH%03X", request)) else { throw LinkError.unsupported("This adapter cannot address single ECUs (it refuses ATSH).") }
        var heard = try await set(String(format: "ATCRA%03X", response))
        if !heard {
            let id = try await set(String(format: "ATCF%03X", response)), mask = try await set("ATCM7FF")
            heard = id && mask
        }
        guard heard else { throw LinkError.unsupported("This adapter cannot listen to single ECUs (it refuses ATCRA).") }
        target = request
    }

    private func setWait(_ wait: Duration) async throws {
        let ticks = min(255, Int((wait / .milliseconds(4)).rounded(.up)))
        guard ticks != waitTicks else { return }
        if try await set(String(format: "ATST%02X", ticks)) { waitTicks = ticks }
    }

    private func set(_ text: String) async throws -> Bool { try await command(text).contains { $0.hasSuffix("OK") } }

    /// Sends a command and returns its lines, without the echo some copies cannot switch off.
    private func command(_ text: String, patience: Duration = .seconds(2), orNothing: Bool = false) async throws -> [String] {
        try await start(text)
        var lines: [String] = []
        while true {
            switch await next(by: .now + patience) {
            case .line(let line): if line != text { lines.append(line) }
            case .prompt: return lines
            case .gone: throw closedError
            case nil:
                if orNothing { return lines }
                throw LinkError.lost("The adapter stopped answering.")
            }
        }
    }

    /// Sends a frame, or ATMA to only listen, and passes on each frame heard until `hear` returns true,
    /// `until` passes, or the adapter's own wait ends.
    @discardableResult
    private func run(_ text: String, until limit: ContinuousClock.Instant? = nil, hear: ((id: UInt32, data: [UInt8])) -> Bool) async throws -> End {
        try await start(text)
        var end = End.idle, stopping = false, heardEnough = false
        // Without a prompt this long after the wait must be over, the adapter is gone.
        func latest() -> ContinuousClock.Instant { max(limit ?? .now, .now + Self.longest) + .seconds(2) }
        var silence = latest()
        while true {
            let event = await next(by: stopping ? silence : min(limit ?? silence, silence))
            switch event {
            case .prompt:
                if case .failed(let why) = end, why == "?" { throw LinkError.unsupported("The adapter refuses to send this message.") }
                return end
            case .gone: throw closedError
            case .line(let line):
                if !stopping { silence = latest() }
                if line == text || line == "NO DATA" || line == "STOPPED" || line.hasPrefix("BUS INIT") && line.hasSuffix("OK") { continue }
                if let frame = kLine == nil ? Self.frame(line) : Self.kLineMessage(line) {
                    // Frames held back by the adapter can still arrive after `until` ended the wait.
                    if !heardEnough, hear(frame) {
                        heardEnough = true
                        end = .stopped
                        if !stopping { stopping = true; try await send(" ") }
                    }
                } else if Self.restarted(line) {
                    // A restart forgets every setting, and the car may have been without the keep-alive.
                    throw LinkError.lost("The adapter restarted: \(line).")
                } else {
                    // CAN ERROR, BUFFER FULL, <RX ERROR and so on: nothing usable, and it is unclear what the ECU got.
                    end = .failed(line)
                }
            case nil:
                if !stopping, let limit, ContinuousClock.now >= limit {
                    stopping = true
                    silence = .now + .seconds(2)
                    try await send(" ")
                } else if ContinuousClock.now >= silence {
                    throw LinkError.lost("The adapter stopped answering.")
                }
            }
        }
    }

    /// "7580562103700" is ID 758 and its bytes. An 11-bit ID makes the number of digits odd.
    private static func frame(_ line: String) -> (id: UInt32, data: [UInt8])? {
        let digits = line.filter { $0 != " " }
        guard digits.count >= 5, digits.count.isMultiple(of: 2) == false, let id = UInt32(digits.prefix(3), radix: 16),
              let data = hexBytes(String(digits.dropFirst(3))) else { return nil }
        return (id, data)
    }
    private static func restarted(_ line: String) -> Bool { ["ELM327", "LV RESET", "ACT ALERT", "LP ALERT", "LOW POWER"].contains { line.contains($0) } }

    private var closedError: LinkError { wire == nil ? .notOpen : .lost("The connection to the adapter dropped.") }

    private func start(_ text: String) async throws {
        if events.contains(where: { if case .gone = $0 { true } else { false } }) { throw closedError }
        events = []
        try await send(text + "\r")
    }
    private func send(_ text: String) async throws {
        guard let wire else { throw LinkError.notOpen }
        do { try await wire.write(Array(text.utf8)) } catch { throw LinkError.lost("The connection to the adapter dropped.") }
    }

    // MARK: Receiving

    private func received(_ bytes: [UInt8]) {
        for byte in bytes {
            switch byte {
            case 0: break  // The data sheet says to ignore these.
            case 10, 13: flush()
            case UInt8(ascii: ">"): flush(); push(.prompt)
            default: partial.append(Character(UnicodeScalar(byte)))
            }
        }
    }
    private func flush() {
        let line = partial.trimmingCharacters(in: .whitespaces)
        partial = ""
        if !line.isEmpty { push(.line(line)) }
    }
    private func ended(_ which: Int) {
        guard wire != nil, which == connection else { return }
        push(.gone)
        if ready { onLost("The connection to the adapter dropped.") }
    }
    private func push(_ event: Event) {
        if let waiter { self.waiter = nil; waiter.go.resume(returning: event) } else { events.append(event) }
    }
    private func next(by deadline: ContinuousClock.Instant) async -> Event? {
        if !events.isEmpty { return events.removeFirst() }
        tickets += 1
        let id = tickets
        let timer = Task { try? await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous); expire(id) }
        defer { timer.cancel() }
        return await withCheckedContinuation { waiter = (id, $0) }
    }
    private func expire(_ id: Int) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.go.resume(returning: nil)
    }
}
