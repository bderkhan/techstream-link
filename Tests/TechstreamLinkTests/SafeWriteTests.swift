import XCTest
import LinkTestKit
import TechstreamLink

@Sendable private func toOne(_ record: [UInt8]) -> [UInt8]? { var new = record; new[3] = 1; return new }

@MainActor
final class SafeWriteTests: XCTestCase {
    private func writes(_ car: VirtualCar) async -> Int { await car.log.filter { $0.payload.first == 0x2E }.count }

    func testConfirmedAndNeighborsKept() async throws {
        try await eachLink(longOnly: true) { name, link, car in
            let result = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
            XCTAssertEqual(result, WriteResult(outcome: .confirmed, before: [0, 0, 0, 0], wanted: [0, 0, 0, 1], after: [0, 0, 0, 1], wasSent: true), name)
            let again = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
            XCTAssertEqual(again.outcome, .confirmed, name)
            XCTAssertFalse(again.wasSent, name)
            let count = await self.writes(car), session = await car.session(of: "JBUnity_P5")
            XCTAssertEqual(count, 1, name)
            XCTAssertEqual(session, 1, "\(name): session left behind")
        }
    }

    func testRefused() async throws {
        try await eachLink(longOnly: true) { name, link, car in
            let result = try await link.write(0x2301, length: 4, to: mainBody) { _ in [0xFF, 0, 0, 0] }
            XCTAssertEqual(result.outcome, .refused(service: 0x2E, code: 0x31), name)
            XCTAssertEqual(result.after, [0, 0, 0, 0], name)
            let count = await self.writes(car)
            XCTAssertEqual(count, 1, name)
        }
    }

    func testLostReplyIsSettledByReading() async throws {
        try await eachLink(longOnly: true, faults: ["JBUnity_P5": .loseWriteReply]) { name, link, car in
            let result = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
            XCTAssertEqual(result.outcome, .confirmed, name)
            let count = await self.writes(car)
            XCTAssertEqual(count, 1, "\(name): never sent again")
        }
    }

    func testRestartingECU() async throws {
        try await eachLink(longOnly: true, faults: ["JBUnity_P5": .restartAfterWrite(.milliseconds(2500))]) { name, link, car in
            let result = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
            XCTAssertEqual(result.outcome, .confirmed, name)
            let count = await self.writes(car)
            XCTAssertEqual(count, 1, name)
        }
    }

    func testNotChangedAndUnknown() async throws {
        let car = VirtualCar(faults: ["JBUnity_P5": .ignoreWrites])
        let link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        let kept = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
        XCTAssertEqual(kept.outcome, .notChanged)
        await car.setFault(.restartAfterWrite(.seconds(60)), on: "JBUnity_P5")
        let gone = try await link.write(0x2301, length: 4, to: mainBody, change: toOne)
        XCTAssertEqual(gone.outcome, .unknown)
        XCTAssertNil(gone.after)
        let count = await writes(car)
        XCTAssertEqual(count, 2, "one per call")
    }

    func testNothingSentWhenItCannotWork() async throws {
        let car = VirtualCar()
        let link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        func fails(_ body: () async throws -> WriteResult) async { do { _ = try await body(); XCTFail() } catch { guard case LinkError.unsupported = error else { return XCTFail("\(error)") } } }
        await fails { try await link.write(0x2301, length: 4, needsSecurity: true, to: mainBody, change: toOne) }
        await fails { try await link.write(0x2301, length: 5000, to: mainBody, change: toOne) }
        var sent = await car.log.count
        XCTAssertEqual(sent, 0, "not even the session")
        await fails { try await link.write(0x2301, length: 3, to: mainBody, change: toOne) }
        await fails { try await link.write(0x2301, length: 4, to: mainBody) { _ in nil } }
        sent = await writes(car)
        XCTAssertEqual(sent, 0)

        let short = VirtualCar(), cutDown = DiagnosticLink(ELM327Channel([{ FakeELM(.cutDown, car: short) }]))
        try await cutDown.open(hsCAN)
        await fails { try await cutDown.write(0x2301, length: 4, to: mainBody, change: toOne) }
        sent = await short.log.count
        XCTAssertEqual(sent, 0, "the length is checked before the session")
        await cutDown.close()
    }

    /// The write is on its way: cancelling must not lose the answer to "did it happen?".
    func testCancelledCallerStillGetsAResult() async throws {
        let car = VirtualCar(faults: ["JBUnity_P5": .slow(times: 1, each: .milliseconds(500))]), link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        let task = Task { try await link.write(0x2301, length: 4, to: mainBody, change: toOne) }
        while await writes(car) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.outcome, .confirmed)
        let session = await car.session(of: "JBUnity_P5")
        XCTAssertEqual(session, 1)
    }

    // MARK: Active Tests

    private let did = CarProfile.standard.ecus[0].tests.filter { $0.value == 1 }.keys.min()!
    private var start: [UInt8] { hexBytes("2F\(did)0301FF")! }
    private var stop: [UInt8] { hexBytes("2F\(did)00FF")! }
    private func sent(_ car: VirtualCar) async -> [[UInt8]] { await car.log.map(\.payload).filter { $0[0] == 0x2F || $0[0] == 0x10 } }

    func testCancelStopsTheTest() async throws {
        try await eachLink(longOnly: true) { [start, stop] name, link, car in
            let run = Task { try await link.runTest(start, stop: stop, on: engine, for: .seconds(60)) }
            while await !car.log.contains(where: { $0.payload == start }) { try await Task.sleep(for: .milliseconds(20)) }
            run.cancel()
            let result = try await run.value
            XCTAssertEqual(result.stop, .confirmed, name)
            let sent = await self.sent(car)
            XCTAssertEqual(sent, [[0x10, 0x03], start, stop, [0x10, 0x01]], name)
        }
    }

    func testClosingStopsTheTest() async throws {
        try await eachLink(longOnly: true) { [start, stop] name, link, car in
            let begun = try await link.startTest(start, stop: stop, on: engine)
            guard case .accepted = begun else { return XCTFail(name) }
            // A read is waiting in line; it must neither block the stop nor go out after it.
            let read = Task { try await link.ask("221F0C", engine) }
            await link.close()
            _ = try? await read.value
            let sent = await self.sent(car)
            XCTAssertEqual(sent, [[0x10, 0x03], start, stop, [0x10, 0x01]], name)
            await expect(.notOpen) { _ = try await link.ask("3E00", engine) }
        }
    }

    func testClosingDoesNotHangOnABusyLink() async throws {
        let car = VirtualCar(faults: ["A_C_P5": .slow(times: 20, each: .seconds(1))]), link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        _ = try await link.startTest(start, stop: stop, on: engine)
        let slow = Task { try await link.ask("1902FF", climate) }
        try await Task.sleep(for: .milliseconds(100))
        let from = ContinuousClock.now
        await link.close()
        XCTAssertLessThan(ContinuousClock.now - from, .seconds(5.5))
        await expect(.notOpen) { _ = try await slow.value }
    }

    func testRefusedAndUnansweredTests() async throws {
        let car = VirtualCar(), link = DiagnosticLink(VirtualChannel(car))
        try await link.open(hsCAN)
        do { _ = try await link.startTest(start, stop: stop, needsSecurity: true, on: engine); XCTFail() } catch { guard case LinkError.unsupported = error else { return XCTFail("\(error)") } }
        let log = await car.log.count
        XCTAssertEqual(log, 0, "not even the session")
        await expect(.refused(service: 0x2F, code: 0x31)) { _ = try await link.startTest([0x2F, 0xFF, 0xFF, 0x03, 1, 1], stop: [0x2F, 0xFF, 0xFF, 0x00, 1], on: engine) }
        await car.setFault(.loseWriteReply, on: "Engine_P5")
        let result = try await link.runTest(start, stop: stop, on: engine, for: .milliseconds(100))
        XCTAssertEqual(result.start, .unclear)
        XCTAssertEqual(result.stop, .endedWithSession)
        let stops = await car.log.filter { $0.payload == stop }.count
        XCTAssertEqual(stops, 1, "the stop is sent once too")
        await car.setFault(nil, on: "Engine_P5")
        let state = try await link.ask("22\(did)", engine)
        XCTAssertEqual(state, "62\(did)00")
        await link.close()
    }
}
