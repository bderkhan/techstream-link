import Foundation

/// A capture is a text file with one JSON object per line: first a note on where it comes from, then what was
/// sent ("tx") and received ("rx") with the milliseconds since the start. A drive becomes a test this way.
package struct CaptureLine: Codable, Sendable {
    package var note: String?, simulated: Bool?, ms: Int?, tx: String?, rx: String?
}

/// Passes everything through and writes it down.
package actor RecordingWire: LinkWire {
    private let inner: any LinkWire, file: FileHandle, start = ContinuousClock.now
    private let encoder = JSONEncoder()

    package init(_ inner: any LinkWire, to url: URL, note: String, simulated: Bool) throws {
        self.inner = inner
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: encoder.encode(CaptureLine(note: note, simulated: simulated)) + [10])
    }
    private func add(_ line: CaptureLine) {
        var line = line
        line.ms = Int((ContinuousClock.now - start) / .milliseconds(1))
        if let data = try? encoder.encode(line) { try? file.write(contentsOf: data + [10]) }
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
    package func close() async { await inner.close() }
}

/// Plays a capture back: each thing sent must match, and what followed it comes back at once.
package actor ReplayWire: LinkWire {
    package private(set) var mismatch: String?
    private var lines: [CaptureLine]
    private var output: AsyncStream<[UInt8]>.Continuation?

    package init(_ url: URL) throws {
        let decoder = JSONDecoder()
        lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { try decoder.decode(CaptureLine.self, from: Data($0.utf8)) }
            .filter { $0.note == nil }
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
