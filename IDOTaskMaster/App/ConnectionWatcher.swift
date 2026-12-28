import AppKit
import Combine
import Foundation
import UserNotifications

/// An app that reached hosts it hadn't used before, waiting for an answer.
struct NewConnectionPrompt: Identifiable, Equatable {
    let id = UUID()
    let app: AppIdentity
    /// Every process of the app that made one of `connections`. Command
    /// line tools often run several at once.
    var processes: [AppIdentityResolver.Process]
    var connections: [ObservedConnection]
    let seenAt: Date
}

/// Records which apps connect where and checks each connection against the
/// user's rules. Off until the user turns it on: the log is sensitive, and
/// scanning every few seconds has a cost.
///
/// It only ever learns of a connection after it has opened. A Block rule
/// therefore flags; stopping a connection needs a Network Extension, which
/// this app's ad-hoc signature can't carry.
@MainActor
final class ConnectionWatcher: ObservableObject {
    private enum Keys {
        static let isRecording = "connectionWatcher.isRecording"
        static let asks = "connectionWatcher.asksAboutNewHosts"
    }

    @Published private(set) var isRecording: Bool
    @Published var asksAboutNewHosts: Bool {
        didSet {
            defaults.set(asksAboutNewHosts, forKey: Keys.asks)
            if !asksAboutNewHosts { prompts = [] }
        }
    }
    @Published private(set) var rules: [ConnectionRule] = []
    /// Set when the rule file couldn't be read. Rules can't be edited until
    /// the user starts over, so that their file is never overwritten.
    @Published private(set) var rulesError: String?
    /// The latest scan or storage failure.
    @Published private(set) var recordingError: String?
    /// Changes whenever the stored history does.
    @Published private(set) var revision = 0
    @Published private(set) var prompts: [NewConnectionPrompt] = []
    /// Bumped when the user clicks a rule notification.
    @Published private(set) var notificationClickSignal = 0

    let store: ConnectionHistoryStore
    private let ruleFile: ConnectionRuleFile
    private let defaults: UserDefaults
    private let resolver = AppIdentityResolver()
    private var task: Task<Void, Never>?
    private var tracker = ConnectionTracker()
    private var waiting: [Waiting] = []
    /// Tells lookups begun before a pause that their result is unwanted.
    private var session = 0
    private var lastNotified: [UUID: Date] = [:]
    private var lastPruned = Date.distantPast

    /// Held briefly so its host name can be looked up first.
    private struct Waiting {
        let connection: OpenedConnection
        let app: AppIdentity
        let process: AppIdentityResolver.Process?
        /// Already open when recording began, so not worth asking about.
        let wasAlreadyOpen: Bool
    }

    static let notificationCategory = "connectionRule"
    private static let nameLookupTimeout: TimeInterval = 9
    private static let notificationCooldown: TimeInterval = 15 * 60

    init(defaults: UserDefaults = .standard, directory: URL? = nil) {
        let folder = directory ?? Self.defaultDirectory()
        self.defaults = defaults
        store = ConnectionHistoryStore(url: folder.appendingPathComponent("Connections.sqlite"))
        ruleFile = ConnectionRuleFile(url: folder.appendingPathComponent("ConnectionRules.json"))
        isRecording = defaults.bool(forKey: Keys.isRecording)
        asksAboutNewHosts = defaults.bool(forKey: Keys.asks)
        do {
            rules = try ruleFile.load()
        } catch {
            rulesError = error.localizedDescription
        }
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("IDOTaskMaster", isDirectory: true)
    }

    // MARK: - Recording

    /// Resumes recording at launch if the user had it on.
    func resume() {
        if isRecording { startWatching() }
    }

    func setRecording(_ enabled: Bool) {
        guard enabled != isRecording else { return }
        isRecording = enabled
        defaults.set(enabled, forKey: Keys.isRecording)
        if enabled {
            startWatching()
        } else {
            task?.cancel()
            task = nil
            session += 1
            waiting = []
            prompts = []
            recordingError = nil
        }
    }

    func clearHistory() async {
        do {
            try await store.clear()
            recordingError = nil
        } catch {
            recordingError = error.localizedDescription
        }
        revision += 1
    }

    private func startWatching() {
        guard task == nil else { return }
        tracker = ConnectionTracker()
        task = Task { [weak self] in
            var isFirstScan = true
            for await scan in ConnectionsFeed.shared.stream() {
                guard let self, !Task.isCancelled else { return }
                switch scan {
                case .success(let catalog):
                    await self.process(catalog, isFirstScan: isFirstScan)
                    isFirstScan = false
                case .failure(let error):
                    self.recordingError = error.localizedDescription
                }
            }
        }
    }

    private func process(_ catalog: ConnectionsCatalog, isFirstScan: Bool) async {
        for connection in tracker.ingest(catalog) {
            if !connection.isLocalNetwork { await HostnameResolver.shared.resolve(connection.address) }
            identify(connection, wasAlreadyOpen: isFirstScan)
        }

        // Lookups that finish from here on add to `waiting` for the next scan.
        let identified = waiting
        waiting = []
        var ready: [(Waiting, String?)] = []
        var stillWaiting: [Waiting] = []
        for item in identified {
            let address = item.connection.address
            let isSettled = await HostnameResolver.shared.isSettled(address)
            if isSettled || item.connection.isLocalNetwork || Date().timeIntervalSince(item.connection.seenAt) > Self.nameLookupTimeout {
                ready.append((item, await HostnameResolver.shared.cachedHostname(for: address)))
            } else {
                stillWaiting.append(item)
            }
        }
        // Recording may have been turned off during the lookups above.
        guard isRecording, !Task.isCancelled else { return }
        waiting = stillWaiting + waiting
        removeExpiredRules()
        await record(ready)
        await pruneIfNeeded()
    }

    /// Doesn't hold up the scan: macOS can block the lookup of a single app
    /// until the user answers a permission request.
    private func identify(_ connection: OpenedConnection, wasAlreadyOpen: Bool) {
        Task { [session] in
            let known = await resolver.identity(of: connection.pid)
            // Without a running process there is nothing to identify it by.
            guard session == self.session, let app = known?.app ?? connection.processName.map({
                AppIdentity(key: "name:\($0)", name: $0, trust: .unverified, path: nil)
            }) else { return }
            waiting.append(Waiting(connection: connection, app: app, process: known?.process, wasAlreadyOpen: wasAlreadyOpen))
        }
    }

    private func record(_ ready: [(Waiting, String?)]) async {
        guard !ready.isEmpty else { return }
        var observed: [ObservedConnection] = []
        var winners: [ConnectionRule?] = []
        let entries = ready.map { item, hostname -> ConnectionEntry in
            let c = item.connection
            let connection = ObservedConnection(
                appKey: item.app.key, address: c.address, hostname: hostname,
                isLocalNetwork: c.isLocalNetwork, port: c.port, transport: c.transport
            )
            let winner = c.isInbound ? nil : ConnectionRuleEngine.evaluate(connection, rules: rules).winner
            observed.append(connection)
            winners.append(winner)
            return ConnectionEntry(app: item.app, connection: c, hostname: hostname, action: winner?.action, ruleID: winner?.id)
        }
        do {
            let isNewHost = try await store.record(entries)
            recordingError = nil
            revision += 1
            guard isRecording else { return }
            for (index, (item, _)) in ready.enumerated() where !item.connection.isInbound && !item.wasAlreadyOpen {
                if let winner = winners[index] {
                    notifyIfWanted(winner, app: item.app, connection: observed[index])
                } else if asksAboutNewHosts, isNewHost[index], !item.connection.isLocalNetwork,
                          !Self.isSystemService(item.app), let process = item.process {
                    ask(about: observed[index], app: item.app, process: process, seenAt: item.connection.seenAt)
                }
            }
        } catch {
            recordingError = error.localizedDescription
        }
    }

    private func pruneIfNeeded() async {
        guard Date().timeIntervalSince(lastPruned) > 3600 else { return }
        lastPruned = Date()
        await resolver.prune()
        do {
            try await store.prune()
        } catch {
            recordingError = error.localizedDescription
        }
    }

    // MARK: - Rules

    var canEditRules: Bool { rulesError == nil }

    /// Adds the rule, or replaces the one with the same id.
    func saveRule(_ rule: ConnectionRule) {
        saveRules([rule])
        if rule.notifies {
            // Asks the first time only; without it macOS drops them silently.
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        }
    }

    func deleteRule(id: UUID) {
        replaceRules(rules.filter { $0.id != id })
    }

    func setEnabled(_ enabled: Bool, ruleID: UUID) {
        guard var rule = rules.first(where: { $0.id == ruleID }) else { return }
        rule.isEnabled = enabled
        saveRule(rule)
    }

    /// Keeps the unreadable file under another name and begins a new one.
    func startOverWithRules() {
        do {
            try ruleFile.setAside()
            rulesError = nil
            rules = []
        } catch {
            rulesError = error.localizedDescription
        }
    }

    private func saveRules(_ changed: [ConnectionRule]) {
        var updated = rules
        for rule in changed {
            if let index = updated.firstIndex(where: { $0.id == rule.id }) {
                updated[index] = rule
            } else {
                updated.append(rule)
            }
        }
        replaceRules(updated)
    }

    private func replaceRules(_ updated: [ConnectionRule]) {
        guard canEditRules else { return }
        do {
            try ruleFile.save(updated)
            rules = updated
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn\u{2019}t Save Connection Rules"
            alert.runModal()
        }
    }

    private func removeExpiredRules() {
        let current = ConnectionRuleEngine.removingExpired(rules, now: Date()) { pid, startedAt in
            AppIdentityResolver.startTime(of: pid) == startedAt
        }
        if current.count != rules.count { replaceRules(current) }
    }

    // MARK: - Asking

    /// macOS's own background services reach new hosts all day and aren't
    /// something a user can judge, so they are recorded but not asked
    /// about. Command line tools such as `curl` are: anything can run them.
    private static func isSystemService(_ app: AppIdentity) -> Bool {
        guard app.trust == .apple, let path = app.path else { return false }
        guard !path.hasPrefix("/usr/bin/"), !path.hasPrefix("/bin/") else { return false }
        return !NSWorkspace.shared.runningApplications.contains {
            $0.activationPolicy == .regular && $0.bundleIdentifier.map { "apple/\($0)" } == app.key
        }
    }

    private func ask(about connection: ObservedConnection, app: AppIdentity, process: AppIdentityResolver.Process, seenAt: Date) {
        // One prompt per app: opening a web page can reach dozens of hosts.
        if let index = prompts.firstIndex(where: { $0.app.key == app.key }) {
            if !prompts[index].connections.contains(where: { $0.address == connection.address }) {
                prompts[index].connections.append(connection)
            }
            if !prompts[index].processes.contains(process) { prompts[index].processes.append(process) }
        } else {
            prompts.append(NewConnectionPrompt(app: app, processes: [process], connections: [connection], seenAt: seenAt))
        }
    }

    func dismiss(_ prompt: NewConnectionPrompt) {
        prompts.removeAll { $0.id == prompt.id }
    }

    func answer(_ prompt: NewConnectionPrompt, with rules: [ConnectionRule]) {
        saveRules(rules)
        dismiss(prompt)
    }

    // MARK: - Notifications

    private func notifyIfWanted(_ rule: ConnectionRule, app: AppIdentity, connection: ObservedConnection) {
        guard rule.notifies else { return }
        if let last = lastNotified[rule.id], Date().timeIntervalSince(last) < Self.notificationCooldown { return }
        lastNotified[rule.id] = Date()
        let content = UNMutableNotificationContent()
        content.title = rule.action == .block ? "Connection Matched a Block Rule" : "Connection Matched a Rule"
        content.body = "\(app.name) connected to \(connection.hostname ?? connection.address), port \(connection.port)."
        content.categoryIdentifier = Self.notificationCategory
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func handleNotificationClicked() {
        notificationClickSignal += 1
    }
}
