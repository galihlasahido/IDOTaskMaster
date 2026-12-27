import Foundation

/// A connection that appeared since the previous scan.
struct OpenedConnection: Hashable, Sendable {
    let pid: Int32
    let processName: String?
    let address: String
    let port: UInt16
    let transport: ConnectionProtocol
    let isInbound: Bool
    let isLocalNetwork: Bool
    let seenAt: Date
}

/// Turns repeated socket scans into "this connection opened" events. A
/// socket that stays open counts once however often it is scanned, so
/// totals don't depend on the scan rate.
struct ConnectionTracker {
    private struct Key: Hashable {
        let pid: Int32
        let descriptor: Int32
        let transport: SocketTransport
        let localPort: UInt16?
        let address: String
        let port: UInt16
    }

    private var open: Set<Key> = []

    mutating func ingest(_ catalog: ConnectionsCatalog) -> [OpenedConnection] {
        let listening = catalog.listeningTCPPorts
        var current: Set<Key> = []
        var opened: [OpenedConnection] = []
        for socket in catalog.sockets {
            guard let address = socket.remoteAddress, let port = socket.remotePort,
                  let exposure = socket.exposure, exposure != .loopback,
                  let transport = socket.connectionProtocol
            else { continue }
            let key = Key(
                pid: socket.pid, descriptor: socket.descriptor, transport: socket.transport,
                localPort: socket.localPort, address: address, port: port
            )
            guard current.insert(key).inserted, !open.contains(key) else { continue }
            opened.append(OpenedConnection(
                pid: socket.pid,
                processName: socket.processName,
                address: address,
                port: port,
                transport: transport,
                isInbound: socket.isInbound(listeningTCPPorts: listening),
                isLocalNetwork: exposure == .lan,
                seenAt: catalog.generatedAt
            ))
        }
        open = current
        return opened
    }
}

extension ConnectionsCatalog {
    var listeningTCPPorts: Set<UInt16> {
        Set(sockets.lazy.filter { $0.transport == .tcp && $0.isListening }.compactMap(\.localPort))
    }

    /// Connections this Mac opened to another machine.
    var outboundSockets: [ConnectionSocket] {
        let listening = listeningTCPPorts
        return sockets.filter {
            $0.remoteAddress != nil && $0.exposure != .loopback && !$0.isInbound(listeningTCPPorts: listening)
        }
    }
}

extension ConnectionSocket {
    var connectionProtocol: ConnectionProtocol? {
        switch transport {
        case .tcp: return .tcp
        case .udp: return .udp
        case .unixDomain: return nil
        }
    }

    /// The kernel doesn't say who opened a TCP connection, but one whose
    /// local port is also being listened on was accepted, not opened.
    func isInbound(listeningTCPPorts: Set<UInt16>) -> Bool {
        guard transport == .tcp, let localPort else { return false }
        return listeningTCPPorts.contains(localPort)
    }
}

/// The remote addresses this Mac is known to have connected out to, for the
/// New Outbound Host alert.
struct KnownOutboundHosts {
    private var addresses: Set<String>?

    var isSeeded: Bool { addresses != nil }

    /// Takes what is already connected, and `remembered`, as known.
    mutating func seed(with catalog: ConnectionsCatalog, remembered: Set<String>) {
        addresses = remembered.union(catalog.outboundSockets.compactMap(\.remoteAddress))
    }

    /// Forgets everything, so the next scan seeds again.
    mutating func reset() {
        addresses = nil
    }

    /// One socket per address not seen before, sorted by address. Each is
    /// reported once: a host stays known after its connections close.
    mutating func newHosts(in catalog: ConnectionsCatalog) -> [ConnectionSocket] {
        guard var known = addresses else { return [] }
        let new = catalog.outboundSockets
            .filter { socket in socket.remoteAddress.map { known.insert($0).inserted } ?? false }
            .sorted { ($0.remoteAddress ?? "") < ($1.remoteAddress ?? "") }
        addresses = known
        return new
    }
}
