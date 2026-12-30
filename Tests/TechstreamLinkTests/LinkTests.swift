import Network
import XCTest
import LinkTestKit
import TechstreamLink

let engine = ECUAddress(request: 0x700, response: 0x708)
let brakes = ECUAddress(request: 0x7B0, response: 0x7B8)
let climate = ECUAddress(request: 0x7C4, response: 0x7CC)
let mainBody = ECUAddress(request: 0x750, response: 0x758, extra: 0x40)
let tires = ECUAddress(request: 0x750, response: 0x758, extra: 0x2A)
let hsCAN = LinkBus.can(bitrate: 500_000, extendedIDs: false)

extension Link {
    func ask(_ hex: String, _ ecu: ECUAddress, _ timing: LinkTiming = LinkTiming()) async throws -> String {
        hexText(try await request(hexBytes(hex)!, to: ecu, timing: timing))
    }
}

@MainActor func expect(_ expected: LinkError, line: UInt = #line, _ body: @MainActor () async throws -> Void) async {
    do { try await body(); XCTFail("expected \(expected)", line: line) }
    catch { XCTAssertEqual(error as? LinkError, expected, line: line) }
}

/// Every way to reach the virtual car: directly, through a pretend CAN cable, and through each pretend ELM327.
@MainActor func eachLink(longOnly: Bool = false, faults: [String: VirtualCar.Fault] = [:], block: Int = 0,
                      _ body: @MainActor (String, DiagnosticLink, VirtualCar) async throws -> Void) async throws {
    for name in ["virtual", "raw CAN"] {
        let car = VirtualCar(faults: faults)
        let link = DiagnosticLink(name == "virtual" ? VirtualChannel(car) : CANChannel(FakeCANPort(car: car, block: block), kind: J2534Driver().kind))
        try await link.open(hsCAN)
        do { try await body(name, link, car) } catch { XCTFail("\(name): \(error)") }
        await link.close()
    }
    for (name, model) in FakeELM.Model.all where !(longOnly && model.refuses.contains("ATAL")) {
        let car = VirtualCar(faults: faults), adapter = FakeELM(model, car: car, block: block)
        let link = DiagnosticLink(ELM327Channel([{ adapter }]))
        try await link.open(hsCAN)
        do { try await body(name, link, car) } catch { XCTFail("\(name): \(error)") }
        await link.close()
    }
}

@MainActor
final class SplittingTests: XCTestCase {
    /// Frames others recorded from a Toyota's tire pressure ECU (racechrono.com/forum/d/2178-2178).
    func testRecordedToyotaReply() throws {
        let frames = ["2A100D6210050 09D", "2A21009A008F008D", "2A22000000000000"].map { hexBytes($0.filter { $0 != " " })! }
        guard case .first(let total, let start) = ISOTP.parse(frames[0], extra: 0x2A) else { return XCTFail() }
        var parts = ISOTP.Assembler(total: total, start)
        guard case .next(1, let second) = ISOTP.parse(frames[1], extra: 0x2A) else { return XCTFail() }
        XCTAssertEqual(parts.add(1, second), .more)
        guard case .next(2, let third) = ISOTP.parse(frames[2], extra: 0x2A) else { return XCTFail() }
        XCTAssertEqual(parts.add(2, third), .whole(hexBytes("621005009D009A008F008D0000")!))
        XCTAssertNil(ISOTP.parse(frames[0], extra: 0x40), "another gateway ECU's frame")
    }

    func testEveryLengthSurvives() {
        for extra in [nil, UInt8(0x40)] {
            for count in [1, 5, 6, 7, 8, 20, 34, 253, 4095] {
                let message = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) }
                let frames = ISOTP.frames(message, extra: extra)
                XCTAssert(frames.allSatisfy { $0.count == 8 })
                var parts: ISOTP.Assembler?, back: [UInt8]?
                for frame in frames {
                    switch ISOTP.parse(frame, extra: extra) {
                    case .single(let bytes): back = bytes
                    case .first(let total, let bytes): parts = ISOTP.Assembler(total: total, bytes)
                    case .next(let n, let bytes): if case .whole(let all) = parts!.add(n, bytes) { back = all }
                    default: XCTFail()
                    }
                }
                XCTAssertEqual(back, message, "\(count) bytes")
            }
        }
    }
}

@MainActor
final class LinkTests: XCTestCase {
    func testReadsAndRefusals() async throws {
        try await eachLink { name, link, _ in
            let rpm = try await link.ask("221F0C", engine)
            XCTAssert(rpm.hasPrefix("621F0C") && rpm.count == 10, "\(name): \(rpm)")
            let body = try await link.ask("222301", mainBody)
            XCTAssertEqual(body, "62230100000000", name)
            let vin = try await link.ask("22F190", mainBody)
            XCTAssertEqual(String(decoding: hexBytes(vin)!.dropFirst(3), as: UTF8.self), "JTJHGCEZSIMULATED", name)
            await expect(.refused(service: 0x22, code: 0x31)) { _ = try await link.ask("22FFFF", engine) }
            await expect(.noReply) { _ = try await link.ask("3E00", ECUAddress(request: 0x7E9, response: 0x7F1)) }
            await expect(.noReply) { _ = try await link.ask("3E00", ECUAddress(request: 0x750, response: 0x758, extra: 0x99)) }
        }
    }

    func testLongestRecordOfEveryECU() async throws {
        try await eachLink { name, link, _ in
            for ecu in CarProfile.standard.ecus {
                let (did, record) = ecu.dids.max { ($0.value.h.count, $0.key) < ($1.value.h.count, $1.key) }!
                let reply = try await link.ask("22" + did, ecu.address)
                XCTAssertEqual(reply.count, 6 + record.h.count, "\(name) \(ecu.system) \(did)")
            }
        }
    }

    func testCodes() async throws {
        try await eachLink { name, link, _ in
            let all = try await link.ask("1902FF", engine)
            XCTAssertEqual(all, "5902FF051A152F13A5112822371228", name)
            let failing = try await link.ask("190201", engine)
            XCTAssertEqual(failing, "5902FF051A152F", name)
            let snapshot = CarProfile.standard.ecus[0].snapshots.keys.sorted()[0]
            _ = try await link.ask("22" + snapshot, engine)
            let cleared = try await link.ask("14FFFFFF", engine)
            XCTAssertEqual(cleared, "54", name)
            let after = try await link.ask("1902FF", engine)
            XCTAssertEqual(after, "5902FF", name)
            await expect(.refused(service: 0x22, code: 0x31)) { _ = try await link.ask("22" + snapshot, engine) }
        }
    }

    func testOptionWriteAndReadBack() async throws {
        // Block 1: some Toyota ECUs confirm every frame of a long message.
        for block in [0, 1] {
            try await eachLink(longOnly: true, block: block) { name, link, _ in
                await expect(.refused(service: 0x2E, code: 0x7F)) { _ = try await link.ask("2E230101000000", mainBody) }
                _ = try await link.ask("1003", mainBody)
                let written = try await link.ask("2E230101000001", mainBody)
                XCTAssertEqual(written, "6E2301", name)
                let back = try await link.ask("222301", mainBody)
                XCTAssertEqual(back, "62230101000001", name)
                await expect(.refused(service: 0x2E, code: 0x13)) { _ = try await link.ask("2E230101", mainBody) }
                await expect(.refused(service: 0x2E, code: 0x31)) { _ = try await link.ask("2E2301FF000000", mainBody) }
            }
        }
    }

    func testActiveTestStartStop() async throws {
        let test = CarProfile.standard.ecus[0].tests.filter { $0.value >= 2 }.min { $0.key < $1.key }!
        let ones = String(repeating: "FF", count: test.value), zeros = String(repeating: "00", count: test.value)
        try await eachLink(longOnly: true) { name, link, _ in
            await expect(.refused(service: 0x2F, code: 0x7F)) { _ = try await link.ask("2F\(test.key)03\(ones)\(ones)", engine) }
            _ = try await link.ask("1003", engine)
            let on = try await link.ask("2F\(test.key)03\(ones)\(ones)", engine)
            XCTAssertEqual(on, "6F\(test.key)03\(ones)", name)
            let running = try await link.ask("22\(test.key)", engine)
            XCTAssertEqual(running, "62\(test.key)\(ones)", name)
            _ = try await link.ask("2F\(test.key)00\(ones)", engine)
            let off = try await link.ask("22\(test.key)", engine)
            XCTAssertEqual(off, "62\(test.key)\(zeros)", name)
        }
    }

    func testRoutine() async throws {
        let id = CarProfile.standard.ecus[0].routines[0]
        try await eachLink { name, link, _ in
            _ = try await link.ask("1003", engine)
            await expect(.refused(service: 0x31, code: 0x24)) { _ = try await link.ask("3102\(id)", engine) }
            for step in ["01", "03", "02"] {
                let reply = try await link.ask("31\(step)\(id)", engine)
                XCTAssertEqual(reply, "71\(step)\(id)", name)
            }
        }
    }

    func testPublicServices() async throws {
        let obd = ECUAddress(request: 0x7E0, response: 0x7E8)
        try await eachLink { name, link, _ in
            let rpm = try await link.ask("010C", obd)
            XCTAssert(rpm.hasPrefix("410C") && rpm.count == 8, name)
            let map = hexBytes(try await link.ask("0100", obd))!
            XCTAssertNotEqual(map[3] & 0x10, 0, "\(name): 0C is listed")
            let codes = try await link.ask("03", obd)
            XCTAssertEqual(codes, "4303051A13A52237", name)
            let vin = try await link.ask("0902", obd)
            XCTAssertEqual(vin.count, 40, name)
        }
    }

    func testBroadcast() async throws {
        let expected = CarProfile.standard.ecus.filter(\.functional).compactMap(\.response).sorted()
        try await eachLink { name, link, _ in
            let answers = try await link.broadcast([0x3E, 0x00], to: 0x7DF, window: .milliseconds(600))
            XCTAssertEqual(answers.map(\.source), expected, name)
            let vins = try await link.broadcast([0x09, 0x02], to: 0x7DF, window: .milliseconds(300))
            XCTAssertEqual(vins.first?.source, 0x7E8, "\(name): a long reply to a message for everyone")
            XCTAssertEqual(vins.first?.payload.count, 20, name)
            // The filter for everyone must not stay on.
            _ = try await link.ask("222301", mainBody)
        }
    }

    func testSlowSilentAndRefusingECUs() async throws {
        let faults: [String: VirtualCar.Fault] = ["A_C_P5": .slow(times: 2, each: .milliseconds(1500)), "ABS_P5": .silent, "Engine_P5": .refuse(0x22)]
        try await eachLink(faults: faults) { name, link, car in
            let start = ContinuousClock.now
            let reply = try await link.ask("1902FF", climate)
            XCTAssert(reply.hasPrefix("5902FF") && reply.count == 14, "\(name): \(reply)")
            XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(2900), name)
            let asked = await car.log.filter { $0.system == "A_C_P5" }.count
            XCTAssertEqual(asked, 1, "\(name): waiting must not send again")
            await expect(.noReply) { _ = try await link.ask("3E00", brakes) }
            await expect(.refused(service: 0x22, code: 0x22)) { _ = try await link.ask("221F0C", engine) }
        }
    }

    func testLostWriteReplyIsUnknownAndSentOnce() async throws {
        try await eachLink(longOnly: true, faults: ["JBUnity_P5": .loseWriteReply]) { name, link, car in
            _ = try await link.ask("1003", mainBody)
            await expect(.noReply) { _ = try await link.ask("2E230101000001", mainBody) }
            let back = try await link.ask("222301", mainBody)
            XCTAssertEqual(back, "62230101000001", "\(name): the write did happen")
            let writes = await car.log.filter { $0.payload.first == 0x2E }.count
            XCTAssertEqual(writes, 1, name)
        }
    }

    func testCutDownCopySaysWhatItCannotDo() async throws {
        let link = DiagnosticLink(ELM327Channel([{ FakeELM(.cutDown, car: VirtualCar()) }]))
        try await link.open(hsCAN)
        let limits = await link.limits
        XCTAssertFalse(limits.splitsLongMessages)
        XCTAssertEqual(limits.longestSend(to: engine), 6)
        XCTAssertEqual(limits.longestSend(to: mainBody), 5)
        await expect(.unsupported("This adapter can send at most 5 bytes to this ECU. The message has 7.")) { _ = try await link.ask("2E230101000001", mainBody) }
    }

    /// A short text buffer cuts long replies. That must be an error, never a shortened value.
    func testOverflowIsNotAValue() async throws {
        var model = FakeELM.Model.genuine
        model.buffer = 200
        let link = DiagnosticLink(ELM327Channel([{ [model] in FakeELM(model, car: VirtualCar()) }]))
        try await link.open(hsCAN)
        let (did, _) = CarProfile.standard.ecus[0].dids.max { $0.value.h.count < $1.value.h.count }!
        await expect(.noReply) { _ = try await link.ask("22" + did, engine) }
        _ = try await link.ask("221F0C", engine)
    }
}

@MainActor
final class ConnectionTests: XCTestCase {
    func testSessionKeptThenDropped() async throws {
        for useAdapter in [false, true] {
            let car = VirtualCar(sessionTimeout: .milliseconds(1200))
            let channel: any LinkChannel = useAdapter ? ELM327Channel([{ FakeELM(.genuine, car: car) }]) : VirtualChannel(car)
            let link = DiagnosticLink(channel, beat: .milliseconds(300))
            try await link.open(hsCAN)
            _ = try await link.ask("1003", engine)
            _ = try await link.ask("1003", mainBody)
            await link.keepAlive([engine, mainBody])
            try await Task.sleep(for: .seconds(3))
            var sessions = await [car.session(of: "Engine_P5"), car.session(of: "JBUnity_P5")]
            XCTAssertEqual(sessions, [3, 3], "kept")
            await link.keepAlive([mainBody])
            try await Task.sleep(for: .seconds(2))
            sessions = await [car.session(of: "Engine_P5"), car.session(of: "JBUnity_P5")]
            XCTAssertEqual(sessions, [1, 3], "only the last list is kept")
            await link.close()
            try await Task.sleep(for: .seconds(2))
            let left = await car.session(of: "JBUnity_P5")
            XCTAssertEqual(left, 1, "closing stops it")
        }
    }

    func testDroppedLinkStopsATest() async throws {
        let car = VirtualCar(sessionTimeout: .milliseconds(500)), did = CarProfile.standard.ecus[0].tests.first { $0.value == 1 }!.key
        let link = DiagnosticLink(VirtualChannel(car), beat: .milliseconds(100))
        try await link.open(hsCAN)
        _ = try await link.ask("1003", engine)
        _ = try await link.ask("2F\(did)0301FF", engine)
        await link.keepAlive([engine])
        await car.unplug()
        try await Task.sleep(for: .seconds(1))
        let again = DiagnosticLink(VirtualChannel(car))
        try await again.open(hsCAN)
        let state = try await again.ask("22\(did)", engine)
        XCTAssertEqual(state, "62\(did)00")
    }

    func testUnpluggedIsFinal() async throws {
        let car = VirtualCar(), adapter = FakeELM(.genuine, car: car)
        let unplugCar: @Sendable () async -> Void = { await car.unplug() }, unplugAdapter: @Sendable () async -> Void = { await adapter.unplug() }
        for (link, pull) in [(DiagnosticLink(VirtualChannel(car)), unplugCar), (DiagnosticLink(ELM327Channel([{ adapter }])), unplugAdapter)] {
            try await link.open(hsCAN)
            await pull()
            var last: LinkState?
            for await state in link.states() { last = state; if case .lost = state { break } }
            guard case .lost(let why) = last else { return XCTFail() }
            await expect(.lost(why)) { _ = try await link.ask("3E00", engine) }
            await expect(.lost(why)) { try await link.open(hsCAN) }
        }
    }

    func testAdapterRestartEndsTheConnection() async throws {
        var model = FakeELM.Model.genuine
        model.restartsAfter = 2
        let link = DiagnosticLink(ELM327Channel([{ [model] in FakeELM(model, car: VirtualCar()) }]))
        try await link.open(hsCAN)
        _ = try await link.ask("3E00", engine)
        _ = try await link.ask("3E00", engine)
        await expect(.lost("The adapter restarted: ELM327 v2.2.")) { _ = try await link.ask("3E00", engine) }
        await expect(.lost("The adapter restarted: ELM327 v2.2.")) { _ = try await link.ask("3E00", engine) }
    }

    func testOrderAndCancelling() async throws {
        for useAdapter in [false, true] {
            let car = VirtualCar(faults: ["Engine_P5": .slow(times: 1, each: .milliseconds(400))])
            let link = DiagnosticLink(useAdapter ? ELM327Channel([{ FakeELM(.genuine, car: car) }]) : VirtualChannel(car))
            try await link.open(hsCAN)
            let first = Task { try await link.ask("221F0C", engine) }
            try await Task.sleep(for: .milliseconds(80))
            let second = Task { try await link.ask("221F05", engine) }
            try await Task.sleep(for: .milliseconds(20))
            let third = Task { try await link.ask("222301", mainBody) }
            try await Task.sleep(for: .milliseconds(20))
            second.cancel()  // Still queued: never sent.
            first.cancel()  // Already sent: runs to its end.
            let one = try await first.value
            XCTAssert(one.hasPrefix("621F0C"))
            do { _ = try await second.value; XCTFail() } catch { XCTAssert(error is CancellationError) }
            let three = try await third.value
            XCTAssertEqual(three, "62230100000000")
            let sent = await car.log.map { hexText($0.payload) }
            XCTAssertEqual(sent, ["221F0C", "222301"])
        }
    }

    func testNotOpenAndWrongBus() async throws {
        let link = DiagnosticLink(VirtualChannel(VirtualCar()))
        await expect(.notOpen) { _ = try await link.ask("3E00", engine) }
        do { try await link.open(.kLine(baud: 10400)); XCTFail() } catch { guard case LinkError.unsupported = error else { return XCTFail() } }
        try await link.open(hsCAN)
        await link.close()
        await expect(.notOpen) { _ = try await link.ask("3E00", engine) }
        try await link.open(hsCAN)
        _ = try await link.ask("3E00", engine)
    }

    /// A lone carriage return makes an ELM327 repeat its last command, which could be a write.
    func testNeverRepeatsACommand() async throws {
        let car = VirtualCar(), adapter = FakeELM(.stn, car: car)
        let link = DiagnosticLink(ELM327Channel([{ adapter }]))
        try await link.open(hsCAN)
        for _ in 0..<30 { _ = try await link.ask("14FFFFFF", engine) }
        let clears = await car.log.filter { $0.payload.first == 0x14 }.count
        XCTAssertEqual(clears, 30)
    }

    func testVirtualDriver() async throws {
        let driver = VirtualCarDriver()
        XCTAssertTrue(driver.kind.isSimulated)
        XCTAssertTrue(try driver.link(to: VirtualCarDriver.car).kind.isSimulated)
        let wifi = WiFiELMDriver(addresses: ["10.0.0.1:35000"])
        XCTAssertEqual(try wifi.link(to: LinkPort(kind: wifi.kind, id: "10.0.0.1:35000", name: "")).kind, wifi.kind)
        XCTAssertFalse(wifi.kind.isSimulated)
        for await ports in driver.ports() { XCTAssertEqual(ports.prefix(3).map(\.id), ["virtual", "virtual.faults", "virtual.big"]); break }
        // What is written survives a reconnect, so the app can read it back.
        for step in 0..<2 {
            let link = try driver.link(to: VirtualCarDriver.car)
            try await link.open(hsCAN)
            if step == 0 { _ = try await link.ask("1003", mainBody); _ = try await link.ask("2E230101000000", mainBody) }
            let back = try await link.ask("222301", mainBody)
            XCTAssertEqual(back, "62230101000000")
            await link.close()
        }
    }
}

@MainActor
final class AdapterTests: XCTestCase {
    func testList() {
        XCTAssertGreaterThanOrEqual(AdapterInfo.all.count, 4)
        XCTAssertEqual(AdapterInfo.find(name: "IOS-Vlink")?.id, "vgate-icar-pro")
        XCTAssertEqual(AdapterInfo.find(name: "vLinker MC-IOS")?.id, "vlinker-mc-plus")
        XCTAssertEqual(AdapterInfo.find(name: "OBDII")?.id, "elm327-clone")
        XCTAssertNil(AdapterInfo.find(name: "AirPods"))
    }

    /// Every file in captures/ must play back through today's driver, byte for byte.
    func testCaptures() async throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "captures")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let wire = try ReplayWire(file), link = DiagnosticLink(ELM327Channel([{ wire }], setup: wire.setup))
            try await link.open(hsCAN)
            try await standardDrive(link)
            await link.close()
            let mismatch = await wire.mismatch, finished = await wire.isFinished
            XCTAssertNil(mismatch, file.lastPathComponent)
            XCTAssertTrue(finished, file.lastPathComponent)
        }
    }

    /// Wi-Fi without hardware: a local socket with a pretend adapter behind it.
    func testSocket() async throws {
        let listener = try NWListener(using: .tcp), adapter = FakeELM(.genuine, car: VirtualCar())
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task { for await bytes in await adapter.open() { connection.send(content: Data(bytes), completion: .idempotent) }; connection.cancel() }
            @Sendable func listen() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, isLast, error in
                    Task { if let data { try? await adapter.write(Array(data)) }; if !isLast, error == nil { listen() } }
                }
            }
            listen()
        }
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 5)
        let driver = WiFiELMDriver(addresses: ["127.0.0.1:\(listener.port!.rawValue)"])
        for await ports in driver.ports() {
            let link = try driver.link(to: ports[0])
            try await link.open(hsCAN)
            let reply = try await link.ask("222301", mainBody)
            XCTAssertEqual(reply, "62230100000000")
            await adapter.unplug()
            await expect(.lost("The connection to the adapter dropped.")) { while true { _ = try await link.ask("3E00", engine) } }
            break
        }
        listener.cancel()
    }

    /// Serial ports without hardware: a pseudo-terminal with a pretend adapter on the other end.
    func testSerialPort() async throws {
        let main = posix_openpt(O_RDWR | O_NOCTTY)
        XCTAssert(main >= 0 && grantpt(main) == 0 && unlockpt(main) == 0)
        let path = String(cString: ptsname(main)), adapter = FakeELM(.genuine, car: VirtualCar())
        let replies = await adapter.open()
        let toPort = Task { for await bytes in replies { _ = bytes.withUnsafeBytes { write(main, $0.baseAddress, $0.count) } } }
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = read(main, &buffer, buffer.count)
                guard count > 0 else { return }
                let bytes = Array(buffer.prefix(count))
                Task { try? await adapter.write(bytes) }
            }
        }
        let link = DiagnosticLink(ELM327Channel([{ SerialWire(path: path, baud: 38400) }]))
        try await link.open(hsCAN)
        let reply = try await link.ask("222301", mainBody)
        XCTAssertEqual(reply, "62230100000000")
        let other = DiagnosticLink(ELM327Channel([{ SerialWire(path: path, baud: 38400) }]))
        do { try await other.open(hsCAN); XCTFail("two programs on one port") } catch { guard case LinkError.lost = error else { return XCTFail() } }
        await link.close()
        toPort.cancel()
        close(main)
    }
}
