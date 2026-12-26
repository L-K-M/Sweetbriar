import Testing
@testable import Sweetbriar

/// When the shell asks the core to reconnect (spec/07
/// `retry_connections`).
@MainActor
@Suite("Network watch")
struct NetworkWatchTests {
    private static let home = NetworkRoute(reachable: true, way: ["en0", "192.0.2.1:0"])
    private static let office = NetworkRoute(reachable: true, way: ["en0", "198.51.100.1:0"])
    private static let offline = NetworkRoute(reachable: false, way: [])

    @Test func onlyAnAppearingOrChangedRouteReconnects() {
        #expect(!Self.home.reconnects(after: nil))
        #expect(!Self.home.reconnects(after: Self.home))
        #expect(!Self.offline.reconnects(after: Self.home))
        #expect(Self.home.reconnects(after: Self.offline))
        #expect(Self.office.reconnects(after: Self.home))
    }

    @Test(.timeLimit(.minutes(1)))
    func changesCloseTogetherAskOnce() async throws {
        var asked = 0
        let watch = NetworkWatch { asked += 1 }
        watch.moved(to: Self.home)
        watch.moved(to: Self.offline)
        watch.moved(to: Self.home)
        watch.moved(to: Self.office)
        #expect(asked == 0, "it waits for the route to settle")
        while asked == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(asked == 1)
        watch.stop()
    }
}
