import Foundation

/// Reads and writes the rule list as a versioned JSON file. An unreadable
/// file is an error for the caller to show, never an empty list: treating it
/// as empty would erase the user's rules on the next save.
struct ConnectionRuleFile: Sendable {
    private struct Contents: Codable {
        var version: Int
        var rules: [ConnectionRule]
    }

    enum FileError: Error, LocalizedError, Equatable {
        case newerVersion(Int)

        var errorDescription: String? {
            "The rules were saved by a newer version of IDOTaskMaster."
        }
    }

    static let currentVersion = 1
    let url: URL

    func load() throws -> [ConnectionRule] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        struct Version: Decodable { let version: Int }
        let version = try JSONDecoder().decode(Version.self, from: data).version
        guard version <= Self.currentVersion else { throw FileError.newerVersion(version) }
        return try JSONDecoder().decode(Contents.self, from: data).rules
    }

    func save(_ rules: [ConnectionRule]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Contents(version: Self.currentVersion, rules: rules)).write(to: url, options: .atomic)
    }

    /// Moves an unreadable file aside, keeping it for recovery.
    func setAside() throws {
        let stamp = Int(Date().timeIntervalSince1970)
        try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable-\(stamp)"))
    }
}
