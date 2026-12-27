import Foundation

/// The one socket scan behind everything that watches connections over
/// time (Network Monitor, connection history, connection alerts). A scan
/// walks every process's file descriptors, so these share a loop instead of
/// each running their own, the way pages share `Sampler.shared`. It runs
/// only while someone is subscribed.
actor ConnectionsFeed {
    static let shared = ConnectionsFeed()
    static let interval: TimeInterval = 3

    typealias Scan = Result<ConnectionsCatalog, Error>

    private let provider = ConnectionsProvider()
    private var subscribers: [UUID: AsyncStream<Scan>.Continuation] = [:]
    private var loop: Task<Void, Never>?
    private var latest: ConnectionsCatalog?

    nonisolated func stream() -> AsyncStream<Scan> {
        let id = UUID()
        // A slow subscriber should skip to the newest scan, not fall behind.
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
            Task { await self.add(id, continuation) }
        }
    }

    /// The loop's last scan if it is recent enough, else a scan of its own.
    func catalog(maxAge: TimeInterval) async throws -> ConnectionsCatalog {
        if let latest, Date().timeIntervalSince(latest.generatedAt) <= maxAge { return latest }
        let catalog = try await provider.sample()
        latest = catalog
        return catalog
    }

    private func add(_ id: UUID, _ continuation: AsyncStream<Scan>.Continuation) {
        subscribers[id] = continuation
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scan()
                try? await Task.sleep(nanoseconds: UInt64(Self.interval * 1_000_000_000))
            }
        }
    }

    private func remove(_ id: UUID) {
        subscribers[id] = nil
        guard subscribers.isEmpty else { return }
        loop?.cancel()
        loop = nil
    }

    private func scan() async {
        let result: Scan
        do {
            let catalog = try await provider.sample()
            latest = catalog
            result = .success(catalog)
        } catch {
            result = .failure(error)
        }
        for subscriber in subscribers.values { subscriber.yield(result) }
    }
}
