import Foundation
import LinkTestKit
import TechstreamLink

let usage = """
techstream-link ports                           adapters this Mac can see (8 s)
techstream-link probe  PORT                     what the adapter is and can do
techstream-link scan   PORT [ECU_COMM.JSON]     which ECUs answer; reads only
techstream-link send   PORT ADDRESS HEX...      one or more messages, such as: send virtual 750+40 222301
techstream-link live   PORT ADDRESS DID...      reads the DIDs for 10 s and counts them
techstream-link record PORT FILE [NOTE]         plays the standard drive and saves it for captures/

PORT     virtual, virtual.faults, fake:NAME (\(FakeELM.Model.all.map(\.name).joined(separator: ", "))),
         /dev/cu.NAME, HOST:PORT, or ble:NAME as shown by ports
--write  lets send pass messages that can change the car
"""

struct Failure: Error { let text: String }
var arguments = Array(CommandLine.arguments.dropFirst())
let mayWrite = arguments.contains("--write")
arguments.removeAll { $0 == "--write" }

let hsCAN = LinkBus.can(bitrate: 500_000, extendedIDs: false)
let bluetooth = arguments.first == "ports" || arguments.dropFirst().first?.hasPrefix("ble:") == true ? BluetoothELMDriver() : nil

func fake(_ port: String) throws -> FakeELM {
    guard let model = FakeELM.Model.all.first(where: { "fake:" + $0.name == port })?.model else { throw Failure(text: "Unknown pretend adapter \(port).") }
    return FakeELM(model, car: VirtualCar())
}
func find(_ port: String, with bluetooth: BluetoothELMDriver) async -> LinkPort {
    let name = port.dropFirst(4)
    let timeout = Task { try await Task.sleep(for: .seconds(15)); print("No Bluetooth adapter called \(name) found."); exit(1) }
    defer { timeout.cancel() }
    for await ports in bluetooth.ports() { if let match = ports.first(where: { $0.name == name }) { return match } }
    exit(1)
}
func link(_ port: String) async throws -> DiagnosticLink {
    let made: any Link
    if port.hasPrefix("virtual") {
        made = try VirtualCarDriver().link(to: LinkPort(kind: VirtualCarDriver.kind, id: port, name: port))
    } else if port.hasPrefix("fake:") {
        let adapter = try fake(port)
        made = DiagnosticLink(ELM327Channel([{ adapter }]))
    } else if port.hasPrefix("ble:"), let bluetooth {
        made = try bluetooth.link(to: await find(port, with: bluetooth))
    } else if port.hasPrefix("/dev/") {
        let driver = SerialELMDriver()
        made = try driver.link(to: LinkPort(kind: driver.kind, id: port, name: String(port.dropFirst(8))))
    } else {
        let driver = WiFiELMDriver(addresses: [port])
        made = try driver.link(to: LinkPort(kind: driver.kind, id: port, name: port))
    }
    try await made.open(hsCAN)
    return made as! DiagnosticLink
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
        print("29-bit, K-line", limits.extendedIDs, limits.kLine)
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
            targets = CarProfile.standard.ecus.map { ($0.system, $0.address) }
        }
        let places = Dictionary(grouping: targets, by: \.ecu).sorted { ($0.key.request, $0.key.extra ?? 0) < ($1.key.request, $1.key.extra ?? 0) }
        let link = try await link(arguments[1]), start = ContinuousClock.now
        var found = 0
        for (ecu, names) in places {
            let shown = String(format: "%03X", ecu.request) + (ecu.extra.map { String(format: "+%02X", $0) } ?? "")
            do {
                // Any answer will do, a refusal included.
                do { _ = try await link.request([0x3E, 0x00], to: ecu, timing: LinkTiming()) } catch LinkError.refused {}
                found += 1
                print(shown, names.map(\.name).joined(separator: " or "), separator: "\t")
            } catch LinkError.noReply { continue }
        }
        print("\(found) of \(places.count) addresses answered in \(ContinuousClock.now - start)")
        await link.close()
    case "send":
        try need(4)
        let ecu = try address(arguments[2])
        let messages = try arguments[3...].map { text in
            guard let bytes = hexBytes(text), let service = bytes.first else { throw Failure(text: "\(text) is not hex.") }
            guard mayWrite || [0x01, 0x03, 0x09, 0x10, 0x19, 0x1A, 0x21, 0x22, 0x3E].contains(service) else {
                throw Failure(text: "\(text) can change the car. Add --write to send it.")
            }
            return bytes
        }
        let link = try await link(arguments[1])
        for message in messages {
            do { print(hexText(message), "->", hexText(try await link.request(message, to: ecu, timing: LinkTiming()))) }
            catch { print(hexText(message), "->", describe(error)) }
        }
        await link.close()
    case "live":
        try need(4)
        let ecu = try address(arguments[2]), messages = arguments[3...].compactMap { hexBytes("22" + $0) }
        let link = try await link(arguments[1]), start = ContinuousClock.now
        var count = 0
        while ContinuousClock.now - start < .seconds(10) {
            for message in messages { _ = try await link.request(message, to: ecu, timing: LinkTiming()); count += 1 }
        }
        print(String(format: "%.1f requests per second (%d in 10 s)", Double(count) / ((ContinuousClock.now - start) / .seconds(1)), count))
        await link.close()
    case "record":
        try need(3)
        let port = arguments[1], isFake = port.hasPrefix("fake:")
        let inner: any LinkWire
        if isFake { inner = try fake(port) }
        else if port.hasPrefix("ble:"), let bluetooth { inner = try bluetooth.wire(to: await find(port, with: bluetooth)) }
        else if port.hasPrefix("/dev/") { inner = SerialWire(path: port, baud: 38400) }
        else if let split = port.lastIndex(of: ":"), let number = UInt16(port[port.index(after: split)...]) { inner = SocketWire(host: String(port[..<split]), port: number) }
        else { throw Failure(text: "record works with fake:, ble:, /dev/cu. and HOST:PORT.") }
        let note = arguments.count > 3 ? arguments[3] : port
        let wire = try RecordingWire(inner, to: URL(filePath: arguments[2]), note: note, simulated: isFake)
        let link = DiagnosticLink(ELM327Channel([{ wire }]))
        try await link.open(hsCAN)
        try await standardDrive(link)
        await link.close()
        print("saved \(arguments[2])")
    default: print(usage)
    }
} catch {
    print(describe(error))
    exit(1)
}
