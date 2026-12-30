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
    private let car: VirtualCar
    private var output: AsyncStream<[UInt8]>.Continuation?
    private var input: [UInt8] = []
    private var main: Task<Void, Never>?
    private var line = "", last = ""
    private var echo = true, spaces = true, headers = false, formatting = true, long = false, autoFlow = true
    private var header: UInt32 = 0x7DF, filter: UInt32 = 0x7E8, mask: UInt32 = 0x7F8, wait = Duration.milliseconds(200)
    private var framesSent = 0
    // K-line: protocol 3, 4 or 5, else CAN.
    private var bitProtocol = 6, baud = 10400, startAddress: UInt32 = 0x33, kHeader: [UInt8] = [0xC1, 0x33, 0xF1], isAwake = false
    /// Commands received, for tests. A lone carriage return shows as the command it repeats.
    package private(set) var commands: [String] = []

    package init(_ model: Model, car: VirtualCar, block: Int = 0) { self.model = model; self.car = car; bus = CarBus(car, block: block) }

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
            if text == "ATMA" { await listen(for: nil) }
            else if text == "ATFI" || text == "ATSI" { await say(await wake(slow: text == "ATSI") + "\r\r>") }
            else { await say(command(text) + "\r\r>") }
        } else if bitProtocol < 6 {
            if let bytes = hexBytes(text), (1...7).contains(bytes.count) { await sendOnKLine(bytes) } else { await say("?\r\r>") }
        } else if text.count % 2 == 1, text.count > 2, let count = text.last?.hexDigitValue, let bytes = hexBytes(String(text.dropLast())), bytes.count <= (long ? 8 : 7) {
            // A single digit behind the data: how many replies to wait for.
            await send(bytes, replies: count)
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
        case "ATL0", "ATAT0", "ATAT1", "ATR1", "ATKW0", "ATSW00": break
        case "ATSP3", "ATSP4", "ATSP5", "ATSP6": bitProtocol = Int(text.suffix(1))!; isAwake = false
        case "ATPC": isAwake = false
        case "ATIB96": baud = 9600
        case "ATIB10": baud = 10400
        default:
            if text.hasPrefix("ATSH"), text.count == 10, let bytes = hexBytes(String(text.dropFirst(4))) { kHeader = bytes }
            else if text.hasPrefix("ATIIA"), let id = number(5) { startAddress = id }
            else if text.hasPrefix("ATSH"), let id = number(4) { header = id }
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
        bitProtocol = 6; baud = 10400; startAddress = 0x33; kHeader = [0xC1, 0x33, 0xF1]; isAwake = false
    }

    private func wake(slow: Bool) async -> String {
        guard slow == (bitProtocol != 5), bitProtocol < 6 else { return "?" }
        let start: KLineStart = bitProtocol == 3 ? .slow9141 : slow ? .slow : .fast
        try? await nap(.milliseconds(slow ? 2300 : 80))
        isAwake = await car.wake(slow ? startAddress : UInt32(kHeader[1]), baud: baud, start: start.rawValue)
        return "BUS INIT: " + (slow ? "..." : "") + (isAwake ? "OK" : "ERROR")
    }
    private func sendOnKLine(_ bytes: [UInt8]) async {
        if !isAwake {
            let result = await wake(slow: bitProtocol != 5)
            guard isAwake else { return await say(result + "\r\r>") }
            await say(result + "\r")
        }
        framesSent += 1
        let start = ContinuousClock.now, from = UInt32(kHeader[1])
        var heard = "", count = 0
        for reply in await car.receiveOnKLine(bytes, at: from) where reply.after <= wait {
            while .now < start + reply.after {
                if !input.isEmpty { input.removeFirst(); return await say(heard + "STOPPED\r\r>") }
                try? await nap(.milliseconds(1))
            }
            let head: [UInt8] = bitProtocol == 3 ? [0x48, 0x6B, UInt8(from)]
                : reply.payload.count < 0x40 ? [0x80 | UInt8(reply.payload.count), 0xF1, UInt8(from)] : [0x80, 0xF1, UInt8(from), UInt8(reply.payload.count)]
            let whole = head + reply.payload
            let line = (whole + [whole.reduce(0, &+)]).map { String(format: "%02X", $0) }.joined(separator: spaces ? " " : "") + "\r"
            if model.holdsReplies { heard += line } else { await say(line) }
            count += 1
        }
        let end = ContinuousClock.now + wait
        while .now < end {
            if !input.isEmpty { input.removeFirst(); return await say(heard + "STOPPED\r\r>") }
            try? await nap(.milliseconds(1))
            if Task.isCancelled { return }
        }
        await say(heard + (count == 0 ? "NO DATA\r" : "") + "\r>")
    }

    private func send(_ bytes: [UInt8], replies: Int = .max) async {
        framesSent += 1
        if let limit = model.restartsAfter, framesSent > limit {
            reset()
            framesSent = 0
            return await say("\r\r\(model.banner)\r\r>")
        }
        let data = formatting ? [UInt8(bytes.count)] + bytes : bytes
        let sent = ContinuousClock.now
        await bus.transmit(header, data + Array(repeating: 0, count: max(0, 8 - data.count)))
        await listen(for: wait, replies: replies, from: sent)
    }

    /// Frames that arrive while nobody listens are gone, as with a real adapter. After sending it listens at once,
    /// however long this Mac takes to get here.
    private func listen(for wait: Duration?, replies: Int = .max, from start: ContinuousClock.Instant = .now) async {
        var heard = "", count = 0, used = 0
        var deadline = wait.map { ContinuousClock.now + $0 }
        bus.drop(before: start - .milliseconds(2))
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
                if count >= replies { return await say(heard + "\r>") }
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

/// A pretend adapter that moves single CAN frames, such as a J2534 cable.
package actor FakeCANPort: CANPort {
    private let bus: CarBus
    private var pump: Task<Void, Never>?
    private var output: AsyncStream<CANFrame>.Continuation?
    package init(car: VirtualCar, block: Int = 0) { bus = CarBus(car, block: block) }

    package func open(bitrate: Int) throws -> (name: String, frames: AsyncStream<CANFrame>) {
        guard bitrate == 500_000 else { throw LinkError.lost("no traffic at \(bitrate)") }
        let (stream, continuation) = AsyncStream.makeStream(of: CANFrame.self)
        output = continuation
        pump = Task { while !Task.isCancelled { step(); try? await nap(.milliseconds(1)) } }
        return ("Pretend J2534 cable", stream)
    }
    private func step() { while let frame = bus.next(at: .now) { output?.yield(CANFrame(id: frame.id, data: frame.data)) } }
    package func send(_ frames: [CANFrame]) async throws {
        guard output != nil else { throw LinkError.lost("unplugged") }
        for frame in frames { await bus.transmit(frame.id, frame.data) }
    }
    package func close() { pump?.cancel(); output?.finish(); output = nil }
    package func unplug() { close() }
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
