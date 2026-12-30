import Foundation
import TechstreamLink

/// A pretend ELM327 wired to the virtual car, frame by frame, with the faults real copies have.
/// It follows the ELM327 v2.2 data sheet where that is clear. It proves the driver's logic, not a real adapter.
package actor FakeELM: LinkWire {
    package struct Model: Sendable {
        package var banner = "ELM327 v2.2"
        /// Answer to STI. Only real STN chips know the command.
        package var chip: String?
        /// Commands answered with "?".
        package var refuses: [String] = []
        /// Says OK to ATE0 but keeps echoing.
        package var alwaysEchoes = false
        /// Holds a reply back until its own wait is over.
        package var holdsReplies = false
        /// Text buffer. Long replies end in BUFFER FULL beyond it.
        package var buffer = 100_000
        /// Each way, for the radio.
        package var delay = Duration.milliseconds(1)
        package var chunk = 512
        /// Restarts after this many sent frames.
        package var restartsAfter: Int?

        package static let genuine = Model()
        package static let stn: Model = { var m = Model(); m.banner = "ELM327 v1.4b"; m.chip = "STN2255 v5.7.2"; m.delay = .milliseconds(8); m.chunk = 180; return m }()
        /// BLE copy that needs our own flow control and only passes replies on after its wait.
        package static let lateBLE: Model = { var m = Model(); m.banner = "ELM327 v1.5"; m.refuses = ["ATCEA", "ATCTM"]; m.holdsReplies = true; m.delay = .milliseconds(15); m.chunk = 20; return m }()
        /// The cut-down "v2.1": no long messages, no spaces-off, no adaptive timing, echo stuck on.
        package static let cutDown: Model = { var m = Model(); m.banner = "ELM327 v2.1"; m.refuses = ["ATAL", "ATS0", "ATAT", "ATCFC", "ATCRA", "ATR", "ATCEA", "ATCTM"]; m.alwaysEchoes = true; m.delay = .milliseconds(20); m.chunk = 20; return m }()
        package static let all: [(name: String, model: Model)] = [("genuine", .genuine), ("stn", .stn), ("late-ble", .lateBLE), ("cut-down", .cutDown)]
    }

    private let model: Model
    private let bus: CarBus
    private var output: AsyncStream<[UInt8]>.Continuation?
    private var input: [UInt8] = []
    private var main: Task<Void, Never>?
    private var line = "", last = ""
    private var echo = true, spaces = true, headers = false, formatting = true, long = false, autoFlow = true
    private var header: UInt32 = 0x7DF, filter: UInt32 = 0x7E8, mask: UInt32 = 0x7F8, wait = Duration.milliseconds(200)
    private var framesSent = 0
    /// Commands received, for tests. A lone carriage return shows as the command it repeats.
    package private(set) var commands: [String] = []

    package init(_ model: Model, car: VirtualCar, block: Int = 0) { self.model = model; bus = CarBus(car, block: block) }

    package func open() -> AsyncStream<[UInt8]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        output = continuation
        main = Task { while !Task.isCancelled { await step() } }
        return stream
    }
    package func write(_ bytes: [UInt8]) async throws {
        guard output != nil else { throw LinkError.lost("unplugged") }
        try await nap(model.delay)
        input += bytes
    }
    package func close() { main?.cancel(); output?.finish(); output = nil }
    package func unplug() { close() }

    private func say(_ text: String) async {
        try? await nap(model.delay)
        let bytes = Array(text.utf8)
        for at in stride(from: 0, to: bytes.count, by: model.chunk) { output?.yield(Array(bytes[at..<min(at + model.chunk, bytes.count)])) }
    }

    private func step() async {
        guard !input.isEmpty else { try? await nap(.milliseconds(1)); return }
        let byte = input.removeFirst()
        if byte != 13 { line.append(Character(UnicodeScalar(byte))); return }
        let typed = line
        line = ""
        var text = typed.uppercased().filter { $0 != " " }
        if text.isEmpty { text = last }  // The data sheet: a lone return repeats the last command.
        last = text
        commands.append(text)
        if echo { await say(typed + "\r") }
        if text.hasPrefix("AT") || text.hasPrefix("ST") {
            if text == "ATMA" { await listen(for: nil) } else { await say(command(text) + "\r\r>") }
        } else if let bytes = hexBytes(text), !bytes.isEmpty, bytes.count <= (long ? 8 : 7) {
            await send(bytes)
        } else {
            await say("?\r\r>")
        }
    }

    private func command(_ text: String) -> String {
        guard !model.refuses.contains(where: text.hasPrefix) else { return "?" }
        func number(_ from: Int) -> UInt32? { UInt32(text.dropFirst(from), radix: 16) }
        switch text {
        case "ATZ": reset(); return "\r" + model.banner
        case "ATI": return model.banner
        case "STI": return model.chip ?? "?"
        case "ATE0": echo = model.alwaysEchoes
        case "ATS0": spaces = false
        case "ATH1": headers = true
        case "ATCAF0": formatting = false
        case "ATAL": long = true
        case "ATCFC0": autoFlow = false
        case "ATL0", "ATSP6", "ATAT0", "ATR1": break
        default:
            if text.hasPrefix("ATSH"), let id = number(4) { header = id }
            else if text.hasPrefix("ATCRA"), let id = number(5) { filter = id; mask = 0x7FF }
            else if text.hasPrefix("ATCF"), let id = number(4) { filter = id }
            else if text.hasPrefix("ATCM"), let id = number(4) { mask = id }
            else if text.hasPrefix("ATST"), let ticks = number(4) { wait = .milliseconds(4 * Int(ticks)) }
            else { return "?" }
        }
        return "OK"
    }
    private func reset() {
        echo = true; spaces = true; headers = false; formatting = true; long = false; autoFlow = true
        header = 0x7DF; filter = 0x7E8; mask = 0x7F8; wait = .milliseconds(200)
    }

    private func send(_ bytes: [UInt8]) async {
        framesSent += 1
        if let limit = model.restartsAfter, framesSent > limit {
            reset()
            framesSent = 0
            return await say("\r\r\(model.banner)\r\r>")
        }
        let data = formatting ? [UInt8(bytes.count)] + bytes : bytes
        await bus.transmit(header, data + Array(repeating: 0, count: max(0, 8 - data.count)))
        await listen(for: wait)
    }

    /// Frames that arrive while nobody listens are gone, as with a real adapter.
    private func listen(for wait: Duration?) async {
        var heard = "", count = 0, used = 0
        var deadline = wait.map { ContinuousClock.now + $0 }
        bus.drop(before: .now - .milliseconds(2))
        while true {
            while let frame = bus.next(at: .now) {
                guard frame.id & mask == filter & mask else { continue }
                count += 1
                deadline = wait.map { .now + $0 }
                let bytes = frame.data.map { String(format: "%02X", $0) }
                let shown = (headers ? [String(format: "%03X", frame.id)] : []) + bytes
                let text = shown.joined(separator: spaces ? " " : "") + "\r"
                used += text.count
                if used > model.buffer { return await say(heard + "BUFFER FULL\r\r>") }
                if model.holdsReplies { heard += text } else { await say(text) }
                if autoFlow, wait != nil, frame.data[0] >> 4 == 1 { await bus.transmit(header, [0x30, 0, 0, 0, 0, 0, 0, 0]) }
            }
            if !input.isEmpty {
                input.removeFirst()
                return await say(heard + "STOPPED\r\r>")
            }
            if let deadline, ContinuousClock.now >= deadline {
                return await say(heard + (count == 0 ? "NO DATA\r" : "") + "\r>")
            }
            try? await nap(.milliseconds(1))
            if Task.isCancelled { return }
        }
    }
}

/// The car's side of the CAN bus: takes frames, splits and joins messages as an ECU does.
private final class CarBus {
    private struct Key: Hashable { let id: UInt32, extra: UInt8? }
    private let car: VirtualCar, block: Int
    private var queue: [(at: ContinuousClock.Instant, id: UInt32, data: [UInt8])] = []
    private var incoming: [Key: (parts: ISOTP.Assembler, last: ContinuousClock.Instant, count: Int)] = [:]
    private var outgoing: [Key: (frames: [[UInt8]], until: ContinuousClock.Instant)] = [:]

    init(_ car: VirtualCar, block: Int) { self.car = car; self.block = block }

    func next(at now: ContinuousClock.Instant) -> (id: UInt32, data: [UInt8])? {
        guard let first = queue.first, first.at <= now else { return nil }
        queue.removeFirst()
        return (first.id, first.data)
    }
    func drop(before time: ContinuousClock.Instant) { queue.removeAll { $0.at < time } }
    private func add(_ data: [UInt8], from id: UInt32, at time: ContinuousClock.Instant) {
        queue.insert((time, id, data), at: queue.firstIndex { $0.at > time } ?? queue.endIndex)
    }

    func transmit(_ id: UInt32, _ data: [UInt8]) async {
        let now = ContinuousClock.now, extra = id == 0x750 ? data[0] : nil, key = Key(id: id, extra: extra)
        func flow() { add(ISOTP.flow(block: UInt8(block), extra: extra), from: id + 8, at: now + .milliseconds(3)) }
        switch ISOTP.parse(data, extra: extra) {
        case .single(let message): await deliver(message, key)
        case .first(let total, let bytes):
            guard await car.listens(at: id, extra: extra) else { return }
            incoming[key] = (ISOTP.Assembler(total: total, bytes), now, 0)
            flow()
        case .next(let number, let bytes):
            // An ECU gives up when the next frame takes a second.
            guard var part = incoming.removeValue(forKey: key), now - part.last < .seconds(1) else { return }
            switch part.parts.add(number, bytes) {
            case .whole(let message): await deliver(message, key)
            case .more:
                part.last = now
                part.count += 1
                incoming[key] = part
                if block > 0, part.count % block == 0 { flow() }
            case .broken: break
            }
        case .flow(_, let limit, let gap):
            guard var rest = outgoing.removeValue(forKey: key), now < rest.until else { return }
            let count = limit == 0 ? rest.frames.count : min(limit, rest.frames.count)
            for (index, frame) in rest.frames.prefix(count).enumerated() {
                add(frame, from: id + 8, at: now + .milliseconds(1) + .milliseconds(Int(gap) * index))
            }
            rest.frames.removeFirst(count)
            rest.until = now + .seconds(1)
            if !rest.frames.isEmpty { outgoing[key] = rest }
        case nil: break
        }
    }

    private func deliver(_ message: [UInt8], _ key: Key) async {
        let now = ContinuousClock.now
        for reply in await car.receive(message, at: key.id, extra: key.extra) {
            var frames = ISOTP.frames(reply.payload, extra: reply.extra)
            add(frames.removeFirst(), from: reply.source, at: now + reply.after)
            // Go-aheads go to the ECU's own request address, also after a message to everyone.
            if !frames.isEmpty { outgoing[Key(id: reply.source - 8, extra: reply.extra)] = (frames, now + reply.after + .seconds(1)) }
        }
    }
}
