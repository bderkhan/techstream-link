import Foundation

/// ISO 15765-2: how a message longer than one CAN frame is split up and put back together.
/// Toyota gateway ECUs put their extra byte ahead of every frame, in both directions.
package enum ISOTP {
    package enum Frame: Equatable, Sendable {
        case single([UInt8])
        case first(total: Int, [UInt8])
        case next(Int, [UInt8])
        /// status 0 = go on, 1 = wait, 2 = too long. `block` 0 = no limit.
        case flow(status: Int, block: Int, gap: UInt8)
    }

    package static let longest = 4095

    /// Always 8 bytes per frame, filled with 00 as Toyota's own tool does.
    package static func frames(_ payload: [UInt8], extra: UInt8?) -> [[UInt8]] {
        let lead = extra.map { [$0] } ?? [], room = 8 - lead.count
        if payload.count < room { return [pad(lead + [UInt8(payload.count)] + payload)] }
        var out = [lead + [0x10 | UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload.prefix(room - 2)]
        var at = room - 2, number: UInt8 = 1
        while at < payload.count {
            out.append(pad(lead + [0x20 | number] + payload[at..<min(at + room - 1, payload.count)]))
            at += room - 1
            number = (number + 1) & 0x0F
        }
        return out
    }

    package static func flow(block: UInt8 = 0, gap: UInt8 = 0, extra: UInt8?) -> [UInt8] {
        pad((extra.map { [$0] } ?? []) + [0x30, block, gap])
    }

    /// nil when the frame is malformed or belongs to another gateway ECU.
    package static func parse(_ data: [UInt8], extra: UInt8?) -> Frame? {
        var data = data[...]
        if let extra { guard data.popFirst() == extra else { return nil } }
        guard let head = data.first else { return nil }
        let body = data.dropFirst()
        switch head >> 4 {
        case 0:
            let count = Int(head)
            return count > 0 && body.count >= count ? .single(Array(body.prefix(count))) : nil
        case 1:
            guard let low = body.first else { return nil }
            let total = Int(head & 0x0F) << 8 | Int(low)
            return total > body.count - 1 ? .first(total: total, Array(body.dropFirst())) : nil
        case 2: return .next(Int(head & 0x0F), Array(body))
        case 3:
            guard body.count >= 2 else { return nil }
            return .flow(status: Int(head & 0x0F), block: Int(body[body.startIndex]), gap: body[body.startIndex + 1])
        default: return nil
        }
    }

    /// Collects one long message.
    package struct Assembler: Sendable {
        private let total: Int
        private var bytes: [UInt8]
        private var expected = 1
        package private(set) var hasNext = false

        package init(total: Int, _ start: [UInt8]) { self.total = total; bytes = start }

        package enum Step: Equatable { case more, whole([UInt8]), broken }
        package mutating func add(_ number: Int, _ data: [UInt8]) -> Step {
            guard number == expected else { return .broken }
            hasNext = true
            expected = (expected + 1) & 0x0F
            bytes += data
            return bytes.count >= total ? .whole(Array(bytes.prefix(total))) : .more
        }
    }

    private static func pad(_ bytes: [UInt8]) -> [UInt8] { bytes + Array(repeating: 0, count: max(0, 8 - bytes.count)) }
}

/// Sorts what one ECU sends into flow control, "still working" and the answer.
package struct Ear: Sendable {
    let request: [UInt8], response: UInt32, extra: UInt8?
    /// Flow control is up to us, so a long reply's first frame needs a go-ahead.
    let stopAtFirst: Bool
    var answer: [UInt8]?
    var sending = true
    var owesFlow = false, broken = false, expects = 0
    var pendingSince: ContinuousClock.Instant?
    private var flow: (status: Int, block: Int, gap: UInt8)?
    private var parts: ISOTP.Assembler?

    init(request: [UInt8], response: UInt32, extra: UInt8?, stopAtFirst: Bool) {
        self.request = request; self.response = response; self.extra = extra; self.stopAtFirst = stopAtFirst
    }
    mutating func takeFlow() -> (status: Int, block: Int, gap: UInt8)? { defer { flow = nil }; return flow }

    /// True when there is no reason to listen any longer.
    @discardableResult
    mutating func hear(_ frame: (id: UInt32, data: [UInt8])) -> Bool {
        guard frame.id == response, let part = ISOTP.parse(frame.data, extra: extra) else { return false }
        switch part {
        case .single(let bytes): return judge(bytes)
        case .first(let total, let bytes):
            parts = ISOTP.Assembler(total: total, bytes)
            expects = total
            owesFlow = true
            return stopAtFirst
        case .next(let number, let bytes):
            owesFlow = false
            switch parts?.add(number, bytes) {
            case .whole(let message): parts = nil; return judge(message)
            case .broken: broken = true; return true
            case .more, nil: return false
            }
        case .flow(let status, let block, let gap):
            guard sending else { return false }
            flow = (status, block, gap)
            return true
        }
    }
    private mutating func judge(_ message: [UInt8]) -> Bool {
        switch Verdict.on(message, to: request) {
        case .answer: answer = message; return true
        case .pending: pendingSince = .now; return false
        case .stray: return false
        }
    }
}

/// Sleeps without the slack macOS adds to save power, which can be longer than a whole CAN exchange.
package func nap(_ time: Duration) async throws { try await Task.sleep(for: time, tolerance: .zero) }
