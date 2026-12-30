import Foundation

/// The two things that change a car, in the only order that is safe. The app and the command-line tool share this.
/// Each message that changes something is sent once. What is unclear is settled by reading, never by sending again.

// MARK: - Settings

public struct WriteResult: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Read back and equal to what was wanted.
        case confirmed
        /// The ECU said no, and the old value is still there.
        case refused(service: UInt8, code: UInt8)
        /// No refusal, but the old value is still there.
        case notChanged
        /// It could not be read back, or holds something else (see `after`).
        case unknown
    }
    public let outcome: Outcome
    public let before: [UInt8], wanted: [UInt8]
    /// What the ECU holds now; nil when it could not be read.
    public let after: [UInt8]?
    /// False when the ECU already had the wanted value, so nothing was sent.
    public let wasSent: Bool

    public init(outcome: Outcome, before: [UInt8], wanted: [UInt8], after: [UInt8]?, wasSent: Bool) {
        self.outcome = outcome; self.before = before; self.wanted = wanted; self.after = after; self.wasSent = wasSent
    }
}

public extension Link {
    /// Changes one data record: length check, 10 03, read, 2E once, read back.
    ///
    /// An error thrown from here always means that nothing was written. Once the write is on its way there is always a result,
    /// even if the caller is cancelled. Replaces the `keepAlive` list and leaves it empty, so stop a running test first.
    /// - Parameters:
    ///   - length: `cust_item.record_len`. A record of another length is not written.
    ///   - needsSecurity: `cust_item.needs_security`. Such a setting is turned down before anything is sent.
    ///   - change: gets the current record and returns the new one, so the other settings in it stay as they are.
    func write(_ did: UInt16, length: Int, needsSecurity: Bool = false, to ecu: ECUAddress, timing: LinkTiming = LinkTiming(),
               change: @Sendable ([UInt8]) -> [UInt8]?) async throws -> WriteResult {
        guard !needsSecurity else { throw LinkError.unsupported("This setting needs security access, which is not supported. Nothing was sent.") }
        try await checkLength(3 + length, ecu)
        let id = [UInt8(did >> 8), UInt8(did & 0xFF)]
        do {
            _ = try await request([0x10, 0x03], to: ecu, timing: timing)
            await keepAlive([ecu])
            let before = try await readRecord(id, ecu, timing)
            guard before.count == length else { throw LinkError.unsupported("The record has \(before.count) bytes instead of \(length). Nothing was written.") }
            guard let wanted = change(before), wanted.count == length else { throw LinkError.unsupported("The new value does not fit this record. Nothing was written.") }
            guard wanted != before else {
                await leaveSession(ecu)
                return WriteResult(outcome: .confirmed, before: before, wanted: wanted, after: before, wasSent: false)
            }
            try Task.checkCancellation()
            // Its own task: from here on it runs to the end.
            return try await Task { try await send(id, before, wanted, ecu, timing) }.value
        } catch {
            await leaveSession(ecu)
            throw error
        }
    }

    private func send(_ id: [UInt8], _ before: [UInt8], _ wanted: [UInt8], _ ecu: ECUAddress, _ timing: LinkTiming) async throws -> WriteResult {
        var refusal: (service: UInt8, code: UInt8)?
        do { _ = try await request([0x2E] + id + wanted, to: ecu, timing: timing) }
        catch LinkError.refused(let service, let code) { refusal = (service, code) }
        // Closing in the middle counts as unclear too: the message may be out already.
        catch LinkError.noReply, LinkError.lost, LinkError.notOpen {}
        // Turned down before it was sent.
        catch { throw error }

        var after: [UInt8]?
        for attempt in 0..<5 {
            // An ECU that restarts to take over a setting is silent for a while, and some store it late.
            if attempt > 0 { try? await nap(.seconds(1)) }
            after = nil
            do { after = try await readRecord(id, ecu, timing, tries: 1) } catch LinkError.lost { break } catch LinkError.notOpen { break } catch { continue }
            if after != before || refusal != nil || attempt > 0 { break }
        }
        await leaveSession(ecu)
        let outcome: WriteResult.Outcome = switch after {
        case wanted: .confirmed
        case before: refusal.map { .refused(service: $0.service, code: $0.code) } ?? .notChanged
        default: .unknown
        }
        return WriteResult(outcome: outcome, before: before, wanted: wanted, after: after, wasSent: true)
    }

    private func readRecord(_ id: [UInt8], _ ecu: ECUAddress, _ timing: LinkTiming, tries: Int = 3) async throws -> [UInt8] {
        for _ in 1..<tries { do { return Array(try await request([0x22] + id, to: ecu, timing: timing).dropFirst(3)) } catch LinkError.noReply {} }
        return Array(try await request([0x22] + id, to: ecu, timing: timing).dropFirst(3))
    }
    private func checkLength(_ count: Int, _ ecu: ECUAddress) async throws {
        let longest = await limits.longestSend(to: ecu)
        guard count <= longest else { throw LinkError.unsupported("This adapter can send at most \(longest) bytes to this ECU. The message has \(count). Nothing was sent.") }
    }
    /// Runs even when the caller is cancelled.
    private func leaveSession(_ ecu: ECUAddress) async {
        await Task { await keepAlive([]); _ = try? await request([0x10, 0x01], to: ecu, timing: LinkTiming()) }.value
    }
}

// MARK: - Active Tests

public enum TestStart: Equatable, Sendable {
    case accepted(reply: [UInt8])
    /// No clear reply, so the test may be running. Stop it like any other.
    case unclear
}
public enum TestStop: Equatable, Sendable {
    /// The ECU confirmed the stop message.
    case confirmed
    /// It did not, but it went back to its normal session, which ends every test.
    case endedWithSession
    /// Neither was answered. The ECU ends the test by itself within about 5 s.
    case unconfirmed
}

public extension Link {
    /// Starts a test and keeps its session alive until `stopTest`, `close` or the end of the connection.
    /// A thrown error means the test is not running. Both messages come from the data (`start_hex`, `stop_hex`).
    /// - Parameter needsSecurity: `at_test.needs_security`. Such a test is turned down before anything is sent.
    func startTest(_ start: [UInt8], stop: [UInt8], needsSecurity: Bool = false, on ecu: ECUAddress) async throws -> TestStart {
        guard !needsSecurity else { throw LinkError.unsupported("This test needs security access, which is not supported. Nothing was sent.") }
        try await checkLength(max(start.count, stop.count), ecu)
        do {
            _ = try await request([0x10, 0x03], to: ecu, timing: LinkTiming())
            await keepAlive([ecu])
            // Before the start is sent: if its reply is lost, the test may be running.
            await stopOnClose(stop, to: ecu)
            return .accepted(reply: try await request(start, to: ecu, timing: LinkTiming()))
        } catch LinkError.noReply {
            return .unclear
        } catch {
            await stopOnClose(nil, to: ecu)
            await leaveSession(ecu)
            throw error
        }
    }

    /// Sends the stop once, then ends the session. Runs even when the caller is cancelled.
    @discardableResult
    func stopTest(_ stop: [UInt8], on ecu: ECUAddress) async -> TestStop {
        await Task {
            await keepAlive([])
            let stopped = (try? await request(stop, to: ecu, timing: LinkTiming())) != nil
            let ended = (try? await request([0x10, 0x01], to: ecu, timing: LinkTiming())) != nil
            await stopOnClose(nil, to: ecu)
            return stopped ? .confirmed : ended ? .endedWithSession : .unconfirmed
        }.value
    }

    /// Runs a test for a while. Cancelling only shortens it: the stop is sent all the same.
    func runTest(_ start: [UInt8], stop: [UInt8], needsSecurity: Bool = false, on ecu: ECUAddress, for time: Duration) async throws -> (start: TestStart, stop: TestStop) {
        let begun = try await startTest(start, stop: stop, needsSecurity: needsSecurity, on: ecu)
        try? await Task.sleep(for: time)
        return (begun, await stopTest(stop, on: ecu))
    }
}
