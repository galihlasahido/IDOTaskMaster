import AppKit
import Combine
import SwiftUI

/// Shows `ConnectionWatcher.prompts` one at a time in a floating panel that
/// never takes keyboard focus from what the user is doing.
@MainActor
final class NewConnectionPanelController {
    private let watcher: ConnectionWatcher
    private var panel: NSPanel?
    private var subscription: AnyCancellable?

    init(watcher: ConnectionWatcher) {
        self.watcher = watcher
    }

    func start() {
        subscription = watcher.$prompts
            .map(\.isEmpty)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isEmpty in isEmpty ? self?.panel?.orderOut(nil) : self?.show() }
    }

    private func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 16))
        }
        panel.orderFrontRegardless()
    }

    /// Grows downwards, keeping the title bar where it is.
    private func resize(to size: CGSize) {
        guard let panel, size.height > 0 else { return }
        var frame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        guard frame.size != panel.frame.size else { return }
        frame.origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - frame.height)
        panel.setFrame(frame, display: true)
    }

    private func makePanel() -> NSPanel {
        let view = NewConnectionView { [weak self] size in
            // Not inside SwiftUI's layout pass: AppKit raises if a window
            // is resized while its constraints are being updated.
            DispatchQueue.main.async { self?.resize(to: size) }
        }
        let content = NSHostingView(rootView: view.environmentObject(watcher))
        content.sizingOptions = []
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true
        )
        panel.contentView = content
        panel.isReleasedWhenClosed = false
        panel.title = "New Connection"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }
}

private struct NewConnectionView: View {
    @EnvironmentObject private var watcher: ConnectionWatcher
    let sizeChanged: (CGSize) -> Void

    var body: some View {
        if let prompt = watcher.prompts.first {
            NewConnectionForm(prompt: prompt, waitingCount: watcher.prompts.count - 1)
                .id(prompt.id)
                .fixedSize()
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { sizeChanged(proxy.size) }
                        .onChange(of: proxy.size, perform: sizeChanged)
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

private struct NewConnectionForm: View {
    private enum Scope: Hashable {
        case hosts, range, internet
    }

    private enum Duration: Hashable {
        case always, untilQuit, fiveMinutes
    }

    @EnvironmentObject private var watcher: ConnectionWatcher
    let prompt: NewConnectionPrompt
    let waitingCount: Int
    @State private var scope = Scope.hosts
    @State private var duration = Duration.always
    @State private var isConfirmingQuit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                AppIcon(app: prompt.app).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(hosts).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                    Text(prompt.app.trustLabel).font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("Apply to", selection: $scope) {
                Text(isSingle ? "This host" : "These \(prompt.connections.count) hosts").tag(Scope.hosts)
                if isSingle { Text("This address range").tag(Scope.range) }
                Text("Any internet host").tag(Scope.internet)
            }
            .pickerStyle(.radioGroup)
            Picker("Keep for", selection: $duration) {
                Text("Always").tag(Duration.always)
                Text("Until \(prompt.app.name) quits").tag(Duration.untilQuit)
                Text("5 minutes").tag(Duration.fiveMinutes)
            }
            .pickerStyle(.radioGroup)
            Text("\(isSingle ? "This connection has" : "These connections have") already been made. Block flags later ones but doesn\u{2019}t stop them. To stop them, quit the app.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !watcher.canEditRules {
                Text("Rules can\u{2019}t be saved until the problem on the Connection Rules page is fixed.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                Menu("More") {
                    Button("Quit \(prompt.app.name)\u{2026}") { isConfirmingQuit = true }
                    Button("Stop Asking About New Hosts") { watcher.asksAboutNewHosts = false }
                }
                .fixedSize()
                if waitingCount > 0 {
                    Text(waitingCount == 1 ? "1 more app" : "\(waitingCount) more apps").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Not Now") { watcher.dismiss(prompt) }
                Button("Block") { answer(.block) }.disabled(!watcher.canEditRules)
                Button("Allow") { answer(.allow) }.disabled(!watcher.canEditRules)
            }
        }
        .padding(18)
        .frame(width: 440)
        .confirmationDialog("Quit \u{201C}\(prompt.app.name)\u{201D}?", isPresented: $isConfirmingQuit) {
            Button("Quit", role: .destructive, action: quit)
        } message: {
            Text("Unsaved changes in it may be lost.")
        }
    }

    private var isSingle: Bool { prompt.connections.count == 1 }

    private var title: String {
        isSingle ? "\(prompt.app.name) connected to a new host" : "\(prompt.app.name) connected to \(prompt.connections.count) new hosts"
    }

    private var hosts: String {
        let shown = prompt.connections.prefix(3).map { "\($0.hostname ?? $0.address), port \($0.port)" }
        let more = prompt.connections.count - shown.count
        return (shown + (more > 0 ? ["and \(more) more"] : [])).joined(separator: "\n")
    }

    /// The prompt can grow while it is on screen, after "This address range"
    /// was picked for what was then a single host.
    private var hostMatches: [ConnectionRule.Host] {
        switch scope {
        case .internet: return [.anyInternet]
        case .range where isSingle:
            return [.address(IPRange.neighbourhood(of: prompt.connections[0].address)?.text ?? prompt.connections[0].address)]
        case .hosts, .range: return prompt.connections.map { .address($0.address) }
        }
    }

    private func answer(_ action: ConnectionRuleAction) {
        let lifetime: ConnectionRule.Lifetime
        switch duration {
        case .always: lifetime = .forever
        case .untilQuit: lifetime = .whileRunning(pid: owner.pid, startedAt: owner.startedAt)
        case .fiveMinutes: lifetime = .until(Date().addingTimeInterval(300))
        }
        watcher.answer(prompt, with: hostMatches.map {
            ConnectionRule(action: action, app: .app(prompt.app), host: $0, lifetime: lifetime)
        })
    }

    /// The app itself where there is one, not the helper that connected:
    /// quitting a helper only makes the app start another.
    private var owner: AppIdentityResolver.Process {
        guard let path = prompt.app.path,
              let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.path == path }),
              let startedAt = AppIdentityResolver.startTime(of: app.processIdentifier)
        else { return prompt.process }
        return AppIdentityResolver.Process(pid: app.processIdentifier, startedAt: startedAt)
    }

    private func quit() {
        let process = owner
        // The pid may have been reused while the question was on screen.
        if AppIdentityResolver.startTime(of: process.pid) == process.startedAt {
            ProcessActions.quit(pid: process.pid)
        }
        watcher.dismiss(prompt)
    }
}

struct AppIcon: View {
    let app: AppIdentity?

    var body: some View {
        if let path = app?.path, FileManager.default.fileExists(atPath: path) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
        } else {
            Image(systemName: "app.dashed").resizable().scaledToFit().foregroundStyle(.secondary)
        }
    }
}
