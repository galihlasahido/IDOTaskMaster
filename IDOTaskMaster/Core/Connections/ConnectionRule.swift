import Foundation

/// Who opened a connection. `key` is what rules and history are stored
/// under: `apple/<identifier>`, `<team>/<identifier>`, or `path:<path>` when
/// there is no signature that would survive an update.
struct AppIdentity: Hashable, Codable, Sendable {
    enum Trust: String, Codable, Sendable {
        case apple, developer, unverified
    }

    let key: String
    let name: String
    let trust: Trust
    /// The app bundle, or the executable when there is no bundle.
    let path: String?

    var trustLabel: String {
        switch trust {
        case .apple: return "Signed by Apple"
        case .developer: return "Signed by developer \(key.split(separator: "/").first.map(String.init) ?? "")"
        case .unverified: return "No developer signature"
        }
    }
}

enum ConnectionRuleAction: String, Codable, CaseIterable, Sendable {
    case allow, block

    var title: String { self == .allow ? "Allow" : "Block" }
}

enum ConnectionProtocol: String, Codable, Sendable {
    case tcp, udp

    var title: String { rawValue.uppercased() }
}

/// One connection as the rule engine sees it.
struct ObservedConnection: Hashable, Sendable {
    let appKey: String
    let address: String
    /// Reverse DNS name, when there is one.
    var hostname: String?
    let isLocalNetwork: Bool
    let port: UInt16
    let transport: ConnectionProtocol
}

/// A user's opinion about a set of connections. The app has no way to stop a
/// connection from opening, so `block` flags it; see `ConnectionRuleEngine`.
/// Separate from `AlertRule`, which is about system thresholds.
struct ConnectionRule: Identifiable, Hashable, Codable, Sendable {
    enum App: Hashable, Codable, Sendable {
        case any
        case app(AppIdentity)

        var title: String {
            switch self {
            case .any: return "Any app"
            case .app(let app): return app.name
            }
        }
    }

    enum Host: Hashable, Codable, Sendable {
        case anyInternet
        case localNetwork
        /// An address or CIDR range, as `IPRange` accepts.
        case address(String)
        /// A name, matching itself and everything under it.
        case domain(String)

        var title: String {
            switch self {
            case .anyInternet: return "Any internet host"
            case .localNetwork: return "Local network"
            case .address(let text): return text
            case .domain(let name): return name
            }
        }
    }

    struct Ports: Hashable, Codable, Sendable {
        let lower: UInt16
        let upper: UInt16

        /// `nil` for anything but `443` or `8000-8100`.
        init?(_ text: String) {
            let parts = text.split(separator: "-", omittingEmptySubsequences: false)
                .map { UInt16($0.trimmingCharacters(in: .whitespaces)) }
            guard (1...2).contains(parts.count), let first = parts[0], let last = parts[parts.count - 1],
                  first > 0, first <= last
            else { return nil }
            lower = first
            upper = last
        }

        var title: String { lower == upper ? "\(lower)" : "\(lower)-\(upper)" }
        var width: Int { Int(upper) - Int(lower) + 1 }
    }

    enum Lifetime: Hashable, Codable, Sendable {
        case forever
        case until(Date)
        case whileRunning(pid: Int32, startedAt: Date)
    }

    var id = UUID()
    var action: ConnectionRuleAction
    var app: App
    var host: Host
    /// `nil` is any port.
    var ports: Ports?
    /// `nil` is either protocol.
    var transport: ConnectionProtocol?
    var lifetime: Lifetime = .forever
    var isEnabled = true
    var notifies = false
    var createdAt = Date()

    enum Problem: Error, Equatable {
        case invalidAddress
        case invalidDomain
        case allowByDomain

        var message: String {
            switch self {
            case .invalidAddress: return "Enter one address, or a range such as 198.51.100.0/24."
            case .invalidDomain: return "Enter a name such as example.com."
            case .allowByDomain:
                return "Allow rules can\u{2019}t use a domain. Names come from reverse DNS, which the owner of an address can set to anything."
            }
        }
    }

    var problem: Problem? {
        switch host {
        case .anyInternet, .localNetwork: return nil
        case .address(let text): return IPRange(text) == nil ? .invalidAddress : nil
        case .domain(let name):
            guard let normalized = Self.normalizedDomain(name), normalized.contains(".") else { return .invalidDomain }
            return action == .allow ? .allowByDomain : nil
        }
    }

    /// Lowercased, without a trailing dot or a leading `*.`; `nil` when what
    /// is left isn't a host name.
    static func normalizedDomain(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespaces).lowercased()
        if name.hasPrefix("*.") { name.removeFirst(2) }
        if name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let isValid = !name.isEmpty && IPAddressBytes(name) == nil && labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
        return isValid ? name : nil
    }

    func matches(_ connection: ObservedConnection) -> Bool {
        if case .app(let app) = app, app.key != connection.appKey { return false }
        if let ports, !(ports.lower...ports.upper).contains(connection.port) { return false }
        if let transport, transport != connection.transport { return false }
        switch host {
        case .anyInternet: return !connection.isLocalNetwork
        case .localNetwork: return connection.isLocalNetwork
        case .address(let text):
            guard let range = IPRange(text), let address = IPAddressBytes(connection.address) else { return false }
            return range.contains(address)
        case .domain(let name):
            guard let domain = Self.normalizedDomain(name),
                  let hostname = connection.hostname.flatMap(Self.normalizedDomain)
            else { return false }
            return hostname == domain || hostname.hasSuffix("." + domain)
        }
    }
}

/// Decides which rule applies to a connection. Pure: everything it needs is
/// passed in, so the same engine can later sit behind a real filter.
enum ConnectionRuleEngine {
    struct Evaluation: Equatable, Sendable {
        /// Every rule that matches, strongest first.
        let matches: [ConnectionRule]
        let reason: Reason

        var winner: ConnectionRule? { matches.first }
    }

    enum Reason: Equatable, Sendable {
        case noMatch, onlyMatch, host, app, ports, transport, blockBeatsAllow, older

        var text: String {
            switch self {
            case .noMatch: return "No rule matches, so it is allowed and logged."
            case .onlyMatch: return "Only one rule matches."
            case .host: return "Its host is more specific."
            case .app: return "It names the app."
            case .ports: return "Its port is more specific."
            case .transport: return "It names the protocol."
            case .blockBeatsAllow: return "The rules are equally specific, and Block beats Allow."
            case .older: return "The rules are equivalent, so the older one is used."
            }
        }
    }

    static func evaluate(_ connection: ObservedConnection, rules: [ConnectionRule]) -> Evaluation {
        let matches = rules
            .filter { $0.isEnabled && $0.matches(connection) }
            .sorted { compare($0, $1).isStronger }
        switch matches.count {
        case 0: return Evaluation(matches: [], reason: .noMatch)
        case 1: return Evaluation(matches: matches, reason: .onlyMatch)
        default: return Evaluation(matches: matches, reason: compare(matches[0], matches[1]).reason)
        }
    }

    /// Host, then app, then port, then protocol, then Block over Allow. The
    /// first difference decides. Host comes first so that a blocked address
    /// range still counts for an app that is allowed to go anywhere.
    private static func compare(_ a: ConnectionRule, _ b: ConnectionRule) -> (isStronger: Bool, reason: Reason) {
        let hostA = hostRank(a.host), hostB = hostRank(b.host)
        if hostA != hostB { return (hostA > hostB, .host) }
        let appA = a.app != .any, appB = b.app != .any
        if appA != appB { return (appA, .app) }
        let portsA = a.ports?.width ?? .max, portsB = b.ports?.width ?? .max
        if portsA != portsB { return (portsA < portsB, .ports) }
        if (a.transport == nil) != (b.transport == nil) { return (a.transport != nil, .transport) }
        if a.action != b.action { return (a.action == .block, .blockBeatsAllow) }
        if a.createdAt != b.createdAt { return (a.createdAt < b.createdAt, .older) }
        return (a.id.uuidString < b.id.uuidString, .older)
    }

    /// Any address range beats any domain, which beats the two catch-alls.
    private static func hostRank(_ host: ConnectionRule.Host) -> Int {
        switch host {
        case .anyInternet, .localNetwork: return 0
        case .domain(let name): return 1 + (ConnectionRule.normalizedDomain(name)?.split(separator: ".").count ?? 0)
        case .address(let text): return 1_000 + (IPRange(text)?.prefixLength ?? 0)
        }
    }

    /// Drops temporary rules whose time is up.
    static func removingExpired(
        _ rules: [ConnectionRule],
        now: Date,
        isRunning: (_ pid: Int32, _ startedAt: Date) -> Bool
    ) -> [ConnectionRule] {
        rules.filter { rule in
            switch rule.lifetime {
            case .forever: return true
            case .until(let date): return now < date
            case .whileRunning(let pid, let startedAt): return isRunning(pid, startedAt)
            }
        }
    }
}
