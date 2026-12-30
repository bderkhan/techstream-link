import Foundation

/// A capture is a text file with one JSON object per line: first a note on where it comes from, then what was
/// sent ("tx") and received ("rx") with the milliseconds since the start. A drive becomes a test this way.
package struct CaptureLine: Codable, Sendable {
    package var note: String?, simulated: Bool?, setup: [String]?, ms: Int?, tx: String?, rx: String?
    package init(note: String? = nil, simulated: Bool? = nil, setup: [String]? = nil, tx: String? = nil, rx: String? = nil) {
        self.note = note; self.simulated = simulated; self.setup = setup; self.tx = tx; self.rx = rx
    }
}

/// Passes everything through and writes it down when the connection closes, with the VIN hidden.
package actor RecordingWire: LinkWire {
    private let inner: any LinkWire, url: URL, start = ContinuousClock.now
    private let head: CaptureLine, keepVIN: Bool
    private var lines: [CaptureLine] = []

    package init(_ inner: any LinkWire, to url: URL, note: String, simulated: Bool, setup: [String] = [], keepVIN: Bool = false) throws {
        self.inner = inner; self.url = url; self.keepVIN = keepVIN
        head = CaptureLine(note: note, simulated: simulated, setup: setup.isEmpty ? nil : setup)
        // Shows a wrong path before the drive, not after it.
        try Data().write(to: url)
    }
    private func add(_ line: CaptureLine) {
        var line = line
        line.ms = Int((ContinuousClock.now - start) / .milliseconds(1))
        lines.append(line)
    }
    private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    package func open() async throws -> AsyncStream<[UInt8]> {
        let incoming = try await inner.open()
        return AsyncStream { continuation in
            Task {
                for await bytes in incoming { self.add(CaptureLine(rx: self.text(bytes))); continuation.yield(bytes) }
                continuation.finish()
            }
        }
    }
    package func write(_ bytes: [UInt8]) async throws { add(CaptureLine(tx: text(bytes))); try await inner.write(bytes) }
    package func close() async {
        await inner.close()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = ([head] + (keepVIN ? lines : hidingVIN(lines))).compactMap { try? encoder.encode($0) }
        try? Data(data.joined(separator: [10]) + [10]).write(to: url)
    }
}

/// Replaces the VIN in what an ELM327 sent, with an X for every character, so the lengths and the playback stay the same.
/// It arrives split over several CAN frames, and the text of a frame can be split over several packets.
package func hidingVIN(_ lines: [CaptureLine]) -> [CaptureLine] {
    typealias Place = (line: Int, at: Int)
    var texts = lines.map { Array(($0.rx ?? "").utf8) }
    // Every byte of every frame, with the places of its two digits.
    var frames: [(id: UInt32, bytes: [(value: UInt8, high: Place, low: Place)])] = []
    var digits: [(value: Int, place: Place)] = [], isFrame = true
    func finish() {
        if isFrame, digits.count >= 5, digits.count % 2 == 1 {
            let id = digits.prefix(3).reduce(0) { $0 << 4 | UInt32($1.value) }
            frames.append((id, stride(from: 3, to: digits.count, by: 2).map { (UInt8(digits[$0].value << 4 | digits[$0 + 1].value), digits[$0].place, digits[$0 + 1].place) }))
        }
        digits = []; isFrame = true
    }
    for (line, text) in texts.enumerated() {
        for (at, byte) in text.enumerated() {
            switch byte {
            case 10, 13, 62: finish()
            case 0, 32: break
            default: if let value = Character(UnicodeScalar(byte)).hexDigitValue { digits.append((value, (line, at))) } else { isFrame = false }
            }
        }
    }
    finish()

    // Put the messages together, also ones that were cut off. Gateway ECUs have an extra byte in front.
    var messages: [[(value: UInt8, high: Place, low: Place)]] = [], open: [UInt32: Int] = [:]
    for (id, bytes) in frames {
        let lead = id == 0x758 ? 1 : 0, key = lead == 1 ? id << 8 | UInt32(bytes[0].value) : id
        guard bytes.count > lead + 1 else { continue }
        switch bytes[lead].value >> 4 {
        case 0: messages.append(Array(bytes.dropFirst(lead + 1)))
        case 1: open[key] = messages.count; messages.append(Array(bytes.dropFirst(lead + 2)))
        case 2: if let at = open[key] { messages[at] += bytes.dropFirst(lead + 1) }
        default: break
        }
    }
    func hide(_ part: ArraySlice<(value: UInt8, high: Place, low: Place)>) {
        for byte in part { texts[byte.high.line][byte.high.at] = 53; texts[byte.low.line][byte.low.at] = 56 }  // 58, an X
    }
    var known: Set<[UInt8]> = []
    for message in messages {
        let values = message.map(\.value)
        for at in values.indices {
            let rest = values[at...]
            guard values[0] == 0x62 && rest.starts(with: [0xF1, 0x90]) || at == 0 && rest.starts(with: [0x49, 0x02]) else { continue }
            let from = at + (values[at] == 0x49 ? 3 : 2), vin = message.dropFirst(from).prefix(17)
            if vin.count == 17 { known.insert(vin.map(\.value)) }
            hide(vin)
        }
    }
    // The same VIN in a record nobody expected it in.
    for message in messages where message.count >= 17 {
        for at in 0...(message.count - 17) where known.contains(message[at..<(at + 17)].map(\.value)) { hide(message[at..<(at + 17)]) }
    }
    return zip(lines, texts).map { line, text in
        var line = line
        if line.rx != nil { line.rx = String(decoding: text, as: UTF8.self) }
        return line
    }
}

/// Plays a capture back: each thing sent must match, and what followed it comes back at once.
package actor ReplayWire: LinkWire {
    package private(set) var mismatch: String?
    /// The adapter's extra setup commands at the time of recording.
    package nonisolated let setup: [String]
    private var lines: [CaptureLine]
    private var output: AsyncStream<[UInt8]>.Continuation?

    package init(_ url: URL) throws {
        let decoder = JSONDecoder()
        let all = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { try decoder.decode(CaptureLine.self, from: Data($0.utf8)) }
        setup = all.first?.setup ?? []
        lines = all.filter { $0.note == nil }
    }
    package var isFinished: Bool { lines.isEmpty }

    package func open() -> AsyncStream<[UInt8]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        output = continuation
        return stream
    }
    package func write(_ bytes: [UInt8]) throws {
        let text = String(decoding: bytes, as: UTF8.self)
        guard let line = lines.first, line.tx == text else {
            mismatch = mismatch ?? "sent \(text.debugDescription), the capture has \(lines.first?.tx?.debugDescription ?? "nothing more")"
            output?.finish()
            throw LinkError.lost("The capture does not match.")
        }
        lines.removeFirst()
        while let received = lines.first?.rx { lines.removeFirst(); output?.yield(Array(received.utf8)) }
    }
    package func close() { output?.finish() }
}
