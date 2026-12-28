// `GraphAccountSetupModel` (spec/04 "Sign-in and credentials"): one
// idempotency key for every attempt in a sign-in sheet session.

import Foundation
import Testing
@testable import SweetbriarBridge

private final class RecordingGraphSource: GraphAccountSetupSource, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var keys: [String] {
        lock.withLock { recorded }
    }

    func connectGraph(
        idempotencyKey: String, tenant: String?, client: String, code: Data, verifier: Data
    ) async throws -> String {
        lock.withLock { recorded.append(idempotencyKey) }
        return "graph-account-1"
    }
}

@MainActor
@Test func aSignInSheetReusesItsKeyForRetries() async throws {
    let source = RecordingGraphSource()
    let model = GraphAccountSetupModel(source: source, idempotencyKey: "sheet-key")

    let first = try await model.connect(
        tenant: nil, client: "client", code: Data("code-1".utf8), verifier: Data("verifier-1".utf8))
    let replayed = try await model.connect(
        tenant: nil, client: "client", code: Data("code-2".utf8), verifier: Data("verifier-2".utf8))

    #expect(first == "graph-account-1")
    #expect(replayed == "graph-account-1")
    #expect(source.keys == ["sheet-key", "sheet-key"])
}

@MainActor
@Test func aNewSignInSheetGetsAFreshKey() {
    let source = RecordingGraphSource()
    let first = GraphAccountSetupModel(source: source)
    let second = GraphAccountSetupModel(source: source)

    #expect(!first.idempotencyKey.isEmpty)
    #expect(first.idempotencyKey != second.idempotencyKey)
}

@MainActor
@Test func aRefusedSheetNeverStartsTheCodeExchange() async {
    let source = RecordingGraphSource()
    let model = GraphAccountSetupModel(
        source: source, idempotencyKey: "sheet-key",
        prepare: { throw CancellationError() }
    )

    await #expect(throws: CancellationError.self) {
        try await model.connect(
            tenant: nil, client: "client", code: Data("code".utf8), verifier: Data("verifier".utf8))
    }
    #expect(source.keys.isEmpty)
}
