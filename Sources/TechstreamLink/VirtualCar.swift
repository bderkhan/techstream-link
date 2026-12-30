import Foundation

/// Which ECUs a virtual car has. Addresses, record lengths, allowed choices and test IDs come from
/// `tsdata/techstream.sqlite` (scripts/make-profile.py). The values inside are made up.
package struct CarProfile: Codable, Sendable {
    package struct ECU: Codable, Sendable {
        package let system: String, name: String
        package let request: UInt32, response: UInt32?, extra: UInt8?
        /// Answers messages sent to every ECU at once (7DF).
        package let functional: Bool
        /// Address for the public OBD-II services, such as 7E0.
        package let obd: UInt32?
        package let dids: [String: Record]
        package let snapshots: [String: String]
        /// Writable DID to its fields: first bit, last bit, allowed values.
        package let options: [String: [Option]]
        package let tests: [String: Int]
        package let routines: [String]
        package let codes: [StoredCode]
        package let ident: [String: String]
        /// Only for ECUs on the K-line.
        package let old: Old?

        package var address: ECUAddress { ECUAddress(request: request, response: response, extra: extra) }

        /// Two systems in one box, such as engine and cruise control: one address answers for both.
        fileprivate func joined(with other: ECU) -> ECU {
            ECU(system: system, name: name, request: request, response: response, extra: extra, functional: functional || other.functional, obd: obd ?? other.obd,
                dids: dids.merging(other.dids) { mine, _ in mine }, snapshots: snapshots.merging(other.snapshots) { mine, _ in mine },
                options: options.merging(other.options) { mine, _ in mine }, tests: tests.merging(other.tests) { mine, _ in mine },
                routines: routines + other.routines.filter { !routines.contains($0) }, codes: codes + other.codes,
                ident: ident.merging(other.ident) { mine, _ in mine }, old: old)
        }
        fileprivate func withoutOBD() -> ECU {
            ECU(system: system, name: name, request: request, response: response, extra: extra, functional: functional, obd: nil, dids: dids, snapshots: snapshots,
                options: options, tests: tests, routines: routines, codes: codes, ident: ident, old: old)
        }
    }
    /// How an ECU on the K-line is woken and asked for codes and live values.
    package struct Old: Codable, Sendable { package let baud: Int, start: String, read: String, clear: String, pids: [String: String] }
    /// h: the bytes. v: fields that move [first bit, last bit, low, high, seconds per wave].
    /// w: fields that warm up [first bit, last bit, extra at the start, seconds until 63% of it is gone].
    package struct Record: Codable, Sendable { package let h: String; package let v: [[Int]]?, w: [[Int]]? }
    package struct Option: Codable, Sendable {
        package let first: Int, last: Int, values: [Int]
        package init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            first = try row.decode(Int.self); last = try row.decode(Int.self); values = try row.decode([Int].self)
        }
        package func encode(to encoder: Encoder) throws {
            var row = encoder.unkeyedContainer()
            try row.encode(first); try row.encode(last); try row.encode(values)
        }
    }
    package struct StoredCode: Codable, Sendable {
        package let code: String, status: UInt8
        package init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            code = try row.decode(String.self); status = try row.decode(UInt8.self)
        }
        package func encode(to encoder: Encoder) throws {
            var row = encoder.unkeyedContainer()
            try row.encode(code); try row.encode(status)
        }
    }
    package let id: String, name: String, vin: String
    package let ecus: [ECU]

    private struct Garage: Decodable {
        struct Car: Decodable { let id: String, name: String, vin: String, systems: [String] }
        let ecus: [String: ECU], cars: [Car]
    }
    /// The usual car first, then the big one, then the named ones.
    package static let all: [CarProfile] = {
        let garage = try! JSONDecoder().decode(Garage.self, from: Data(Embedded.virtualCars.utf8))
        return garage.cars.map { car in
            var ecus: [ECU] = []
            for system in car.systems {
                let ecu = garage.ecus[system]!
                if let at = ecus.firstIndex(where: { $0.address == ecu.address }) { ecus[at] = ecus[at].joined(with: ecu) }
                // Some systems share a public address in the data. In one car only one of them can have it.
                else { ecus.append(ecus.contains { $0.obd != nil && $0.obd == ecu.obd } ? ecu.withoutOBD() : ecu) }
            }
            return CarProfile(id: car.id, name: car.name, vin: car.vin, ecus: ecus)
        }
    }()
    package static let standard = all[0]
    package static let big = all[1]
}

/// A car in memory. It keeps what was written, cleared and activated until the app quits,
/// and drops a session and its tests after 5 s of silence, as ISO 14229 asks of a real ECU.
package actor VirtualCar {
    package enum Fault: Sendable, Equatable {
        /// Not fitted, or asleep.
        case silent
        /// Answers "still working" this many times before the real reply.
        case slow(times: Int, each: Duration)
        /// Refuses everything except session control.
        case refuse(UInt8)
        /// Does what a write asks, but the reply never arrives.
        case loseWriteReply
        /// Says yes to a write and keeps the old value.
        case ignoreWrites
        /// Takes a write, then restarts: no reply, silence for this long, session gone.
        case restartAfterWrite(Duration)
    }
    package struct Reply: Sendable, Equatable {
        package let after: Duration, source: UInt32, extra: UInt8?, payload: [UInt8]
    }

    private final class ECU {
        let info: CarProfile.ECU
        var data: [UInt16: [UInt8]] = [:]
        var live: [UInt16: [[Int]]] = [:]
        var warm: [UInt16: [[Int]]] = [:]
        /// Stored with a code. Nothing written or tested later changes it.
        var frozen: [UInt16: [UInt8]] = [:]
        var options: [UInt16: [CarProfile.Option]] = [:]
        var tests: [UInt16: [UInt8]] = [:]
        var routines: [UInt16: Bool] = [:]
        var codes: [(bytes: [UInt8], status: UInt8)] = []
        var session: UInt8 = 1
        var heard = ContinuousClock.now
        var awake = false
        var deafUntil: ContinuousClock.Instant?

        init(_ info: CarProfile.ECU) {
            self.info = info
            func did(_ text: String) -> UInt16 { UInt16(text, radix: 16)! }
            for (key, record) in info.dids { data[did(key)] = hexBytes(record.h)!; live[did(key)] = record.v; warm[did(key)] = record.w }
            for (key, text) in info.ident { data[did(key)] = hexBytes(text)! }
            // The bytes in the profile are those of a warm, idling car.
            for (key, value) in info.snapshots where !info.codes.isEmpty { frozen[did(key)] = info.dids[value].flatMap { hexBytes($0.h) } }
            for (key, fields) in info.options { options[did(key)] = fields }
            for (key, count) in info.tests { tests[did(key)] = Array(repeating: 0, count: count) }
            for id in info.routines { routines[did(id)] = false }
            codes = info.codes.map { (hexBytes($0.code)!, $0.status) }
        }
        func clearCodes() { codes = []; frozen = [:] }
        func leaveSession() {
            session = 1
            for key in tests.keys { tests[key] = Array(repeating: 0, count: tests[key]!.count) }
            for key in routines.keys { routines[key] = false }
        }
    }

    package let vin: String
    /// Speeds of the ECUs on the K-line; empty when there are none.
    package let bauds: Set<Int>
    private let ecus: [ECU]
    private var faults: [String: Fault]
    private let sessionTimeout: Duration
    /// The engine starts with the first message, so the warm-up can be watched.
    private var started: ContinuousClock.Instant?
    private var unplugged: [UUID: @Sendable () -> Void] = [:]
    /// Every message that reached an ECU, for tests.
    package private(set) var log: [(system: String, payload: [UInt8])] = []

    package init(_ profile: CarProfile = .standard, faults: [String: Fault] = [:], sessionTimeout: Duration = .seconds(5)) {
        vin = profile.vin
        bauds = Set(profile.ecus.compactMap(\.old?.baud))
        ecus = profile.ecus.map(ECU.init)
        self.faults = faults
        self.sessionTimeout = sessionTimeout
    }

    package func setFault(_ fault: Fault?, on system: String) { faults[system] = fault }
    package func session(of system: String) -> UInt8? {
        guard let ecu = ecus.first(where: { $0.info.system == system }) else { return nil }
        expire(ecu)
        return ecu.session
    }

    /// Lets the engine run on without waiting.
    package func advance(_ time: Duration) { started = (started ?? .now) - time }

    // MARK: Pulling the plug

    package func onUnplug(_ id: UUID, _ action: (@Sendable () -> Void)?) { unplugged[id] = action }
    package func unplug() { let actions = unplugged.values; unplugged = [:]; for action in actions { action() } }

    // MARK: Messages

    /// True when an ECU listens there, so it would answer a long message's first frame.
    package func listens(at id: UInt32, extra: UInt8?) -> Bool {
        ecus.contains { ecu in
            ecu.info.old == nil && (ecu.info.request == id && ecu.info.extra == extra || ecu.info.obd == id && extra == nil) && faults[ecu.info.system] != .silent && !isDeaf(ecu)
        }
    }
    private func isDeaf(_ ecu: ECU) -> Bool { ecu.deafUntil.map { .now < $0 } ?? false }

    /// The start of a K-line connection. True when the ECU answers it: right address, speed and kind of start.
    package func wake(_ address: UInt32, baud: Int, start: String) -> Bool {
        guard let ecu = ecus.first(where: { $0.info.old != nil && $0.info.request == address }), faults[ecu.info.system] != .silent,
              ecu.info.old!.baud == baud, ecu.info.old!.start == start else { return false }
        ecu.awake = true
        ecu.heard = .now
        return true
    }
    /// The K-line falls asleep after 5 s without a message.
    package func receiveOnKLine(_ payload: [UInt8], at address: UInt32) -> [Reply] {
        guard !payload.isEmpty, let ecu = ecus.first(where: { $0.info.old != nil && $0.info.request == address }), ecu.awake else { return [] }
        guard ContinuousClock.now - ecu.heard < .seconds(5) else { ecu.awake = false; return [] }
        return answer(ecu, payload, source: address, isOBD: false, functional: false, after: .milliseconds(40))
    }

    package func receive(_ payload: [UInt8], at id: UInt32, extra: UInt8?) -> [Reply] {
        guard !payload.isEmpty else { return [] }
        let ecus = ecus.filter { $0.info.old == nil }
        if id == 0x7DF {
            return ecus.enumerated().filter { $1.info.functional }.flatMap { index, ecu in
                let isOBD = ecu.info.obd != nil && payload[0] < 0x10
                return answer(ecu, payload, source: isOBD ? ecu.info.obd! + 8 : ecu.info.response!, isOBD: isOBD, functional: true, after: .milliseconds(10 + 2 * index))
            }
        }
        for ecu in ecus {
            if ecu.info.request == id, ecu.info.extra == extra {
                return answer(ecu, payload, source: ecu.info.response!, isOBD: false, functional: false, after: .milliseconds(12))
            }
            if ecu.info.obd == id, extra == nil {
                return answer(ecu, payload, source: id + 8, isOBD: true, functional: false, after: .milliseconds(12))
            }
        }
        return []
    }

    private func answer(_ ecu: ECU, _ payload: [UInt8], source: UInt32, isOBD: Bool, functional: Bool, after: Duration) -> [Reply] {
        let fault = faults[ecu.info.system], service = payload[0]
        guard fault != .silent, !isDeaf(ecu) else { return [] }
        if started == nil { started = .now }
        log.append((ecu.info.system, payload))
        expire(ecu)
        ecu.heard = .now
        func reply(_ bytes: [UInt8], _ time: Duration) -> Reply { Reply(after: time, source: source, extra: ecu.info.extra, payload: bytes) }
        let isSession = service == 0x3E || service == 0x10
        if case .refuse(let code) = fault, !isSession { return [reply([0x7F, service, code], after)] }

        let isWrite = [0x04, 0x14, 0x2E, 0x2F, 0x31].contains(service)
        if fault == .ignoreWrites, service == 0x2E, ecu.session == 3, payload.count > 3 { return [reply([0x6E, payload[1], payload[2]], after)] }
        let result = ecu.info.old != nil ? oldService(ecu, payload) : isOBD ? publicService(ecu, payload) : diagnose(ecu, payload)
        let bytes: [UInt8]
        switch result {
        case .silence: return []
        case .say(let reply): bytes = reply
        case .no(let code):
            // An ECU stays quiet when a message to everyone is not meant for it.
            if functional, [0x11, 0x12, 0x31].contains(code) { return [] }
            bytes = [0x7F, service, code]
        }
        if fault == .loseWriteReply, isWrite { return [] }
        if case .restartAfterWrite(let time) = fault, isWrite, bytes[0] != 0x7F {
            ecu.leaveSession()
            ecu.deafUntil = .now + time
            return []
        }
        if case .slow(let times, let each) = fault, !isSession {
            return (0..<times).map { reply([0x7F, service, 0x78], after + each * $0) } + [reply(bytes, after + each * times)]
        }
        return [reply(bytes, after)]
    }

    private func expire(_ ecu: ECU) {
        if ecu.session != 1, ContinuousClock.now - ecu.heard > sessionTimeout { ecu.leaveSession() }
    }

    private enum Result { case say([UInt8]), no(UInt8), silence }

    private func diagnose(_ ecu: ECU, _ p: [UInt8]) -> Result {
        let did = p.count >= 3 ? UInt16(p[1]) << 8 | UInt16(p[2]) : 0
        // Writing, tests and routines only work in the extended session.
        if [0x2E, 0x2F, 0x31].contains(p[0]), ecu.session != 3 { return .no(0x7F) }
        switch p[0] {
        case 0x10:
            guard p.count == 2 else { return .no(0x13) }
            let session = p[1] & 0x7F
            guard session == 1 || session == 3 else { return .no(0x12) }
            ecu.leaveSession()
            ecu.session = session
            return p[1] & 0x80 != 0 ? .silence : .say([0x50, session, 0x00, 0x32, 0x01, 0xF4])
        case 0x3E:
            guard p.count == 2 else { return .no(0x13) }
            guard p[1] & 0x7F == 0 else { return .no(0x12) }
            return p[1] == 0x80 ? .silence : .say([0x7E, 0x00])
        case 0x19:
            guard p.count >= 2 else { return .no(0x13) }
            switch p[1] {
            case 0x02:
                guard p.count == 3 else { return .no(0x13) }
                return .say([0x59, 0x02, 0xFF] + ecu.codes.filter { $0.status & p[2] != 0 }.flatMap { $0.bytes + [$0.status] })
            case 0x03:
                guard p.count == 2 else { return .no(0x13) }
                return .say([0x59, 0x03] + (ecu.frozen.isEmpty ? [] : ecu.codes.flatMap { $0.bytes + [0x01] }))
            case 0x04:
                // The values stored with one code, laid out as in ISO 14229. No real Toyota reply has been seen.
                guard p.count == 6 else { return .no(0x13) }
                guard let code = ecu.codes.first(where: { $0.bytes == Array(p[2...4]) }), p[5] == 0xFF || p[5] == 0x01 else { return .no(0x31) }
                let stored = ecu.frozen.sorted { $0.key < $1.key }.prefix(24)
                var reply: [UInt8] = [0x59, 0x04] + code.bytes + [code.status]
                if !stored.isEmpty { reply += [0x01, UInt8(stored.count)] }
                for (id, bytes) in stored { reply += [UInt8(id >> 8), UInt8(id & 0xFF)] + bytes }
                return .say(reply)
            default: return .no(0x12)
            }
        case 0x14:
            guard p.count == 4 else { return .no(0x13) }
            guard p[1...] == [0xFF, 0xFF, 0xFF] else { return .no(0x31) }
            ecu.clearCodes()
            return .say([0x54])
        case 0x22:
            guard p.count >= 3, p.count % 2 == 1 else { return .no(0x13) }
            // Several in one request: the ones this ECU has come back in order.
            var found: [UInt8] = []
            for at in stride(from: 1, to: p.count, by: 2) {
                if let bytes = read(ecu, UInt16(p[at]) << 8 | UInt16(p[at + 1])) { found += [p[at], p[at + 1]] + bytes }
            }
            return found.isEmpty ? .no(0x31) : .say([0x62] + found)
        case 0x2E:
            guard p.count > 3 else { return .no(0x13) }
            guard let fields = ecu.options[did], let old = ecu.data[did] else { return .no(0x31) }
            let new = Array(p[3...])
            guard new.count == old.count else { return .no(0x13) }
            guard fields.allSatisfy({ $0.values.contains(bits(new, $0.first, $0.last)) }) else { return .no(0x31) }
            ecu.data[did] = new
            return .say([0x6E, p[1], p[2]])
        case 0x2F:
            guard p.count >= 4 else { return .no(0x13) }
            guard let old = ecu.tests[did] else { return .no(0x31) }
            let rest = Array(p[4...]), n = old.count
            switch p[3] {
            case 0x03:
                guard rest.count == 2 * n else { return .no(0x13) }
                ecu.tests[did] = (0..<n).map { old[$0] & ~rest[n + $0] | rest[$0] & rest[n + $0] }
            case 0x00:
                guard rest.isEmpty || rest.count == n else { return .no(0x13) }
                ecu.tests[did] = (0..<n).map { rest.isEmpty ? 0 : old[$0] & ~rest[$0] }
            default: return .no(0x31)
            }
            return .say([0x6F, p[1], p[2], p[3]] + ecu.tests[did]!)
        case 0x31:
            guard p.count >= 4 else { return .no(0x13) }
            let routine = UInt16(p[2]) << 8 | UInt16(p[3])
            guard let running = ecu.routines[routine] else { return .no(0x31) }
            switch p[1] {
            case 0x01: ecu.routines[routine] = true
            case 0x02: guard running else { return .no(0x24) }; ecu.routines[routine] = false
            case 0x03: guard running else { return .no(0x24) }
            default: return .no(0x12)
            }
            return .say([0x71, p[1], p[2], p[3]])
        default: return .no(0x11)
        }
    }

    private func read(_ ecu: ECU, _ did: UInt16) -> [UInt8]? {
        switch did {
        case 0xF190: return Array(vin.utf8)
        // ISO 14229: the active session, so it cannot tell two ECUs apart.
        case 0xF186: return [ecu.session]
        default: break
        }
        if let bytes = ecu.tests[did] { return bytes }
        // Values frozen with a code: gone once the codes are cleared.
        guard var bytes = ecu.data[did] else { return ecu.frozen[did] }
        let time = (ContinuousClock.now - (started ?? .now)) / .seconds(1)
        for v in ecu.live[did] ?? [] where v.count == 5 {
            let wave = (sin(time / Double(v[4]) * 2 * .pi) + 1) / 2
            let rest = (ecu.warm[did] ?? []).first { $0[0] == v[0] }.map { Double($0[2]) * exp(-time / Double($0[3])) } ?? 0
            setBits(&bytes, v[0], v[1], max(0, v[2] + Int(Double(v[3] - v[2]) * wave + rest)))
        }
        return bytes
    }

    /// Before CAN: short requests, codes of two bytes, no data identifiers and no sessions to speak of.
    /// Requests are from the data. How the codes are laid out in the reply is not certain (schema.md, legacy DTC).
    private func oldService(_ ecu: ECU, _ p: [UInt8]) -> Result {
        let old = ecu.info.old!
        switch p[0] {
        case 0x81: return .say([0xC1, 0xE9, 0x8F])
        case 0x82: ecu.awake = false; return .say([0xC2])
        case 0x10 where p == [0x10, 0x00]: return .say([0x50, 0x00])
        case 0x3E: return .say([0x7E, 0x00])
        case _ where p == hexBytes(old.read)!: return .say([p[0] + 0x40] + ecu.codes.flatMap(\.bytes))
        case _ where p == hexBytes(old.clear)!: ecu.clearCodes(); return .say([p[0] + 0x40])
        case 0xA4:
            guard p.count == 4, p[2] == 0x04, p[3] == 0x02 else { return .no(0x12) }
            guard let value = old.pids[String(format: "%02X", p[1])].flatMap(hexBytes) else { return .no(0x31) }
            return .say([0xE4, p[1], 0x04, 0x02] + value)
        default: return .no(0x11)
        }
    }

    /// The services every car must offer: 01 live values, 03 codes, 04 clear, 09 vehicle details.
    private func publicService(_ ecu: ECU, _ p: [UInt8]) -> Result {
        // 22 1F0C and 01 0C carry the same bytes.
        func has(_ pid: Int) -> Bool { pid % 0x20 != 0 && ecu.data[0x1F00 | UInt16(pid)] != nil }
        switch p[0] {
        case 0x01:
            guard p.count == 2 else { return .no(0x12) }
            let pid = Int(p[1])
            if pid % 0x20 == 0 {
                var map: UInt32 = 0
                for n in 1...32 where pid + n <= 0xFF {
                    if has(pid + n) || (n == 32 && ((pid + 33)...max(pid + 33, 0xFF)).contains(where: { $0 <= 0xFF && has($0) })) { map |= 1 << (32 - UInt32(n)) }
                }
                return .say([0x41, p[1]] + (0..<4).map { UInt8(truncatingIfNeeded: map >> (24 - 8 * $0)) })
            }
            guard has(pid), let bytes = read(ecu, 0x1F00 | UInt16(pid)) else { return .no(0x12) }
            return .say([0x41, p[1]] + bytes)
        case 0x03:
            let stored = ecu.codes.filter { $0.status & 0x08 != 0 }
            return .say([0x43, UInt8(stored.count)] + stored.flatMap { $0.bytes.prefix(2) })
        case 0x04:
            ecu.clearCodes()
            return .say([0x44])
        case 0x09:
            guard p.count == 2 else { return .no(0x12) }
            if p[1] == 0x00 { return .say([0x49, 0x00, 0x40, 0, 0, 0]) }
            return p[1] == 0x02 ? .say([0x49, 0x02, 0x01] + Array(vin.utf8)) : .no(0x12)
        default: return diagnose(ecu, p)
        }
    }
}

// MARK: - Bits and hex

/// Bits are counted from the highest bit of the first byte, as in schema.md.
package func bits(_ bytes: [UInt8], _ first: Int, _ last: Int) -> Int {
    var value = 0
    for bit in first...last where bit / 8 < bytes.count { value = value << 1 | Int(bytes[bit / 8] >> (7 - bit % 8) & 1) }
    return value
}
package func setBits(_ bytes: inout [UInt8], _ first: Int, _ last: Int, _ value: Int) {
    for bit in first...last where bit / 8 < bytes.count {
        let mask = UInt8(1) << (7 - bit % 8)
        if value >> (last - bit) & 1 == 1 { bytes[bit / 8] |= mask } else { bytes[bit / 8] &= ~mask }
    }
}
/// Hex with any spacing; nil when it is not whole bytes.
package func hexBytes(_ text: String) -> [UInt8]? {
    let digits = text.filter { !$0.isWhitespace }.compactMap(\.hexDigitValue)
    guard digits.count == text.filter({ !$0.isWhitespace }).count, digits.count.isMultiple(of: 2) else { return nil }
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
}
package func hexText(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined() }
