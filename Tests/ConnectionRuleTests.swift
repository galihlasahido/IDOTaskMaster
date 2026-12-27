import XCTest

final class IPRangeTests: XCTestCase {
    private func contains(_ range: String, _ address: String) throws -> Bool {
        try XCTUnwrap(IPRange(range)).contains(try XCTUnwrap(IPAddressBytes(address)))
    }

    func testIPv4() throws {
        XCTAssertTrue(try contains("104.16.0.0/13", "104.16.3.35"))
        XCTAssertTrue(try contains("104.16.0.0/13", "104.23.255.255"))
        XCTAssertFalse(try contains("104.16.0.0/13", "104.24.0.0"))
        XCTAssertFalse(try contains("198.51.100.7", "198.51.100.8"))
    }

    func testIPv6AndMappedIPv4() throws {
        XCTAssertTrue(try contains("2001:db8::/33", "2001:db8:7fff::1"))
        XCTAssertFalse(try contains("2001:db8::/33", "2001:db8:8000::1"))
        XCTAssertTrue(try contains("198.51.100.0/24", "::ffff:198.51.100.9"))
        XCTAssertTrue(try contains("fe80::/10", "fe80::1%en0"))
        // An IPv4 catch-all is not an IPv6 one.
        XCTAssertFalse(try contains("0.0.0.0/0", "2001:db8::1"))
    }

    func testRejectsNonsense() {
        for text in ["", "1.2.3", "1.2.3.4/33", "1.2.3.4/", "1.2.3.4/-1", "1.2.3.4/+8", "::/129", "1.2.3.4/8/8", "example.com"] {
            XCTAssertNil(IPRange(text), text)
        }
    }

    func testText() {
        XCTAssertEqual(IPRange("198.51.100.77/24")?.text, "198.51.100.0/24")
        XCTAssertEqual(IPRange("198.51.100.7")?.text, "198.51.100.7")
        XCTAssertEqual(IPRange.neighbourhood(of: "198.51.100.7")?.text, "198.51.100.0/24")
        XCTAssertEqual(IPRange.neighbourhood(of: "2001:db8:1:2:3::4")?.text, "2001:db8:1:2::/64")
    }
}

final class ConnectionRuleTests: XCTestCase {
    private func app(_ name: String) -> AppIdentity {
        AppIdentity(key: "TEAM/\(name)", name: name, trust: .developer, path: nil)
    }

    private func rule(
        _ action: ConnectionRuleAction, _ appName: String?, _ host: ConnectionRule.Host,
        port: String? = nil, transport: ConnectionProtocol? = nil, age: TimeInterval = 0
    ) -> ConnectionRule {
        ConnectionRule(
            action: action, app: appName.map { .app(app($0)) } ?? .any, host: host,
            ports: port.flatMap(ConnectionRule.Ports.init), transport: transport, createdAt: Date(timeIntervalSince1970: 1_000 - age)
        )
    }

    private func connection(
        _ appName: String, _ address: String, _ port: UInt16, host: String? = nil, lan: Bool = false, transport: ConnectionProtocol = .tcp
    ) -> ObservedConnection {
        ObservedConnection(appKey: app(appName).key, address: address, hostname: host, isLocalNetwork: lan, port: port, transport: transport)
    }

    /// The rule list and the four cases shown in the design.
    func testDesignExamples() {
        let rules = [
            rule(.allow, "node", .address("104.16.0.0/13"), port: "443"),
            rule(.block, "node", .anyInternet),
            rule(.block, nil, .address("203.0.113.0/24")),
            rule(.allow, "Safari", .anyInternet, port: "443"),
            rule(.allow, nil, .localNetwork),
        ]
        func check(_ c: ObservedConnection, _ winner: Int?, _ reason: ConnectionRuleEngine.Reason, line: UInt = #line) {
            let result = ConnectionRuleEngine.evaluate(c, rules: rules)
            XCTAssertEqual(result.winner?.id, winner.map { rules[$0].id }, line: line)
            XCTAssertEqual(result.reason, reason, line: line)
        }
        check(connection("node", "104.16.3.35", 443), 0, .host)
        check(connection("node", "198.51.100.7", 443), 1, .onlyMatch)
        check(connection("Safari", "203.0.113.9", 443), 2, .host)
        check(connection("Mail", "198.51.100.40", 993), nil, .noMatch)
        check(connection("Mail", "192.168.1.20", 445, lan: true), 4, .onlyMatch)
        check(connection("node", "192.168.1.20", 445, lan: true), 4, .onlyMatch)
    }

    func testPrecedenceStepsInOrder() {
        let c = connection("node", "198.51.100.7", 443, host: "api.example.com")
        func winner(_ strong: ConnectionRule, _ weak: ConnectionRule, _ reason: ConnectionRuleEngine.Reason, line: UInt = #line) {
            for order in [[strong, weak], [weak, strong]] {
                let result = ConnectionRuleEngine.evaluate(c, rules: order)
                XCTAssertEqual(result.winner?.id, strong.id, line: line)
                XCTAssertEqual(result.reason, reason, line: line)
            }
        }
        winner(rule(.allow, nil, .address("198.51.100.0/25")), rule(.block, "node", .address("198.51.100.0/24")), .host)
        winner(rule(.allow, nil, .address("198.51.0.0/16")), rule(.block, "node", .domain("api.example.com")), .host)
        winner(rule(.block, nil, .domain("api.example.com")), rule(.block, "node", .domain("example.com")), .host)
        winner(rule(.block, nil, .domain("example.com")), rule(.allow, "node", .anyInternet), .host)
        winner(rule(.allow, "node", .anyInternet), rule(.block, nil, .anyInternet, port: "443"), .app)
        winner(rule(.allow, nil, .anyInternet, port: "443"), rule(.block, nil, .anyInternet, port: "400-500"), .ports)
        winner(rule(.allow, nil, .anyInternet, transport: .tcp), rule(.block, nil, .anyInternet), .transport)
        winner(rule(.block, nil, .anyInternet), rule(.allow, nil, .anyInternet, age: 10), .blockBeatsAllow)
        winner(rule(.block, nil, .anyInternet, age: 10), rule(.block, nil, .anyInternet), .older)
    }

    func testDomainMatching() {
        let r = rule(.block, nil, .domain("*.Example.com"))
        XCTAssertTrue(r.matches(connection("a", "198.51.100.1", 443, host: "example.com")))
        XCTAssertTrue(r.matches(connection("a", "198.51.100.1", 443, host: "cdn.example.com.")))
        XCTAssertFalse(r.matches(connection("a", "198.51.100.1", 443, host: "notexample.com")))
        XCTAssertFalse(r.matches(connection("a", "198.51.100.1", 443)))
    }

    func testProblems() {
        XCTAssertNil(rule(.block, nil, .domain("example.com")).problem)
        XCTAssertEqual(rule(.allow, nil, .domain("example.com")).problem, .allowByDomain)
        XCTAssertEqual(rule(.block, nil, .domain("com")).problem, .invalidDomain)
        XCTAssertEqual(rule(.block, nil, .domain("1.2.3.4")).problem, .invalidDomain)
        XCTAssertEqual(rule(.block, nil, .address("example.com")).problem, .invalidAddress)
        XCTAssertNil(ConnectionRule.Ports("0"))
        XCTAssertNil(ConnectionRule.Ports("500-400"))
        XCTAssertNil(ConnectionRule.Ports("70000"))
        XCTAssertEqual(ConnectionRule.Ports("8000 - 8100")?.title, "8000-8100")
    }

    func testDisabledAndExpired() {
        var off = rule(.block, nil, .anyInternet)
        off.isEnabled = false
        XCTAssertNil(ConnectionRuleEngine.evaluate(connection("a", "198.51.100.1", 443), rules: [off]).winner)

        let now = Date()
        var timed = rule(.block, nil, .anyInternet), running = timed, forever = timed
        timed.lifetime = .until(now)
        running.lifetime = .whileRunning(pid: 7, startedAt: now)
        forever.lifetime = .forever
        let all = [timed, running, forever]
        XCTAssertEqual(ConnectionRuleEngine.removingExpired(all, now: now.addingTimeInterval(-1)) { _, _ in true }, all)
        XCTAssertEqual(ConnectionRuleEngine.removingExpired(all, now: now) { _, _ in false }, [forever])
    }

    func testRuleFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = ConnectionRuleFile(url: directory.appendingPathComponent("rules.json"))
        XCTAssertEqual(try file.load(), [])
        var temporary = rule(.block, nil, .domain("example.com"))
        temporary.lifetime = .whileRunning(pid: 7, startedAt: Date(timeIntervalSince1970: 5))
        let rules = [rule(.allow, "node", .address("2001:db8::/32"), port: "1-9", transport: .udp), temporary]
        try file.save(rules)
        XCTAssertEqual(try file.load(), rules)

        try Data(#"{"version": 2, "rules": "different"}"#.utf8).write(to: file.url)
        XCTAssertThrowsError(try file.load()) { XCTAssertEqual($0 as? ConnectionRuleFile.FileError, .newerVersion(2)) }
        try Data("not json".utf8).write(to: file.url)
        XCTAssertThrowsError(try file.load())
        try file.setAside()
        XCTAssertEqual(try file.load(), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }
}
