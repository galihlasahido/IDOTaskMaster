import Foundation
import SQLite3

/// One app talking to one remote endpoint, summed over a time range.
struct ConnectionRecord: Identifiable, Hashable, Sendable {
    let id: Int64
    let app: AppIdentity
    let address: String
    let hostname: String?
    let port: UInt16
    let transport: ConnectionProtocol
    let isInbound: Bool
    let isLocalNetwork: Bool
    let firstSeen: Date
    let lastSeen: Date
    /// Connections opened within the range asked for.
    let openCount: Int
    /// The rule outcome when it was last opened; `nil` if no rule matched.
    let action: ConnectionRuleAction?
    /// First seen in the last 24 hours, and not merely part of what was
    /// already connected when recording was turned on.
    let isNew: Bool

    var host: String { hostname ?? address }

    var observed: ObservedConnection {
        ObservedConnection(
            appKey: app.key, address: address, hostname: hostname,
            isLocalNetwork: isLocalNetwork, port: port, transport: transport
        )
    }
}

/// One opened connection with its rule outcome, ready to store.
struct ConnectionEntry: Sendable {
    let app: AppIdentity
    let connection: OpenedConnection
    let hostname: String?
    let action: ConnectionRuleAction?
    let ruleID: UUID?
}

/// The connection log, in its own SQLite file: `History.sqlite` is also
/// opened by every MCP server process, and which hosts a person talks to
/// shouldn't be exposed there as a side effect.
///
/// One row per app and remote endpoint, plus hourly counts, so the file
/// grows with the number of distinct hosts rather than with traffic.
actor ConnectionHistoryStore {
    struct Bucket: Hashable, Sendable {
        let start: Date
        let opened: Int
        let flagged: Int
    }

    struct Totals: Equatable, Sendable {
        var matched = 0
        var flagged = 0
        var unmatched = 0
        var byRule: [UUID: Int] = [:]
    }

    struct StoreError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let retention: TimeInterval = 30 * 24 * 3600
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// Connections found in the first scans after recording is turned on
    /// were probably open already.
    private static let settlingPeriod: TimeInterval = 15

    private let url: URL
    private var db: OpaquePointer?

    init(url: URL) {
        self.url = url
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Writing

    /// Stores one scan's worth of connections in a single transaction.
    /// Returns, for each entry, whether this app had never used that address.
    @discardableResult
    func record(_ entries: [ConnectionEntry]) throws -> [Bool] {
        guard !entries.isEmpty else { return [] }
        try open()
        try run("BEGIN IMMEDIATE")
        do {
            var isNewHost: [Bool] = []
            for entry in entries {
                let c = entry.connection
                let seen = c.seenAt.timeIntervalSince1970
                let known = try query(
                    "SELECT 1 FROM connections WHERE app_key = ? AND address = ? LIMIT 1", [.text(entry.app.key), .text(c.address)]
                ) { _ in true }
                isNewHost.append(known.isEmpty)
                try run("INSERT OR IGNORE INTO meta (key, value) VALUES ('since', ?)", [.real(seen)])
                try run("""
                INSERT INTO connections (app_key, app_name, app_trust, app_path, address, hostname, port, transport, inbound, lan, first_seen, last_seen, action)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (app_key, address, port, transport, inbound) DO UPDATE SET
                    app_name = excluded.app_name, app_trust = excluded.app_trust, app_path = excluded.app_path,
                    hostname = COALESCE(excluded.hostname, hostname), lan = excluded.lan,
                    last_seen = MAX(last_seen, excluded.last_seen), action = excluded.action
                """, [
                    .text(entry.app.key), .text(entry.app.name), .text(entry.app.trust.rawValue), .text(entry.app.path),
                    .text(c.address), .text(entry.hostname), .int(Int64(c.port)), .text(c.transport.rawValue),
                    .int(c.isInbound ? 1 : 0), .int(c.isLocalNetwork ? 1 : 0), .real(seen), .real(seen), .text(entry.action?.rawValue),
                ])
                let bucket = Int64(seen / 3600) * 3600
                try run("""
                INSERT INTO connection_hours (hour, connection_id, opened, flagged)
                SELECT ?, id, 1, ? FROM connections
                WHERE app_key = ? AND address = ? AND port = ? AND transport = ? AND inbound = ?
                ON CONFLICT (hour, connection_id) DO UPDATE SET opened = opened + 1, flagged = flagged + excluded.flagged
                """, [
                    .int(bucket), .int(entry.action == .block ? 1 : 0), .text(entry.app.key), .text(c.address),
                    .int(Int64(c.port)), .text(c.transport.rawValue), .int(c.isInbound ? 1 : 0),
                ])
                // Rules are about connections this Mac opens.
                guard !c.isInbound else { continue }
                try run("""
                INSERT INTO rule_hours (hour, rule_id, action, hits) VALUES (?, ?, ?, 1)
                ON CONFLICT (hour, rule_id, action) DO UPDATE SET hits = hits + 1
                """, [.int(bucket), .text(entry.ruleID?.uuidString ?? ""), .text(entry.action?.rawValue ?? "")])
            }
            try run("COMMIT")
            return isNewHost
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func prune(now: Date = Date()) throws {
        guard try openExisting() else { return }
        let cutoff = now.addingTimeInterval(-Self.retention).timeIntervalSince1970
        try run("DELETE FROM connection_hours WHERE hour < ?", [.real(cutoff)])
        try run("DELETE FROM rule_hours WHERE hour < ?", [.real(cutoff)])
        try run("DELETE FROM connections WHERE last_seen < ?", [.real(cutoff)])
    }

    func clear() throws {
        guard try openExisting() else { return }
        for table in ["connection_hours", "rule_hours", "connections", "meta"] {
            try run("DELETE FROM \(table)")
        }
        try run("VACUUM")
    }

    // MARK: - Reading

    /// Whether anything is recorded, in any period.
    func isEmpty() throws -> Bool {
        guard try openExisting() else { return true }
        return try query("SELECT 1 FROM connections LIMIT 1") { _ in true }.isEmpty
    }

    func records(since start: Date, now: Date = Date(), limit: Int = 2_000) throws -> [ConnectionRecord] {
        guard try openExisting() else { return [] }
        let since = try query("SELECT value FROM meta WHERE key = 'since'") { sqlite3_column_double($0, 0) }.first ?? 0
        let from = start.timeIntervalSince1970
        return try query("""
        SELECT c.id, app_key, app_name, app_trust, app_path, address, hostname, port, transport, inbound, lan,
               first_seen, last_seen, action,
               (SELECT COALESCE(SUM(opened), 0) FROM connection_hours h WHERE h.connection_id = c.id AND h.hour >= ?)
        FROM connections c WHERE last_seen >= ? ORDER BY last_seen DESC, c.id DESC LIMIT ?
        """, [.int(Self.hour(from)), .real(from), .int(Int64(limit))]) { row in
            let firstSeen = sqlite3_column_double(row, 11)
            return ConnectionRecord(
                id: sqlite3_column_int64(row, 0),
                app: AppIdentity(
                    key: Self.text(row, 1) ?? "", name: Self.text(row, 2) ?? "",
                    trust: Self.text(row, 3).flatMap(AppIdentity.Trust.init) ?? .unverified, path: Self.text(row, 4)
                ),
                address: Self.text(row, 5) ?? "",
                hostname: Self.text(row, 6),
                port: UInt16(clamping: sqlite3_column_int64(row, 7)),
                transport: Self.text(row, 8).flatMap(ConnectionProtocol.init) ?? .tcp,
                isInbound: sqlite3_column_int64(row, 9) != 0,
                isLocalNetwork: sqlite3_column_int64(row, 10) != 0,
                firstSeen: Date(timeIntervalSince1970: firstSeen),
                lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(row, 12)),
                openCount: Int(sqlite3_column_int64(row, 14)),
                action: Self.text(row, 13).flatMap(ConnectionRuleAction.init),
                isNew: firstSeen > now.timeIntervalSince1970 - 86_400 && firstSeen > since + Self.settlingPeriod
            )
        }
    }

    /// Hourly counts, oldest first. Hours with nothing are absent.
    func hourlyCounts(since start: Date) throws -> [Bucket] {
        guard try openExisting() else { return [] }
        return try query(
            "SELECT hour, SUM(opened), SUM(flagged) FROM connection_hours WHERE hour >= ? GROUP BY hour ORDER BY hour",
            [.int(Self.hour(start.timeIntervalSince1970))]
        ) { row in
            Bucket(
                start: Date(timeIntervalSince1970: sqlite3_column_double(row, 0)),
                opened: Int(sqlite3_column_int64(row, 1)), flagged: Int(sqlite3_column_int64(row, 2))
            )
        }
    }

    func totals(since start: Date) throws -> Totals {
        var totals = Totals()
        guard try openExisting() else { return totals }
        let rows = try query(
            "SELECT rule_id, action, SUM(hits) FROM rule_hours WHERE hour >= ? GROUP BY rule_id, action",
            [.int(Self.hour(start.timeIntervalSince1970))]
        ) { (Self.text($0, 0) ?? "", Self.text($0, 1) ?? "", Int(sqlite3_column_int64($0, 2))) }
        for (rule, action, hits) in rows {
            guard let id = UUID(uuidString: rule) else { totals.unmatched += hits; continue }
            totals.matched += hits
            totals.byRule[id, default: 0] += hits
            if action == ConnectionRuleAction.block.rawValue { totals.flagged += hits }
        }
        return totals
    }

    /// Every remote address this Mac has opened a connection to.
    func knownOutboundAddresses() throws -> Set<String> {
        guard try openExisting() else { return [] }
        return Set(try query("SELECT DISTINCT address FROM connections WHERE inbound = 0") { Self.text($0, 0) ?? "" })
    }

    // MARK: - SQLite

    private enum Value {
        case int(Int64), real(Double), text(String?)
    }

    private static func hour(_ time: TimeInterval) -> Int64 { Int64(time / 3600) * 3600 }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }

    /// `false` when nothing was ever recorded, so that looking at an empty
    /// history doesn't create a file.
    private func openExisting() throws -> Bool {
        guard db != nil || FileManager.default.fileExists(atPath: url.path) else { return false }
        try open()
        return true
    }

    /// Creates the file on the first write.
    private func open() throws {
        guard db == nil else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "The database could not be opened."
            sqlite3_close(handle)
            throw StoreError(message: message)
        }
        // Browsing history in all but name: for this user's eyes only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(handle, 3000)
        let schema = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA secure_delete = ON;
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value REAL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS connections (
            id INTEGER PRIMARY KEY,
            app_key TEXT NOT NULL, app_name TEXT NOT NULL, app_trust TEXT NOT NULL, app_path TEXT,
            address TEXT NOT NULL, hostname TEXT, port INTEGER NOT NULL, transport TEXT NOT NULL,
            inbound INTEGER NOT NULL, lan INTEGER NOT NULL,
            first_seen REAL NOT NULL, last_seen REAL NOT NULL, action TEXT,
            UNIQUE (app_key, address, port, transport, inbound)
        );
        CREATE INDEX IF NOT EXISTS connections_last_seen ON connections (last_seen);
        CREATE TABLE IF NOT EXISTS connection_hours (
            hour INTEGER NOT NULL, connection_id INTEGER NOT NULL, opened INTEGER NOT NULL, flagged INTEGER NOT NULL,
            PRIMARY KEY (hour, connection_id)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS connection_hours_connection ON connection_hours (connection_id, hour);
        CREATE TABLE IF NOT EXISTS rule_hours (
            hour INTEGER NOT NULL, rule_id TEXT NOT NULL, action TEXT NOT NULL, hits INTEGER NOT NULL,
            PRIMARY KEY (hour, rule_id, action)
        ) WITHOUT ROWID;
        """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw StoreError(message: message)
        }
        db = handle
    }

    private func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try query(sql, values) { _ in () }
    }

    private func query<T>(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StoreError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .int(let number): sqlite3_bind_int64(statement, index, number)
            case .real(let number): sqlite3_bind_double(statement, index, number)
            case .text(let string?): sqlite3_bind_text(statement, index, string, -1, Self.transient)
            case .text(nil): sqlite3_bind_null(statement, index)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(row(statement))
            case SQLITE_DONE: return rows
            default: throw StoreError(message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
