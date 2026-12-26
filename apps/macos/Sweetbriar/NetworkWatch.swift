import AppKit
import Network

/// The part of a network path that decides whether connections made
/// before it can still work.
struct NetworkRoute: Equatable, Sendable {
    var reachable: Bool
    /// The interface traffic leaves by and its gateways, so another
    /// Wi-Fi network on the same interface is another route.
    var way: [String]

    init(reachable: Bool, way: [String]) {
        self.reachable = reachable
        self.way = way
    }

    init(_ path: NWPath) {
        reachable = path.status == .satisfied
        way = path.availableInterfaces.prefix(1).map(\.name)
            + path.gateways.map(\.debugDescription)
    }

    /// Whether arriving here from `previous` leaves old connections dead
    /// or gives failed ones a new chance. The first path says only how
    /// things stand.
    func reconnects(after previous: NetworkRoute?) -> Bool {
        guard reachable, let previous else { return false }
        return self != previous
    }
}

/// Tells the core when the network may answer again (spec/07
/// `retry_connections`): after a sleep, and when the route appears or
/// changes. Without it a worker sits out a backoff of up to 5 min, or an
/// IDLE on a dead socket for far longer.
@MainActor
final class NetworkWatch {
    /// A wake is followed by the route coming back; one signal covers
    /// changes this close together.
    private static let settle: Duration = .seconds(1)

    private let monitor = NWPathMonitor()
    private let retry: @MainActor () async -> Void
    private var route: NetworkRoute?
    private var settling: Task<Void, Never>?

    init(retry: @escaping @MainActor () async -> Void) {
        self.retry = retry
    }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        monitor.pathUpdateHandler = { [weak self] path in
            let route = NetworkRoute(path)
            Task { @MainActor in self?.moved(to: route) }
        }
        monitor.start(queue: DispatchQueue(label: "ch.lkmc.Sweetbriar.network"))
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        monitor.cancel()
        settling?.cancel()
    }

    /// The system reports a new path.
    func moved(to next: NetworkRoute) {
        let reconnects = next.reconnects(after: route)
        route = next
        if reconnects {
            retrySoon()
        }
    }

    @objc private func didWake() {
        retrySoon()
    }

    private func retrySoon() {
        settling?.cancel()
        settling = Task { [retry] in
            try? await Task.sleep(for: Self.settle)
            guard !Task.isCancelled else { return }
            await retry()
        }
    }
}
