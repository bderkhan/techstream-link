import Foundation

/// One row of the adapter list. A new adapter is a new file in adapters/, not new code.
public struct AdapterInfo: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    /// How it connects to a Mac: "ble", "serial" or "wifi".
    public let transports: [String]
    /// Starts of the names it shows up with.
    public let shownAs: [String]
    /// Bluetooth LE service that carries the text.
    public let service: String?
    /// Extra commands after the usual setup.
    public let setup: [String]
    public let usd: Double?
    /// What others measured, in simple requests per second. Ours is `DiagnosticLink.requestsPerSecond`.
    public let reportedPerSecond: Double?
    /// True only after this project ran it on a real car.
    public let testedHere: Bool
    public let notes: [String]
    public let sources: [String]

    public static let all = try! JSONDecoder().decode([AdapterInfo].self, from: Data(Embedded.adapters.utf8))

    public static func find(name: String) -> AdapterInfo? {
        let name = name.lowercased()
        // The longest match wins, so "vLinker MC" is not taken for "vLinker".
        return all.flatMap { info in info.shownAs.map { (info, $0.lowercased()) } }
            .filter { name.hasPrefix($0.1) }.max { $0.1.count < $1.1.count }?.0
    }
    static func isKnown(services: [String]) -> Bool { all.contains { $0.service.map(services.contains) ?? false } }
}
