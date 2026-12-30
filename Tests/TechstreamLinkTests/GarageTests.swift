import XCTest
import LinkTestKit
import TechstreamLink

@MainActor
final class GarageTests: XCTestCase {
    func testCars() async throws {
        let can = CarProfile.big.ecus.filter { $0.old == nil }
        XCTAssertGreaterThanOrEqual(can.count, 40)
        XCTAssertGreaterThanOrEqual(can.filter { $0.request == 0x750 }.count, 20)
        XCTAssertEqual(CarProfile.big.ecus.filter { $0.old != nil }.map(\.request), [0x13, 0x40])
        for car in CarProfile.all {
            XCTAssertEqual(Set(car.ecus.map(\.address)).count, car.ecus.count, car.name)
            XCTAssertEqual(Set(car.ecus.compactMap(\.obd)).count, car.ecus.compactMap(\.obd).count, car.name)
            XCTAssertEqual(car.vin.count, 17, car.name)
        }
        XCTAssertEqual(CarProfile.standard.ecus.count, 16)
        XCTAssertEqual(VirtualCarDriver.namedCars.count, 5)
        let driver = VirtualCarDriver()
        for port in VirtualCarDriver.namedCars {
            let link = try driver.link(to: port)
            try await link.open(hsCAN)
            _ = try await link.ask("1902FF", engine)
            await link.close()
        }
        XCTAssertThrowsError(try driver.link(to: LinkPort(kind: driver.kind, id: "virtual.nothing", name: "")))
    }

    func testBigCarOverEveryKindOfLink() async throws {
        let ecus = CarProfile.big.ecus.filter { $0.old == nil }
        for name in ["raw CAN", "late-ble"] {
            let car = VirtualCar(.big)
            let link = DiagnosticLink(name == "raw CAN" ? CANChannel(FakeCANPort(car: car), kind: J2534Driver().kind) : ELM327Channel([{ FakeELM(.lateBLE, car: car) }]))
            try await link.open(hsCAN)
            for ecu in ecus { _ = try await link.ask("3E00", ecu.address) }
            await link.close()
        }
    }

    /// Engine and cruise control are one box: their data comes from the same address, and from 7E0 too.
    func testTwoSystemsOnOneAddress() async throws {
        let link = DiagnosticLink(VirtualChannel(VirtualCar(.big)))
        try await link.open(hsCAN)
        for did in ["1F0C", "15DB"] {
            for address in [engine, ECUAddress(request: 0x7E0, response: 0x7E8)] {
                let reply = try await link.ask("22" + did, address)
                XCTAssert(reply.hasPrefix("62" + did), reply)
            }
        }
    }

    func testBigCarFaults() async throws {
        let link = try VirtualCarDriver().link(to: VirtualCarDriver.bigCar)
        try await link.open(hsCAN)
        await expect(.refused(service: 0x22, code: 0x22)) { _ = try await link.ask("22F181", ECUAddress(request: 0x792, response: 0x79A)) }
        let start = ContinuousClock.now
        _ = try await link.ask("1902FF", climate)
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(1300))
        let key = CarProfile.big.ecus.first { $0.system == "SMART_P5" }!, option = key.options.min { $0.key < $1.key }!
        let field = option.value[0], did = UInt16(option.key, radix: 16)!, length = key.dids[option.key]!.h.count / 2
        let result = try await link.write(did, length: length, to: key.address) { var new = $0; setBits(&new, field.first, field.last, field.values.last!); return new }
        XCTAssertEqual(result.outcome, .confirmed, "the reply is lost, the write is not")
        await link.close()
    }

    func testWarmUp() async throws {
        let car = VirtualCar(), link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        func value(_ did: String) async throws -> Int { Int(try await link.ask("22" + did, engine).dropFirst(6), radix: 16)! }
        let coldSpeed = try await value("1F0C") / 4, coldWater = try await value("1F05") - 40
        XCTAssert((1150...1320).contains(coldSpeed), "\(coldSpeed) rpm")
        XCTAssert((18...32).contains(coldWater), "\(coldWater) degrees")
        await car.advance(.seconds(60))
        let later = try await value("1F05") - 40
        XCTAssert(later > coldWater + 10 && later < 75, "\(later) degrees")
        await car.advance(.seconds(900))
        let warmSpeed = try await value("1F0C") / 4, warmWater = try await value("1F05") - 40, road = try await value("1F0D")
        XCTAssert((675...765).contains(warmSpeed), "\(warmSpeed) rpm")
        XCTAssert((77...87).contains(warmWater), "\(warmWater) degrees")
        XCTAssertEqual(road, 0)
        await link.close()
    }

    func testStoredValuesStayUntilCleared() async throws {
        let car = VirtualCar(), link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        // Main Body: a record that can be written and has a stored copy; else the engine's moving speed is enough.
        let stored = CarProfile.standard.ecus[0].snapshots.first { $0.value == "1F0C" }!.key
        let first = try await link.ask("22" + stored, engine)
        await car.advance(.seconds(3))
        let second = try await link.ask("22" + stored, engine), live = try await link.ask("221F0C", engine)
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first.dropFirst(6), live.dropFirst(6))

        let test = CarProfile.standard.ecus.lazy.flatMap { ecu in ecu.snapshots.compactMap { ecu.tests[$0.value] == nil || ecu.codes.isEmpty ? nil : (ecu, $0.key, $0.value) } }.first
        if let (ecu, copy, did) = test {
            let before = try await link.ask("22" + copy, ecu.address), ones = String(repeating: "FF", count: ecu.tests[did]!)
            _ = try await link.ask("1003", ecu.address)
            _ = try await link.ask("2F\(did)03\(ones)\(ones)", ecu.address)
            let after = try await link.ask("22" + copy, ecu.address)
            XCTAssertEqual(before, after, "a running test")
        }

        let frame = try await link.ask("1904051A15FF", engine)
        XCTAssert(frame.hasPrefix("5904051A152F01"), frame)
        await expect(.refused(service: 0x19, code: 0x31)) { _ = try await link.ask("1904000000FF", engine) }
        let list = try await link.ask("1903", engine)
        XCTAssertEqual(list, "5903051A150113A5110122371201")
        _ = try await link.ask("14FFFFFF", engine)
        await expect(.refused(service: 0x19, code: 0x31)) { _ = try await link.ask("1904051A15FF", engine) }
        await expect(.refused(service: 0x22, code: 0x31)) { _ = try await link.ask("22" + stored, engine) }
        await link.close()
    }

    /// A long message that changes nothing, for testing a new adapter.
    func testSeveralDIDsInOneRequest() async throws {
        try await eachLink(longOnly: true) { name, link, _ in
            let reply = try await link.ask("22FFFFF1901F0D1F05", engine)
            XCTAssert(reply.hasPrefix("62F190") && reply.count == 2 + 4 + 34 + 6 + 6, "\(name): \(reply)")
            await expect(.refused(service: 0x22, code: 0x31)) { _ = try await link.ask("22FFFFFFFDFFFCFFFB", engine) }
        }
    }
}

@MainActor
final class KLineTests: XCTestCase {
    private let body = ECUAddress(request: 0x40, response: nil), engine = ECUAddress(request: 0x13, response: nil)

    func testOldECUs() async throws {
        for name in ["virtual"] + FakeELM.Model.all.map(\.name) {
            let car = VirtualCar(.big), model = FakeELM.Model.all.first { $0.name == name }?.model
            let link = DiagnosticLink(model.map { model in ELM327Channel([{ FakeELM(model, car: car) }]) } ?? VirtualChannel(car))
            try await link.open(.kLine(baud: 9600))
            let limits = await link.limits
            XCTAssert(limits.kLine && limits.isExperimental, name)
            for (ecu, clear) in [(body, "14"), (engine, "04")] {
                let codes = try await link.ask("13", ecu)
                XCTAssert(codes.hasPrefix("53") && codes.count == 10, "\(name): \(codes)")
                let live = try await link.ask("A4010402", ecu)
                XCTAssertEqual(live, "E4010402071D", name)
                await expect(.refused(service: 0x22, code: 0x11)) { _ = try await link.ask("222301", ecu) }
                _ = try await link.ask(clear, ecu)
                let after = try await link.ask("13", ecu)
                XCTAssertEqual(after, "53", name)
            }
            await expect(.noReply) { _ = try await link.ask("13", ECUAddress(request: 0x29, response: nil)) }
            do { _ = try await link.ask("3E00", TechstreamLinkTests.engine); XCTFail(name) } catch { XCTAssertNotNil(error as? LinkError, name) }
            await link.close()
            // The same adapter goes back to CAN afterwards.
            try await link.open(hsCAN)
            _ = try await link.ask("3E00", mainBody)
            await link.close()
        }
    }

    func testWrongStartOrSpeedIsSilence() async throws {
        let car = VirtualCar(.big)
        let link = DiagnosticLink(ELM327Channel([{ FakeELM(.genuine, car: car) }]))
        for bus in [LinkBus.kLine(baud: 10400), .kLine(baud: 9600, start: .slow), .kLine(baud: 9600, start: .slow9141)] {
            try await link.open(bus)
            await expect(.noReply) { _ = try await link.ask("13", self.body) }
            await link.close()
        }
        let log = await car.log.count
        XCTAssertEqual(log, 0, "nothing is sent to an ECU that did not wake up")
        do { try await link.open(.kLine(baud: 4800)); XCTFail() } catch { guard case LinkError.unsupported = error else { return XCTFail() } }
    }

    func testSleepingECUIsWokenAgain() async throws {
        let car = VirtualCar(.big), adapter = FakeELM(.genuine, car: car), link = DiagnosticLink(ELM327Channel([{ adapter }]))
        try await link.open(.kLine(baud: 9600))
        _ = try await link.ask("13", body)
        try await Task.sleep(for: .seconds(5.5))
        _ = try await link.ask("13", body)
        await link.keepAlive([body])
        try await Task.sleep(for: .seconds(5.5))
        _ = try await link.ask("13", body)
        let starts = await adapter.commands.filter { $0 == "ATFI" }.count
        XCTAssertEqual(starts, 2, "kept awake the second time")
        await link.close()
    }

    func testMessages() {
        XCTAssertEqual(ELM327Channel.kLineMessage("83F140C1E98FED")?.data, [0xC1, 0xE9, 0x8F])
        XCTAssertEqual(ELM327Channel.kLineMessage("80F1400153" + "05")?.data, [0x53])
        XCTAssertEqual(ELM327Channel.kLineMessage("486B104100BE3EB811C9")?.id, 0x10)
        XCTAssertNil(ELM327Channel.kLineMessage("83F140C1E98FEE"), "wrong checksum")
        XCTAssertNil(ELM327Channel.kLineMessage("83F140C1E9"), "cut off")
    }
}

@MainActor
final class RecordingTests: XCTestCase {
    private func record(_ model: FakeELM.Model, keepVIN: Bool = false, setup: [String] = [], _ drive: (DiagnosticLink) async throws -> Void) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jsonl")
        let adapter = FakeELM(model, car: VirtualCar()), wire = try RecordingWire(adapter, to: url, note: "test", simulated: true, setup: setup, keepVIN: keepVIN)
        let link = DiagnosticLink(ELM327Channel([{ wire }], setup: setup))
        try await link.open(hsCAN)
        try await drive(link)
        await link.close()
        return url
    }
    /// Everything received, as one line of hex digits without IDs: a VIN can only hide between frames.
    private func text(_ url: URL) throws -> (raw: String, received: String) {
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = try raw.split(separator: "\n").map { try JSONDecoder().decode(CaptureLine.self, from: Data($0.utf8)) }
        return (raw, lines.compactMap(\.rx).joined())
    }

    func testVINIsHiddenAndPlaybackPasses() async throws {
        let vin = hexText(Array("JTJHGCEZSIMULATED".utf8))
        for (name, model) in FakeELM.Model.all {
            let setup = name == "genuine" ? ["ATAT1"] : []
            let url = try await record(model, setup: setup) { try await standardDrive($0) }
            defer { try? FileManager.default.removeItem(at: url) }
            let received = try text(url).received.filter { $0 != " " }
            // The first six characters fit the first frame (engine) and the last seven the last frame.
            XCTAssertFalse(received.contains(vin.dropFirst(6).prefix(14)), name)
            XCTAssertFalse(received.contains(vin.suffix(14)), name)
            XCTAssertFalse(received.contains(vin.prefix(6)), name)
            XCTAssert(received.contains("58585858"), name)
            let wire = try ReplayWire(url), link = DiagnosticLink(ELM327Channel([{ wire }], setup: wire.setup))
            XCTAssertEqual(wire.setup, setup)
            try await link.open(hsCAN)
            try await standardDrive(link)
            await link.close()
            let mismatch = await wire.mismatch, finished = await wire.isFinished
            XCTAssertNil(mismatch, name)
            XCTAssertTrue(finished, name)
        }
    }

    func testVINBehindTheGatewayAndAmongOthers() async throws {
        let url = try await record(.lateBLE) { link in
            _ = try await link.ask("22F190", mainBody)
            let mixed = try await link.ask("222301F190", mainBody)
            XCTAssertEqual(mixed.count, 2 + 12 + 38)
            _ = try await link.ask("222301", mainBody)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let received = try text(url).received
        for part in ["4A54", "4A48", "4743", "455A", "5349", "4D55", "4C41", "5445"] { XCTAssertFalse(received.contains(part), part) }
        XCTAssert(received.contains("622301"), "the rest is untouched")
    }

    func testVINKeptOnRequestAndCutOffMessages() async throws {
        let url = try await record(.genuine, keepVIN: true) { _ = try await $0.ask("22F190", engine) }
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssert(try text(url).received.contains("4A544A"))
        // The connection dropped after the second frame, and one frame came in two packets.
        let lines = ["7081014", "62F1904A544A\r", "70821484743455A5349\r"].map { CaptureLine(rx: $0) }
        XCTAssertEqual(hidingVIN(lines).compactMap(\.rx), ["7081014", "62F190585858\r", "70821585858" + "58585858\r"])
    }

    /// Adapter settings to try on day one must not change what is read.
    func testTuning() async throws {
        let adapter = FakeELM(.lateBLE, car: VirtualCar())
        let link = DiagnosticLink(ELM327Channel([{ adapter }], tuning: .init(readWait: .milliseconds(100), oneReply: true)))
        try await link.open(hsCAN)
        let start = ContinuousClock.now
        for _ in 0..<5 { _ = try await link.ask("221F0D", engine) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "returns after one reply")
        let vin = try await link.ask("22F190", engine)
        XCTAssertEqual(vin.count, 40)
        let wait = await adapter.commands.contains("ATST19")
        XCTAssertTrue(wait)
        await link.close()
    }
}

@MainActor
final class CableTests: XCTestCase {
    func testMissingLibrary() async throws {
        for path in ["/nowhere/libj2534.dylib", "/usr/lib/libSystem.B.dylib"] {
            let driver = J2534Driver(libraries: [path]), link = try driver.link(to: LinkPort(kind: driver.kind, id: path, name: ""))
            do { try await link.open(hsCAN); XCTFail() } catch { guard case LinkError.unsupported = error else { return XCTFail("\(error)") } }
        }
        for await ports in J2534Driver(libraries: ["/nowhere/libj2534.dylib"]).ports() { XCTAssertEqual(ports, []); break }
    }

    func testUnplugged() async throws {
        let port = FakeCANPort(car: VirtualCar()), link = DiagnosticLink(CANChannel(port, kind: J2534Driver().kind))
        try await link.open(hsCAN)
        _ = try await link.ask("3E00", engine)
        await port.unplug()
        await expect(.lost("The connection to the adapter dropped.")) { _ = try await link.ask("3E00", engine) }
    }

    /// The real OpenPort driver on its own simulated cable. Set up by scripts/check-j2534.sh; skipped without it.
    func testRealDriverOnSimulatedCable() async throws {
        guard let library = ProcessInfo.processInfo.environment["J2534_LIBRARY"] else { throw XCTSkip("scripts/check-j2534.sh runs this") }
        let driver = J2534Driver(libraries: [library]), obd = ECUAddress(request: 0x7E0, response: 0x7E8)
        for await ports in driver.ports() {
            let link = try driver.link(to: ports[0])
            for _ in 0..<2 {
                try await link.open(hsCAN)
                let name = await link.adapter
                XCTAssert(name.contains("openport-j2534"), name)
                for _ in 0..<20 { let short = try await link.ask("3E00", obd); XCTAssertEqual(short, "7E00") }
                let long = try await link.ask("22F181", obd)
                XCTAssertEqual(long, "62F18153494D3031")
                let sent = try await link.ask("2E2301" + "0102030405", obd)
                XCTAssertEqual(sent, "6E2301", "a message of two frames")
                await expect(.refused(service: 0x22, code: 0x31)) { _ = try await link.ask("22FFFF", obd) }
                await expect(.noReply) { _ = try await link.ask("2212", obd) }
                await link.close()
            }
            break
        }
    }
}
