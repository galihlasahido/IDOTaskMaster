import Darwin
import Foundation
import Security

/// Works out which app a process belongs to, for connection rules and
/// history. A helper is credited to the app that contains it (Chrome's
/// network helper is "Google Chrome"), provided both carry the same team, so
/// a rule for an app also covers its helpers.
actor AppIdentityResolver {
    struct Process: Hashable, Sendable {
        let pid: pid_t
        let startedAt: Date
    }

    /// Keyed by start time as well as pid, because pids are reused.
    private var cache: [Process: AppIdentity] = [:]
    private var reading: [Process: Task<AppIdentity?, Never>] = [:]
    private let read: @Sendable (pid_t) -> AppIdentity?

    init(read: @escaping @Sendable (pid_t) -> AppIdentity? = { AppIdentityResolver.read(pid: $0) }) {
        self.read = read
    }

    /// `nil` once the process has exited. Can take as long as the user does:
    /// for an app on an external disk or in a protected folder, macOS may
    /// first ask them for permission. Other lookups don't wait for it.
    func identity(of pid: pid_t) async -> (process: Process, app: AppIdentity)? {
        guard let startedAt = Self.startTime(of: pid) else { return nil }
        let process = Process(pid: pid, startedAt: startedAt)
        if let known = cache[process] { return (process, known) }
        guard let app = await reading(process).value else { return nil }
        // A process can exec another program in the moment between fork and
        // exec, so don't settle on what a brand new one looks like.
        if Date().timeIntervalSince(startedAt) > 2 { cache[process] = app }
        return (process, app)
    }

    private func reading(_ process: Process) -> Task<AppIdentity?, Never> {
        if let current = reading[process] { return current }
        let task = Task { [read] in
            // On a thread of its own, since it can block.
            let app = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: read(process.pid)) }
            }
            reading[process] = nil
            return app
        }
        reading[process] = task
        return task
    }

    /// Forgets processes that have exited.
    func prune() {
        cache = cache.filter { Self.startTime(of: $0.key.pid) == $0.key.startedAt }
    }

    static func startTime(of pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    // MARK: - Reading

    private static func read(pid: pid_t) -> AppIdentity? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        let bundle = outermostApp(containing: path)
        let executableName = (path as NSString).lastPathComponent
        let displayName = bundle.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? executableName

        guard let code = runningCode(pid: pid),
              SecCodeCheckValidity(code, SecCSFlags(rawValue: 0), nil) == errSecSuccess,
              let signature = signature(of: code)
        else {
            return AppIdentity(key: "path:\(stablePath(bundle ?? path))", name: displayName, trust: .unverified, path: bundle ?? path)
        }

        if isApple(code) {
            // Safari and other apps using WebKit do their networking in a
            // shared system process, one per app.
            if signature.identifier == "com.apple.WebKit.Networking", let owner = responsiblePID(for: pid), owner != pid {
                return read(pid: owner)
            }
            // macOS nests unrelated tools inside its bundles, so a system
            // process is always itself.
            let name = bundle != nil && bundleIdentifier(bundle) == signature.identifier ? displayName : executableName
            return AppIdentity(key: "apple/\(signature.identifier)", name: name, trust: .apple, path: bundle ?? path)
        }
        guard let team = signature.team else {
            return AppIdentity(key: "path:\(stablePath(bundle ?? path))", name: displayName, trust: .unverified, path: bundle ?? path)
        }
        if let bundle, let outer = staticSignature(at: bundle), outer.team == team {
            return AppIdentity(key: "\(team)/\(outer.identifier)", name: displayName, trust: .developer, path: bundle)
        }
        // Some tools install as `…/versions/1.2.3`; the version is no name.
        let isVersion = executableName.first?.isNumber == true && executableName.allSatisfy { $0.isNumber || $0 == "." }
        let name = isVersion ? signature.identifier.split(separator: ".").last.map(String.init) ?? executableName : executableName
        return AppIdentity(key: "\(team)/\(signature.identifier)", name: name, trust: .developer, path: path)
    }

    /// Homebrew installs into a folder per version and links the current one
    /// from `opt`, so `…/Cellar/node/26.1/bin/node` is known as
    /// `…/opt/node/bin/node`. Otherwise every upgrade would be a new app.
    static func stablePath(_ path: String) -> String {
        var parts = path.components(separatedBy: "/")
        guard let cellar = parts.firstIndex(of: "Cellar"), parts.count > cellar + 3 else { return path }
        parts[cellar] = "opt"
        parts.remove(at: cellar + 2)
        return parts.joined(separator: "/")
    }

    private static func outermostApp(containing path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<path.index(before: range.upperBound)])
    }

    private static func bundleIdentifier(_ path: String?) -> String? {
        path.flatMap(Bundle.init(path:))?.bundleIdentifier
    }

    /// The app macOS holds accountable for a helper process, the same
    /// answer Activity Monitor and privacy prompts use. Not in the SDK, so
    /// it is looked up by name and skipped if it ever goes away.
    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        typealias Lookup = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        let owner = unsafeBitCast(symbol, to: Lookup.self)(pid)
        return owner > 0 ? owner : nil
    }

    private static func runningCode(pid: pid_t) -> SecCode? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: pid] as CFDictionary
        return SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess ? code : nil
    }

    private static func isApple(_ code: SecCode) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func signature(of code: SecCode) -> (identifier: String, team: String?)? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return signature(of: staticCode)
    }

    private static func staticSignature(at path: String) -> (identifier: String, team: String?)? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        return signature(of: code)
    }

    /// `nil` for ad-hoc signatures, whose identifier anyone can choose.
    private static func signature(of code: SecStaticCode) -> (identifier: String, team: String?)? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String
        else { return nil }
        let flags = SecCodeSignatureFlags(rawValue: (values[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0)
        guard !flags.contains(.adhoc) else { return nil }
        return (identifier, values[kSecCodeInfoTeamIdentifier as String] as? String)
    }
}
