import Charts
import SwiftUI

/// Which apps connected where, over up to 30 days. Everything shown comes
/// from `ConnectionWatcher`'s store; recording is off until asked for.
struct ConnectionHistoryPage: View {
    enum Range: String, CaseIterable, Identifiable {
        case day = "24 Hours", week = "7 Days", month = "30 Days"

        var id: String { rawValue }
        var seconds: TimeInterval { self == .day ? 86_400 : self == .week ? 7 * 86_400 : 30 * 86_400 }
        var unit: Calendar.Component { self == .day ? .hour : .day }
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", new = "New Hosts", flagged = "Would Block"

        var id: String { rawValue }
    }

    @EnvironmentObject private var watcher: ConnectionWatcher
    @EnvironmentObject private var commandPalette: CommandPaletteController
    @State private var range = Range.day
    @State private var filter = Filter.all
    @State private var searchText = ""
    @State private var records: [ConnectionRecord] = []
    @State private var buckets: [ConnectionHistoryStore.Bucket] = []
    @State private var loadError: String?
    @State private var hasLoaded = false
    @State private var isStoreEmpty = true
    @State private var selection: ConnectionRecord.ID?
    @State private var sortOrder = [KeyPathComparator(\ConnectionRecord.lastSeen, order: .reverse)]
    @State private var editorTarget: ConnectionRuleEditorTarget?
    @State private var isConfirmingClear = false

    private static let detailWidth: CGFloat = 300

    var body: some View {
        Group {
            if !watcher.isRecording && isStoreEmpty && loadError == nil {
                if hasLoaded { ConnectionRecordingPrompt() } else { Color.clear }
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .pageToolbar(searchText: $searchText, searchPrompt: "Filter by App or Host")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    watcher.setRecording(!watcher.isRecording)
                } label: {
                    Label(
                        watcher.isRecording ? "Pause Recording" : "Record Connections",
                        systemImage: watcher.isRecording ? "pause.circle" : "record.circle"
                    )
                }
                .help(watcher.isRecording ? "Stop recording connections" : "Record which apps connect where")
                Button { isConfirmingClear = true } label: { Label("Clear History", systemImage: "trash") }
                    .disabled(isStoreEmpty)
                    .help("Delete all recorded connections")
            }
        }
        .task(id: LoadKey(range: range, revision: watcher.revision)) { await load() }
        .sheet(item: $editorTarget) { ConnectionRuleEditor(rule: $0.rule, isNew: true) }
        .confirmationDialog("Delete all recorded connections?", isPresented: $isConfirmingClear) {
            Button("Delete History", role: .destructive) { Task { await watcher.clearHistory() } }
        } message: {
            Text("Your rules are kept. This can\u{2019}t be undone.")
        }
    }

    private struct LoadKey: Equatable {
        let range: Range
        let revision: Int
    }

    private func load() async {
        let start = Date().addingTimeInterval(-range.seconds)
        do {
            let newRecords = try await watcher.store.records(since: start)
            let newBuckets = try await watcher.store.hourlyCounts(since: start)
            let isEmpty = try await watcher.store.isEmpty()
            guard !Task.isCancelled else { return }
            isStoreEmpty = isEmpty
            records = newRecords
            buckets = newBuckets
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        hasLoaded = true
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Range", selection: $range) { ForEach(Range.allCases) { Text($0.rawValue).tag($0) } }
                Spacer()
                Picker("Show", selection: $filter) { ForEach(Filter.allCases) { Text($0.rawValue).tag($0) } }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            Divider()
            chart
            Divider()
            HStack(spacing: 0) {
                table
                Divider()
                detail.frame(width: Self.detailWidth)
            }
            Divider()
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
    }

    private var status: String {
        if let problem = loadError ?? watcher.recordingError { return "Unavailable: \(problem)" }
        let state = watcher.isRecording ? "Recording" : "Recording is paused"
        return "\(state). Covers your own apps, checked every 3 seconds, so very short connections can be missed. Kept for 30 days on this Mac."
    }

    // MARK: - Chart

    private var chart: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(range == .day ? "Connections per Hour" : "Connections per Day").font(.callout.weight(.semibold))
            Chart(buckets, id: \.self) { bucket in
                BarMark(x: .value("Time", bucket.start, unit: range.unit), y: .value("Connections", bucket.opened - bucket.flagged))
                    .foregroundStyle(by: .value("Kind", "Connections"))
                BarMark(x: .value("Time", bucket.start, unit: range.unit), y: .value("Connections", bucket.flagged))
                    .foregroundStyle(by: .value("Kind", "Would block"))
            }
            .chartForegroundStyleScale(["Connections": Color.blue, "Would block": Color.red])
            .chartXScale(domain: chartDomain)
            .frame(height: 120)
        }
        .padding(10)
    }

    /// Runs to the end of the current hour or day, so its bar fits.
    private var chartDomain: ClosedRange<Date> {
        let now = Date()
        let end = Calendar.current.dateInterval(of: range.unit, for: now)?.end ?? now
        return end.addingTimeInterval(-range.seconds)...end
    }

    // MARK: - Table

    private var visible: [ConnectionRecord] {
        let needle = searchText.trimmingCharacters(in: .whitespaces)
        return records.filter { record in
            switch filter {
            case .all: break
            case .new: guard record.isNew else { return false }
            case .flagged: guard record.action == .block else { return false }
            }
            return needle.isEmpty || [record.app.name, record.host, record.address].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        .sorted(using: sortOrder)
    }

    private var table: some View {
        Table(visible, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("App", value: \.app.name) { record in
                HStack(spacing: 6) {
                    AppIcon(app: record.app).frame(width: 16, height: 16)
                    Text(record.app.name)
                }
            }
            .width(min: 120, ideal: 170)
            TableColumn("Host", value: \.host) { record in
                HStack(spacing: 6) {
                    Text(record.host).lineLimit(1).truncationMode(.middle).help(record.address)
                    if record.isNew { Text("New").font(.caption.weight(.semibold)).foregroundStyle(.orange) }
                }
            }
            .width(min: 160, ideal: 300)
            TableColumn("Port", value: \.port) { Text(verbatim: "\($0.port)").monospacedDigit() }.width(56)
            TableColumn("Opened", value: \.openCount) { Text("\($0.openCount)").monospacedDigit() }.width(60)
            TableColumn("Last Opened", value: \.lastSeen) { Text(ConnectionText.date($0.lastSeen)) }.width(min: 90, ideal: 130)
            TableColumn("Rule") { record in
                Text(ConnectionText.outcome(record)).foregroundStyle(ConnectionText.color(record.action))
            }
            .width(min: 80, ideal: 90)
        }
        .overlay {
            if visible.isEmpty {
                Text(records.isEmpty ? "No connections recorded in this period." : "No connections match.").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let record = records.first(where: { $0.id == selection }) {
            VStack(spacing: 0) {
                DetailPane(title: record.host, subtitle: record.app.name, systemImage: "globe", sections: [
                    DetailPaneSection(title: "App", fields: [
                        DetailPaneField(label: "Signature", value: record.app.trustLabel),
                        DetailPaneField(label: "Location", value: record.app.path ?? "", isUnavailable: record.app.path == nil),
                    ]),
                    DetailPaneSection(title: "Connection", fields: [
                        DetailPaneField(label: "IP Address", value: record.address, isMonospaced: true),
                        DetailPaneField(label: "Port", value: "\(record.port)", isMonospaced: true),
                        DetailPaneField(label: "Protocol", value: record.transport.title),
                        DetailPaneField(label: "Direction", value: record.isInbound ? "Incoming" : "Outgoing"),
                        DetailPaneField(label: "Rule", value: ConnectionText.outcome(record)),
                    ]),
                    DetailPaneSection(title: "Timeline", fields: [
                        DetailPaneField(label: "First Seen", value: ConnectionText.date(record.firstSeen)),
                        DetailPaneField(label: "Last Opened", value: ConnectionText.date(record.lastSeen)),
                        DetailPaneField(label: "Times Opened", value: "\(record.openCount)", isMonospaced: true),
                    ]),
                ])
                Divider()
                HStack {
                    Button("Create Rule\u{2026}") {
                        editorTarget = ConnectionRuleEditorTarget(rule: ConnectionRule(
                            action: .block, app: .app(record.app), host: .address(record.address), notifies: true
                        ))
                    }
                    .disabled(record.isInbound || !watcher.canEditRules)
                    .help(record.isInbound ? "Rules cover connections this Mac opens" : "Make a rule for this app and host")
                    Spacer()
                }
                .padding(10)
            }
        } else {
            DetailPane(emptyMessage: "Select a connection to view its details.")
        }
    }
}

/// Explains recording and offers to turn it on.
struct ConnectionRecordingPrompt: View {
    @EnvironmentObject private var watcher: ConnectionWatcher

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("Connection Recording Is Off").font(.title2.weight(.semibold))
            Text("Record which apps connect to which hosts, and check them against your rules. The history stays on this Mac for 30 days. Host names are looked up through your normal DNS.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("Record Connections") { watcher.setRecording(true) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum ConnectionText {
    static func outcome(_ record: ConnectionRecord) -> String {
        if record.isInbound { return "Incoming" }
        switch record.action {
        case .allow: return "Allow"
        case .block: return "Would block"
        case nil: return "No rule"
        }
    }

    static func color(_ action: ConnectionRuleAction?) -> Color {
        switch action {
        case .allow: return .accentColor
        case .block: return .red
        case nil: return .secondary
        }
    }

    static func date(_ date: Date) -> String { formatter.string(from: date) }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
}
