import Foundation
import LinkTestKit
import TechstreamLink

let usage = """
techstream-link ports                            adapters this Mac can see (8 s)
techstream-link probe     PORT                   what the adapter is and can do
techstream-link doctor    PORT                   checks an adapter on a car step by step; reads only
techstream-link scan      PORT [ECU_COMM.JSON]   which ECUs answer; reads only
techstream-link read      PORT ADDRESS WHAT...   data IDs such as 2301, or codes
techstream-link live      PORT ADDRESS DID...    reads the data IDs for 10 s; counts, times and losses
techstream-link test      PORT ADDRESS START STOP [SECONDS]        runs an Active Test; Ctrl-C stops it too
techstream-link customize PORT ADDRESS DID FIRSTBIT LASTBIT VALUE  shows the change; with --write also makes it
techstream-link record    PORT FILE [NOTE]       plays the standard drive and saves it for captures/, VIN hidden
techstream-link replay    FILE                   plays a recording back through the driver
techstream-link send      PORT ADDRESS HEX...    one or more whole messages

PORT      virtual, virtual.faults, virtual.big, virtual.VIN8, fake:NAME (\(FakeELM.Model.all.map(\.name).joined(separator: ", ")), j2534),
          /dev/cu.NAME, HOST:PORT, ble:NAME as shown by ports, or j2534[:LIBRARY]
ADDRESS   700, 750+40, or k40 for an ECU on the K-line (experimental)
--write   lets test, customize and send pass messages that can change the car
--keep-vin            leaves the VIN in a recording
--big                 puts the big virtual car behind a fake: adapter
--baud N --start S    K-line speed (9600, 10400) and start (\(KLineStart.allCases.map(\.rawValue).joined(separator: ", ")))
--wait MS --one --setup ATxx,ATyy    ELM327 settings to try out (docs/day-one.md)
"""

struct Failure: Error { let text: String }
var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool { defer { arguments.removeAll { $0 == name } }; return arguments.contains(name) }
@MainActor func option(_ name: String) -> String? {
    guard let at = arguments.firstIndex(of: name), at + 1 < arguments.count else { return nil }
    defer { arguments.removeSubrange(at...(at + 1)) }
    return arguments[at + 1]
}
let mayWrite = flag("--write"), keepVIN = flag("--keep-vin"), isBig = flag("--big")
let baud = option("--baud").flatMap { Int($0) } ?? 9600, kStart = option("--start").flatMap(KLineStart.init) ?? .fast
let tuning = ELM327Channel.Tuning(readWait: option("--wait").flatMap { Int($0) }.map { .milliseconds($0) } ?? .milliseconds(400), oneReply: flag("--one"))
let extraSetup = option("--setup")?.split(separator: ",").map(String.init) ?? []

let hsCAN = LinkBus.can(bitrate: 500_000, extendedIDs: false)
let bluetooth = arguments.first == "ports" || arguments.dropFirst().first?.hasPrefix("ble:") == true ? BluetoothELMDriver() : nil

func fake(_ port: String) throws -> FakeELM {
    guard let model = FakeELM.Model.all.first(where: { "fake:" + $0.name == port })?.model else { throw Failure(text: "Unknown pretend adapter \(port).") }
    return FakeELM(model, car: VirtualCar(isBig ? .big : .standard))
}
func find(_ port: String, with bluetooth: BluetoothELMDriver) async -> LinkPort {
    let name = port.dropFirst(4)
    let timeout = Task { try await Task.sleep(for: .seconds(15)); print("No Bluetooth adapter called \(name) found."); exit(1) }
    defer { timeout.cancel() }
    for await ports in bluetooth.ports() { if let match = ports.first(where: { $0.name == name }) { return match } }
    exit(1)
}
/// The bytes to and from an ELM327, whatever connects it, and the setup this model needs.
func wire(_ port: String) async throws -> (make: [@Sendable () -> any LinkWire], setup: [String]) {
    if port.hasPrefix("fake:") { let adapter = try fake(port); return ([{ adapter }], []) }
    if port.hasPrefix("ble:"), let bluetooth {
        let found = await find(port, with: bluetooth), wire = try bluetooth.wire(to: found)
        return ([{ wire }], AdapterInfo.find(name: found.name)?.setup ?? [])
    }
    if port.hasPrefix("/dev/") {
        return ([38400, 115_200].map { baud in { SerialWire(path: port, baud: baud) } }, AdapterInfo.find(name: String(port.dropFirst(8)))?.setup ?? [])
    }
    guard let split = port.lastIndex(of: ":"), let number = UInt16(port[port.index(after: split)...]) else { throw Failure(text: "Unknown port \(port).") }
    let host = String(port[..<split])
    return ([{ SocketWire(host: host, port: number) }], [])
}
func link(_ port: String, _ bus: LinkBus = hsCAN) async throws -> DiagnosticLink {
    let made: DiagnosticLink
    if port.hasPrefix("virtual") {
        made = try VirtualCarDriver().link(to: LinkPort(kind: VirtualCarDriver.kind, id: port, name: port)) as! DiagnosticLink
    } else if port == "fake:j2534" {
        made = DiagnosticLink(CANChannel(FakeCANPort(car: VirtualCar(isBig ? .big : .standard)), kind: J2534Driver().kind))
    } else if port.hasPrefix("j2534") {
        let library = port.hasPrefix("j2534:") ? String(port.dropFirst(6)) : J2534Driver.usualLibraries.first(where: FileManager.default.fileExists)
        guard let library else { throw Failure(text: "No J2534 driver is installed. For the OpenPort 2.0: brew install bisak/tap/openport-j2534") }
        made = try J2534Driver().link(to: LinkPort(kind: J2534Driver().kind, id: library, name: "")) as! DiagnosticLink
    } else {
        let (wires, setup) = try await wire(port)
        made = DiagnosticLink(ELM327Channel(wires, setup: setup + extraSetup, tuning: tuning))
    }
    do { try await made.open(bus) } catch { await made.close(); throw error }
    return made
}
/// The address, and the bus it is on.
func place(_ text: String) throws -> (ECUAddress, LinkBus) {
    guard text.hasPrefix("k") else { return (try address(text), hsCAN) }
    guard let id = UInt8(text.dropFirst(), radix: 16) else { throw Failure(text: "\(text) is not a K-line address such as k40.") }
    return (ECUAddress(request: UInt32(id), response: nil), .kLine(baud: baud, start: kStart))
}
func show(_ ecu: ECUAddress) -> String { String(format: "%03X", ecu.request) + (ecu.extra.map { String(format: "+%02X", $0) } ?? "") }
/// ISO 15031-6 letters for the first two bytes, then the failure type.
func codeName(_ bytes: ArraySlice<UInt8>) -> String {
    let b = Array(bytes)
    return ["P", "C", "B", "U"][Int(b[0] >> 6)] + String(format: "%X%X%02X", b[0] >> 4 & 3, b[0] & 0x0F, b[1]) + (b.count > 2 ? String(format: "-%02X", b[2]) : "")
}
func address(_ text: String) throws -> ECUAddress {
    let parts = text.split(separator: "+")
    guard let id = parts.first.flatMap({ UInt32($0, radix: 16) }), parts.count < 3 else { throw Failure(text: "\(text) is not an address such as 7E0 or 750+40.") }
    let extra = parts.count == 2 ? UInt8(parts[1], radix: 16) : nil
    guard parts.count == 1 || extra != nil else { throw Failure(text: "\(text) is not an address such as 750+40.") }
    return ECUAddress(request: id, response: id + 8, extra: extra)
}
func describe(_ error: Error) -> String {
    switch error {
    case let failure as Failure: failure.text
    case LinkError.noReply: "no reply"
    case LinkError.refused(let service, let code): String(format: "refused 7F %02X %02X", service, code)
    case LinkError.unsupported(let why): "unsupported: \(why)"
    case LinkError.lost(let why): "connection lost: \(why)"
    default: "\(error)"
    }
}
func need(_ count: Int) throws { if arguments.count < count { throw Failure(text: usage) } }

do {
    switch arguments.first {
    case "ports":
        for (kind, ports) in [("made up", VirtualCarDriver().ports()), ("serial", SerialELMDriver().ports()), ("bluetooth", bluetooth!.ports())] {
            let watch = Task { var last: [LinkPort] = []; for await list in ports { last = list }; return last }
            try await Task.sleep(for: .seconds(kind == "bluetooth" ? 7 : 0.5))
            watch.cancel()
            for port in await watch.value { print("\(kind)\t\(port.name)\t\(kind == "bluetooth" ? "ble:" + port.name : port.id)") }
        }
        print("wi-fi\tnot searched; join the adapter's network and use \(WiFiELMDriver.usualAddress)")
    case "probe":
        try need(2)
        let link = try await link(arguments[1]), limits = await link.limits
        print("adapter       ", await link.adapter)
        print("longest send  ", limits.longestSend, limits.splitsLongMessages ? "bytes" : "bytes (one less for ECUs behind the gateway)")
        await link.close()
    case "scan":
        try need(2)
        struct Row: Decodable { let system: String?, address: String?, response: String?, extra: UInt8?, is_default: Int? }
        var targets: [(name: String, ecu: ECUAddress)] = []
        if arguments.count > 2 {
            for row in try JSONDecoder().decode([Row].self, from: Data(contentsOf: URL(filePath: arguments[2]))) where row.is_default == 1 {
                guard let name = row.system, let id = row.address.flatMap({ UInt32($0.dropFirst(2), radix: 16) }),
                      let back = row.response.flatMap({ UInt32($0.dropFirst(2), radix: 16) }) else { continue }
                targets.append((name, ECUAddress(request: id, response: back, extra: row.extra)))
            }
        } else {
            targets = (CarProfile.all.first { $0.id == arguments[1] } ?? (isBig ? .big : .standard)).ecus.filter { $0.old == nil }.map { ($0.system, $0.address) }
        }
        let places = Dictionary(grouping: targets, by: \.ecu).sorted { ($0.key.request, $0.key.extra ?? 0) < ($1.key.request, $1.key.extra ?? 0) }
        let link = try await link(arguments[1]), start = ContinuousClock.now
        var found = 0
        for (ecu, names) in places {
            let shown = show(ecu)
            do {
                // Any answer will do, a refusal included.
                do { _ = try await link.request([0x3E, 0x00], to: ecu, timing: LinkTiming()) } catch LinkError.refused {}
                found += 1
                print(shown, names.map(\.name).joined(separator: " or "), separator: "\t")
            } catch LinkError.noReply { continue }
        }
        print("\(found) of \(places.count) addresses answered in \(ContinuousClock.now - start)")
        await link.close()
    case "doctor":
        try need(2)
        let link = try await link(arguments[1]), limits = await link.limits
        print("adapter        ", await link.adapter)
        var ecu: ECUAddress?, answered = 0
        for candidate in [ECUAddress(request: 0x7E0, response: 0x7E8), ECUAddress(request: 0x700, response: 0x708), ECUAddress(request: 0x750, response: 0x758, extra: 0x40)] {
            do { do { _ = try await link.request([0x3E, 0x00], to: candidate, timing: LinkTiming()) } catch LinkError.refused {}; ecu = ecu ?? candidate; answered += 1; print("ECU \(show(candidate))".padding(toLength: 15, withPad: " ", startingAt: 0), "answers") }
            catch LinkError.noReply { print("ECU \(show(candidate))".padding(toLength: 15, withPad: " ", startingAt: 0), "silent") }
        }
        guard let ecu else { print("result          No ECU answered. Is the ignition on?"); await link.close(); exit(1) }
        let everyone = try await link.broadcast([0x3E, 0x00], to: 0x7DF, window: .milliseconds(600))
        print("message to all ", "\(everyone.count) answers")
        var times: [Double] = [], lost = 0
        for _ in 0..<20 {
            let start = ContinuousClock.now
            do { do { _ = try await link.request([0x3E, 0x00], to: ecu, timing: LinkTiming()) } catch LinkError.refused {}; times.append((ContinuousClock.now - start) / .milliseconds(1)) } catch LinkError.noReply { lost += 1 }
        }
        times.sort()
        print("reply time     ", times.isEmpty ? "none" : String(format: "%.0f ms, slowest %.0f ms, %d of 20 lost", times[times.count / 2], times.last!, lost))
        do {
            let vin = try await link.request([0x22, 0xF1, 0x90], to: ecu, timing: LinkTiming())
            print("long reply     ", vin.count > 7 ? "works (\(vin.count) bytes)" : "not shown (\(vin.count) bytes)")
        } catch LinkError.refused {
            do { let vin = try await link.request([0x09, 0x02], to: ecu, timing: LinkTiming()); print("long reply     ", "works (\(vin.count) bytes)") } catch { print("long reply     ", "not shown: \(describe(error))") }
        } catch { print("long reply     ", "not shown: \(describe(error))") }
        // Five reads in one request need two CAN frames. An ECU that missed a part stays silent, so even a refusal proves delivery.
        let long: [UInt8] = [0x22, 0xF1, 0x90, 0xF1, 0x86, 0xF1, 0x81, 0xF1, 0x82, 0xF1, 0x88]
        if limits.longestSend(to: ecu) < long.count { print("long message   ", "NO: this adapter sends at most \(limits.longestSend(to: ecu)) bytes, so most tests and many settings are out") }
        else {
            do { _ = try await link.request(long, to: ecu, timing: LinkTiming()); print("long message   ", "works (answered)") }
            catch LinkError.refused(_, let code) { print("long message   ", String(format: "works (arrived, refused with %02X)", code)) }
            catch { print("long message   ", "NOT PROVEN: \(describe(error)). Do not write with this adapter yet.") }
        }
        await link.close()
    case "read":
        try need(4)
        let (ecu, bus) = try place(arguments[2]), link = try await link(arguments[1], bus)
        for what in arguments[3...] {
            do {
                if what != "codes" {
                    guard let id = hexBytes(what), id.count == 2 else { throw Failure(text: "not a data ID such as 2301") }
                    print(what, hexText(Array(try await link.request([0x22] + id, to: ecu, timing: LinkTiming()).dropFirst(3))))
                } else if ecu.response == nil {
                    let reply = try await link.request([0x13], to: ecu, timing: LinkTiming()).dropFirst()
                    print("codes", reply.isEmpty ? "none" : stride(from: reply.startIndex, to: reply.endIndex - 1, by: 2).map { codeName(reply[$0..<($0 + 2)]) }.joined(separator: " "), "(raw \(hexText(Array(reply))))")
                } else {
                    let reply = try await link.request([0x19, 0x02, 0xFF], to: ecu, timing: LinkTiming()).dropFirst(3)
                    let list = stride(from: reply.startIndex, to: reply.endIndex - 3, by: 4).map { codeName(reply[$0..<($0 + 3)]) + String(format: " (%02X)", reply[$0 + 3]) }
                    print("codes", list.isEmpty ? "none" : list.joined(separator: " "))
                }
            } catch { print(what, describe(error)) }
        }
        await link.close()
    case "send":
        try need(4)
        let (ecu, bus) = try place(arguments[2])
        let messages = try arguments[3...].map { text in
            guard let bytes = hexBytes(text), let service = bytes.first else { throw Failure(text: "\(text) is not hex.") }
            guard mayWrite || isRead(service) || service == 0x10 else {
                throw Failure(text: "\(text) can change the car. Add --write to send it.")
            }
            return bytes
        }
        let link = try await link(arguments[1], bus)
        for message in messages {
            do { print(hexText(message), "->", hexText(try await link.request(message, to: ecu, timing: LinkTiming()))) }
            catch { print(hexText(message), "->", describe(error)) }
        }
        await link.close()
    case "live":
        try need(4)
        let (ecu, bus) = try place(arguments[2]), messages = arguments[3...].compactMap { hexBytes("22" + $0) }
        guard messages.count == arguments.count - 3 else { throw Failure(text: "Data IDs look like 1F0C.") }
        let link = try await link(arguments[1], bus), start = ContinuousClock.now
        var times: [Double] = [], lost = 0, last: [String: String] = [:]
        while ContinuousClock.now - start < .seconds(10) {
            for message in messages {
                let sent = ContinuousClock.now
                do {
                    let reply = try await link.request(message, to: ecu, timing: LinkTiming())
                    times.append((ContinuousClock.now - sent) / .milliseconds(1))
                    last[hexText(Array(message.dropFirst()))] = hexText(Array(reply.dropFirst(3)))
                } catch LinkError.noReply { lost += 1 }
            }
        }
        times.sort()
        print(String(format: "%.1f reads per second, %d answered, %d lost, middle %.0f ms, slowest %.0f ms", Double(times.count) / ((ContinuousClock.now - start) / .seconds(1)),
                     times.count, lost, times.isEmpty ? 0 : times[times.count / 2], times.last ?? 0))
        for (did, value) in last.sorted(by: { $0.key < $1.key }) { print(did, value) }
        await link.close()
    case "test":
        try need(5)
        let (ecu, bus) = try place(arguments[2]), seconds = arguments.count > 5 ? Double(arguments[5]) ?? 0 : 3
        guard let begin = hexBytes(arguments[3]), let end = hexBytes(arguments[4]), [0x2F, 0x31].contains(begin.first), end.first == begin.first, seconds > 0 else {
            throw Failure(text: "START and STOP are whole messages such as 2F28010300010001 and 2F2801000001.")
        }
        guard mayWrite else { throw Failure(text: "This moves something in the car. Add --write to run it.") }
        let link = try await link(arguments[1], bus)
        let run = Task { try await link.runTest(begin, stop: end, on: ecu, for: .seconds(seconds)) }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { print("stopping"); run.cancel() }
        interrupt.resume()
        do {
            let result = try await run.value
            if case .accepted(let reply) = result.start { print("start accepted", hexText(reply)) } else { print("start unclear: no reply") }
            print("stop", result.stop)
        } catch { print("not started:", describe(error)) }
        await link.close()
    case "customize":
        try need(7)
        let (ecu, bus) = try place(arguments[2])
        guard let id = UInt16(arguments[3], radix: 16), let first = Int(arguments[4]), let last = Int(arguments[5]), let value = Int(arguments[6]), first >= 0, last >= first, last - first < 32,
              value >= 0, value < 1 << (last - first + 1) else { throw Failure(text: "Bits count from the highest bit of the first byte, and VALUE must fit them.") }
        let link = try await link(arguments[1], bus)
        let now = Array(try await link.request([0x22, UInt8(id >> 8), UInt8(id & 0xFF)], to: ecu, timing: LinkTiming()).dropFirst(3))
        guard last < now.count * 8 else { await link.close(); throw Failure(text: "The record \(hexText(now)) has only \(now.count * 8) bits.") }
        var wanted = now
        setBits(&wanted, first, last, value)
        print("now   ", hexText(now), " value", bits(now, first, last))
        print("wanted", hexText(wanted), " value", value)
        if mayWrite {
            do {
                let result = try await link.write(id, length: now.count, to: ecu) { var new = $0; setBits(&new, first, last, value); return new }
                print("result", result.outcome, result.wasSent ? "" : "(already set, nothing sent)", result.after.map { "holds \(hexText($0))" } ?? "could not be read back")
            } catch { print("nothing written:", describe(error)) }
        } else { print("Nothing sent. Add --write to make the change.") }
        await link.close()
    case "record":
        try need(3)
        let port = arguments[1], (makers, setup) = try await wire(port), note = arguments.count > 3 ? arguments[3] : port, commands = setup + extraSetup
        let recorder = try RecordingWire(makers[0](), to: URL(filePath: arguments[2]), note: note, simulated: port.hasPrefix("fake:"), setup: commands, keepVIN: keepVIN)
        let link = DiagnosticLink(ELM327Channel([{ recorder }], setup: commands))
        do {
            try await link.open(hsCAN)
            try await standardDrive(link)
        } catch { await link.close(); throw Failure(text: "\(describe(error)). What was received until then is in \(arguments[2]).") }
        await link.close()
        print("saved \(arguments[2])", keepVIN ? "with the VIN" : "with the VIN hidden")
    case "replay":
        try need(2)
        let wire = try ReplayWire(URL(filePath: arguments[1])), link = DiagnosticLink(ELM327Channel([{ wire }], setup: wire.setup))
        do { try await link.open(hsCAN); try await standardDrive(link) } catch { print(describe(error)) }
        await link.close()
        let mismatch = await wire.mismatch, finished = await wire.isFinished
        if let mismatch { throw Failure(text: "differs: \(mismatch)") }
        guard finished else { throw Failure(text: "The recording goes on after the end of the standard drive.") }
        print("plays back without a difference")
    default: print(usage)
    }
} catch {
    print(describe(error))
    exit(1)
}
