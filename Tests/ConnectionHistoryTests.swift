import XCTest

final class ConnectionTrackerTests: XCTestCase {
    private func socket(
        _ fd: Int32, remote: String?, port: UInt16 = 443, local: UInt16 = 50_000, state: TCPState = .established, exposure: SocketExposure = .internet
    ) -> ConnectionSocket {
        ConnectionSocket(
            pid: 1, processName: "a", descriptor: fd, transport: .tcp, ipVersion: .v4, tcpState: state,
            localAddress: "192.168.1.2", localPort: local, remoteAddress: remote, remotePort: remote == nil ? nil : port,
            unixPath: nil, exposure: exposure, serviceName: nil, observedAt: Date()
        )
    }

    private func catalog(_ sockets: ConnectionSocket...) -> ConnectionsCatalog {
        ConnectionsCatalog(sockets: sockets, generatedAt: Date(), usedFallback: false, scannedProcessCount: 1)
    }

    func testCountsOpeningsNotScans() {
        var tracker = ConnectionTracker()
        let a = socket(3, remote: "198.51.100.1"), b = socket(4, remote: "198.51.100.1", local: 50_001)
        XCTAssertEqual(tracker.ingest(catalog(a)).count, 1)
        XCTAssertEqual(tracker.ingest(catalog(a)).count, 0)
        XCTAssertEqual(tracker.ingest(catalog(a, b)).count, 1)
        XCTAssertEqual(tracker.ingest(catalog(b)).count, 0)
        XCTAssertEqual(tracker.ingest(catalog(a, b)).count, 1, "reopened")
    }

    func testDirectionAndLoopback() {
        var tracker = ConnectionTracker()
        let scan = catalog(
            socket(3, remote: nil, local: 22, state: .listen),
            socket(4, remote: "198.51.100.9", port: 51_000, local: 22),
            socket(5, remote: "198.51.100.1"),
            socket(6, remote: "127.0.0.1", exposure: .loopback)
        )
        let opened = tracker.ingest(scan)
        XCTAssertEqual(opened.map(\.isInbound), [true, false])
        XCTAssertEqual(scan.outboundSockets.map(\.descriptor), [5])
    }

    func testNewOutboundHosts() {
        var known = KnownOutboundHosts()
        let a = socket(3, remote: "198.51.100.1"), b = socket(4, remote: "198.51.100.2"), c = socket(5, remote: "198.51.100.3")
        XCTAssertEqual(known.newHosts(in: catalog(a)), [], "not seeded yet")
        known.seed(with: catalog(a), remembered: ["198.51.100.3"])
        XCTAssertEqual(known.newHosts(in: catalog(a, b, c)), [b])
        XCTAssertEqual(known.newHosts(in: catalog()), [])
        XCTAssertEqual(known.newHosts(in: catalog(a, b)), [], "reconnecting is not new")
        let listener = socket(6, remote: nil, local: 22, state: .listen)
        XCTAssertEqual(known.newHosts(in: catalog(listener, socket(7, remote: "198.51.100.9", local: 22))), [], "inbound")
        known.reset()
        XCTAssertFalse(known.isSeeded)
    }
}

final class ConnectionHistoryStoreTests: XCTestCase {
    private var url: URL!
    private var store: ConnectionHistoryStore!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let app = AppIdentity(key: "TEAM/a", name: "A", trust: .developer, path: "/A.app")

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("c.sqlite")
        store = ConnectionHistoryStore(url: url)
    }

    private func entry(
        _ address: String, ago: TimeInterval = 0, inbound: Bool = false, hostname: String? = nil,
        action: ConnectionRuleAction? = nil, rule: UUID? = nil
    ) -> ConnectionEntry {
        ConnectionEntry(
            app: app,
            connection: OpenedConnection(
                pid: 1, processName: "a", address: address, port: 443, transport: .tcp,
                isInbound: inbound, isLocalNetwork: false, seenAt: now.addingTimeInterval(-ago)
            ),
            hostname: hostname, action: action, ruleID: rule
        )
    }

    func testAggregatesAndKeepsHostname() async throws {
        let first = try await store.record([entry("198.51.100.1", ago: 7200, hostname: "x.example"), entry("198.51.100.1", ago: 7200)])
        XCTAssertEqual(first, [true, false])
        try await store.record([entry("198.51.100.1", action: .block, rule: UUID())])

        let day = try await store.records(since: now.addingTimeInterval(-86_400), now: now)
        XCTAssertEqual(day.count, 1)
        XCTAssertEqual(day[0].openCount, 3)
        XCTAssertEqual(day[0].hostname, "x.example")
        XCTAssertEqual(day[0].action, .block)
        XCTAssertEqual(day[0].app, app)
        XCTAssertFalse(day[0].isNew, "already connected when recording began")

        let hours = try await store.hourlyCounts(since: now.addingTimeInterval(-86_400))
        XCTAssertEqual(hours.map(\.opened), [2, 1])
        XCTAssertEqual(hours.map(\.flagged), [0, 1])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testNewHostAndKnownAddresses() async throws {
        try await store.record([entry("198.51.100.1", ago: 3600)])
        try await store.record([entry("198.51.100.2"), entry("198.51.100.3", inbound: true)])
        let records = try await store.records(since: now.addingTimeInterval(-86_400), now: now)
        XCTAssertEqual(Set(records.filter(\.isNew).map(\.address)), ["198.51.100.2", "198.51.100.3"])
        let known = try await store.knownOutboundAddresses()
        XCTAssertEqual(known, ["198.51.100.1", "198.51.100.2"])
    }

    func testTotals() async throws {
        let allow = UUID(), block = UUID()
        try await store.record([
            entry("198.51.100.1", action: .allow, rule: allow), entry("198.51.100.2", action: .block, rule: block),
            entry("198.51.100.2", action: .block, rule: block), entry("198.51.100.3"), entry("198.51.100.4", inbound: true),
            entry("198.51.100.5", ago: 8 * 86_400, action: .allow, rule: allow),
        ])
        let totals = try await store.totals(since: now.addingTimeInterval(-7 * 86_400))
        XCTAssertEqual(totals, .init(matched: 3, flagged: 2, unmatched: 1, byRule: [allow: 1, block: 2]))
    }

    func testReadingCreatesNoFile() async throws {
        let isEmpty = try await store.isEmpty()
        XCTAssertTrue(isEmpty)
        let records = try await store.records(since: .distantPast)
        XCTAssertEqual(records, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try await store.record([entry("198.51.100.1")])
        let isStillEmpty = try await store.isEmpty()
        XCTAssertFalse(isStillEmpty)
    }

    func testPruneAndClear() async throws {
        try await store.record([entry("198.51.100.1", ago: 31 * 86_400), entry("198.51.100.2")])
        try await store.prune(now: now)
        var records = try await store.records(since: .distantPast, now: now)
        XCTAssertEqual(records.map(\.address), ["198.51.100.2"])
        try await store.clear()
        records = try await store.records(since: .distantPast, now: now)
        XCTAssertEqual(records, [])
    }
}
