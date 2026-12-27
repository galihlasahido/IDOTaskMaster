import SwiftUI

struct ConnectionRuleEditorTarget: Identifiable {
    var id: UUID { rule.id }
    let rule: ConnectionRule
    var isNew = true
}

/// The user's connection rules, what they matched, and a way to try them.
struct ConnectionRulesPage: View {
    @EnvironmentObject private var watcher: ConnectionWatcher
    @State private var searchText = ""
    @State private var selection: ConnectionRule.ID?
    @State private var editorTarget: ConnectionRuleEditorTarget?
    @State private var totals = ConnectionHistoryStore.Totals()
    @State private var totalsError: String?

    private static let detailWidth: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            if let error = watcher.rulesError {
                unreadable(error)
            } else {
                banner
                Divider()
                tiles
                Divider()
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        table
                        Divider()
                        ConnectionRuleTester()
                    }
                    Divider()
                    detail.frame(width: Self.detailWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .pageToolbar(searchText: $searchText, searchPrompt: "Filter Rules")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    editorTarget = ConnectionRuleEditorTarget(rule: ConnectionRule(action: .block, app: .any, host: .anyInternet, notifies: true))
                } label: { Label("Add Rule\u{2026}", systemImage: "plus") }
                    .disabled(!watcher.canEditRules)
                    .help("Add a connection rule")
                Button { edit(selected) } label: { Label("Edit Rule\u{2026}", systemImage: "pencil") }
                    .disabled(selected == nil)
                    .help("Edit the selected rule")
                Button {
                    if let selection { watcher.deleteRule(id: selection) }
                    selection = nil
                } label: { Label("Delete Rule", systemImage: "trash") }
                    .disabled(selected == nil)
                    .help("Delete the selected rule")
            }
        }
        .sheet(item: $editorTarget) { ConnectionRuleEditor(rule: $0.rule, isNew: $0.isNew) }
        .task(id: watcher.revision) {
            do {
                totals = try await watcher.store.totals(since: Date().addingTimeInterval(-7 * 86_400))
                totalsError = nil
            } catch {
                totalsError = error.localizedDescription
            }
        }
    }

    private var selected: ConnectionRule? { watcher.rules.first { $0.id == selection } }

    private func edit(_ rule: ConnectionRule?) {
        if let rule { editorTarget = ConnectionRuleEditorTarget(rule: rule, isNew: false) }
    }

    private func unreadable(_ error: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 36)).foregroundStyle(.secondary)
            Text("Your Rules Couldn\u{2019}t Be Read").font(.title2.weight(.semibold))
            Text(error).foregroundStyle(.secondary)
            Text("Starting over keeps the old file in Application Support under another name.").font(.callout).foregroundStyle(.secondary)
            Button("Start Over") { watcher.startOverWithRules() }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var banner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(watcher.isRecording
                ? "Watch only. Rules flag matching connections and can notify you. They don\u{2019}t block anything."
                : "Rules are checked while connections are being recorded. Recording is off.")
            Spacer()
            if watcher.isRecording {
                Toggle("Ask about new hosts", isOn: $watcher.asksAboutNewHosts)
                    .help("Show a panel when an app connects to a host it hasn\u{2019}t used before and no rule matches. Skips macOS background services.")
            } else {
                Button("Record Connections") { watcher.setRecording(true) }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            StatTile(
                title: "Rules On", systemImage: "checkmark.shield", color: .accentColor,
                value: "\(watcher.rules.filter(\.isEnabled).count)", secondaryText: "of \(watcher.rules.count)"
            )
            countTile("Matched", "arrow.triangle.branch", .blue, totals.matched, "connections, 7 days")
            countTile("Would Block", "hand.raised", .red, totals.flagged, "connections, 7 days")
            countTile("No Rule Matched", "questionmark.circle", .gray, totals.unmatched, "connections, 7 days")
        }
        .padding(10)
    }

    private func countTile(_ title: String, _ image: String, _ color: Color, _ count: Int, _ detail: String) -> some View {
        StatTile(title: title, systemImage: image, color: color, value: "\(count)", secondaryText: detail, isUnavailable: totalsError != nil)
    }

    private var visible: [ConnectionRule] {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return watcher.rules }
        return watcher.rules.filter { rule in
            [rule.app.title, rule.host.title, rule.action.title].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    private var table: some View {
        Table(visible, selection: $selection) {
            TableColumn("On") { rule in
                Toggle("On", isOn: Binding(get: { rule.isEnabled }, set: { watcher.setEnabled($0, ruleID: rule.id) })).labelsHidden()
            }
            .width(30)
            TableColumn("Action") { Text($0.action.title).foregroundStyle(ConnectionText.color($0.action)) }.width(56)
            TableColumn("App") { Text($0.app.title) }.width(min: 100, ideal: 160)
            TableColumn("Host") { Text($0.host.title).lineLimit(1).truncationMode(.middle) }.width(min: 120, ideal: 220)
            TableColumn("Port") { Text($0.ports?.title ?? "Any").monospacedDigit() }.width(80)
            TableColumn("7 Days") { Text("\(totals.byRule[$0.id] ?? 0)").monospacedDigit() }.width(56)
        }
        .contextMenu(forSelectionType: ConnectionRule.ID.self) { ids in
            if let rule = watcher.rules.first(where: { ids.contains($0.id) }) {
                Button("Edit Rule\u{2026}") { edit(rule) }
                Button("Delete Rule", role: .destructive) { watcher.deleteRule(id: rule.id) }
            }
        } primaryAction: { ids in
            edit(watcher.rules.first { ids.contains($0.id) })
        }
        .overlay {
            if visible.isEmpty {
                Text(watcher.rules.isEmpty ? "No rules yet. Every connection is allowed." : "No rules match.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if let rule = selected {
                DetailPane(title: rule.app.title, subtitle: "\(rule.action.title) \(rule.host.title)", systemImage: "shield", sections: [
                    DetailPaneSection(title: "Rule", fields: [
                        DetailPaneField(label: "Action", value: rule.action.title),
                        DetailPaneField(label: "Host", value: rule.host.title),
                        DetailPaneField(label: "Port", value: rule.ports?.title ?? "Any"),
                        DetailPaneField(label: "Protocol", value: rule.transport?.title ?? "Any"),
                        DetailPaneField(label: "Notify", value: rule.notifies ? "On" : "Off"),
                        DetailPaneField(label: "Lasts", value: lifetime(rule)),
                    ]),
                ])
            } else {
                DetailPane(emptyMessage: "Select a rule to view its details.")
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Text("When Several Rules Match").font(.callout.weight(.semibold))
                ForEach(Array([
                    "The more specific host wins", "Then a named app over any app", "Then the narrower port, then a named protocol",
                    "If still tied, Block beats Allow",
                ].enumerated()), id: \.offset) { index, line in
                    Text("\(index + 1). \(line)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func lifetime(_ rule: ConnectionRule) -> String {
        switch rule.lifetime {
        case .forever: return "Always"
        case .until(let date): return "Until \(ConnectionText.date(date))"
        case .whileRunning: return "Until the app quits"
        }
    }
}

// MARK: - Tester

/// Runs the real engine on a connection the user describes.
private struct ConnectionRuleTester: View {
    @EnvironmentObject private var watcher: ConnectionWatcher
    @State private var appKey = ""
    @State private var address = ""
    @State private var port = "443"

    private var apps: [AppIdentity] {
        Array(Set(watcher.rules.compactMap { rule -> AppIdentity? in
            if case .app(let app) = rule.app { return app } else { return nil }
        })).sorted { $0.name < $1.name }
    }

    private var evaluation: ConnectionRuleEngine.Evaluation? {
        guard let parsed = IPAddressBytes(address.trimmingCharacters(in: .whitespaces)), let port = UInt16(port) else { return nil }
        let exposure = ConnectionsProvider.exposure(ofAddress: parsed.text)
        guard exposure != .loopback else { return nil }
        return ConnectionRuleEngine.evaluate(
            ObservedConnection(
                appKey: appKey, address: parsed.text, hostname: nil,
                isLocalNetwork: exposure == .lan, port: port, transport: .tcp
            ),
            rules: watcher.rules
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Test a Connection").font(.callout.weight(.semibold))
                Picker("App", selection: $appKey) {
                    Text("Another app").tag("")
                    ForEach(apps, id: \.key) { Text($0.name).tag($0.key) }
                }
                .frame(maxWidth: 200)
                TextField("IP address", text: $address).frame(minWidth: 120)
                TextField("Port", text: $port).frame(width: 60)
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            if let evaluation {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(evaluation.winner?.action == .block ? "Would block" : "Allow")
                        .font(.headline)
                        .foregroundStyle(ConnectionText.color(evaluation.winner?.action ?? .allow))
                    Text(evaluation.reason.text).foregroundStyle(.secondary)
                }
                ForEach(Array(evaluation.matches.prefix(4).enumerated()), id: \.element.id) { index, rule in
                    Text("\(index == 0 ? "Wins" : "Loses"): \(rule.action.title) \(rule.app.title), \(rule.host.title), port \(rule.ports?.title ?? "any")")
                        .font(.caption)
                        .foregroundStyle(index == 0 ? .primary : .secondary)
                }
            } else {
                Text(address.isEmpty ? "Enter an IP address to see which rule applies. Tests a TCP connection." : "Enter an IP address outside this Mac and a port.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
}

// MARK: - Editor

struct ConnectionRuleEditor: View {
    private enum HostKind: String, CaseIterable, Identifiable {
        case internet = "Any internet host", local = "Local network", address = "IP or range", domain = "Domain"

        var id: String { rawValue }
    }

    @EnvironmentObject private var watcher: ConnectionWatcher
    @Environment(\.dismiss) private var dismiss
    @State private var rule: ConnectionRule
    @State private var hostKind: HostKind
    @State private var address = ""
    @State private var domain = ""
    @State private var portText: String
    @State private var recent: [ConnectionRecord] = []
    private let isNew: Bool

    init(rule: ConnectionRule, isNew: Bool) {
        self.isNew = isNew
        _rule = State(initialValue: rule)
        _portText = State(initialValue: rule.ports?.title ?? "")
        switch rule.host {
        case .anyInternet: _hostKind = State(initialValue: .internet)
        case .localNetwork: _hostKind = State(initialValue: .local)
        case .address(let text): _hostKind = State(initialValue: .address); _address = State(initialValue: text)
        case .domain(let name): _hostKind = State(initialValue: .domain); _domain = State(initialValue: name)
        }
    }

    /// The rule as currently entered.
    private var draft: ConnectionRule {
        var draft = rule
        switch hostKind {
        case .internet: draft.host = .anyInternet
        case .local: draft.host = .localNetwork
        case .address: draft.host = .address(IPRange(address)?.text ?? address)
        case .domain: draft.host = .domain(ConnectionRule.normalizedDomain(domain) ?? domain)
        }
        draft.ports = ConnectionRule.Ports(portText)
        return draft
    }

    private var portIsValid: Bool { portText.trimmingCharacters(in: .whitespaces).isEmpty || draft.ports != nil }

    private var apps: [AppIdentity] {
        var known: [String: AppIdentity] = [:]
        for record in recent where !record.isInbound { known[record.app.key] = record.app }
        if case .app(let app) = rule.app { known[app.key] = app }
        return known.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var preview: [ConnectionRecord] {
        guard draft.problem == nil, portIsValid else { return [] }
        return recent.filter { !$0.isInbound && draft.matches($0.observed) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Action", selection: $rule.action) {
                    ForEach(ConnectionRuleAction.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("App", selection: $rule.app) {
                    Text("Any app").tag(ConnectionRule.App.any)
                    ForEach(apps, id: \.key) { Text($0.name).tag(ConnectionRule.App.app($0)) }
                }
                if case .app(let app) = rule.app, app.trust == .unverified {
                    caption("This app has no developer signature, so the rule follows its location and stops matching if it moves.")
                }
                Picker("Host", selection: $hostKind) { ForEach(HostKind.allCases) { Text($0.rawValue).tag($0) } }
                switch hostKind {
                case .internet, .local: EmptyView()
                case .address:
                    TextField("Address", text: $address, prompt: Text("198.51.100.0/24"))
                    if !address.isEmpty, let problem = draft.problem { caption(problem.message) }
                case .domain:
                    TextField("Domain", text: $domain, prompt: Text("example.com"))
                    if !domain.isEmpty, let problem = draft.problem {
                        caption(problem.message)
                    } else {
                        caption("Includes its subdomains. Names come from reverse DNS, which often shows a hosting company instead, so this can miss connections.")
                    }
                }
                TextField("Port", text: $portText, prompt: Text("Any"))
                if !portIsValid { caption("Enter a port such as 443, or a range such as 8000-8100.") }
                Picker("Protocol", selection: $rule.transport) {
                    Text("Any").tag(ConnectionProtocol?.none)
                    Text("TCP").tag(ConnectionProtocol?.some(.tcp))
                    Text("UDP").tag(ConnectionProtocol?.some(.udp))
                }
                Toggle("Notify me when it matches", isOn: $rule.notifies)
                Section("Recorded in the last 7 days") {
                    if preview.isEmpty {
                        Text("No recorded connection matches.").foregroundStyle(.secondary)
                    } else {
                        ForEach(preview.prefix(3)) { record in
                            LabeledContent("\(record.app.name) to \(record.host), port \(String(record.port))", value: ConnectionText.date(record.lastSeen))
                        }
                        if preview.count > 3 { Text("and \(preview.count - 3) more hosts").foregroundStyle(.secondary) }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Watch only. This rule won\u{2019}t block anything.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Rule" : "Save") {
                    watcher.saveRule(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.problem != nil || !portIsValid || !watcher.canEditRules)
            }
            .padding(14)
        }
        .frame(width: 540, height: 560)
        .task {
            // Only a preview: without history the rule can still be made.
            recent = (try? await watcher.store.records(since: Date().addingTimeInterval(-7 * 86_400))) ?? []
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
