import Foundation
import TechstreamLink

/// The fixed list of messages in every capture, so a recording from a real adapter can be played back later.
/// Reads only. Refusals and silence are part of it.
package func standardDrive(_ link: any Link) async throws {
    let engine = ECUAddress(request: 0x700, response: 0x708), engineOBD = ECUAddress(request: 0x7E0, response: 0x7E8)
    let mainBody = ECUAddress(request: 0x750, response: 0x758, extra: 0x40), tires = ECUAddress(request: 0x750, response: 0x758, extra: 0x2A)
    for (ecu, messages) in [(engineOBD, ["0100", "010C", "0902"]), (engine, ["3E00", "22F181", "1902FF", "221F0C", "221F05"]),
                            (mainBody, ["3E00", "1902FF", "222301"]), (tires, ["3E00", "221005"])] {
        for message in messages {
            do { _ = try await link.request(hexBytes(message)!, to: ecu, timing: LinkTiming()) }
            catch LinkError.refused, LinkError.noReply { continue }
        }
    }
}
