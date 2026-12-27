// The Microsoft 365 sign-in sheet's replay key (spec/04 "Sign-in and
// credentials"). One key serves the sheet's whole life, so a retry after
// a lost reply replays the first account instead of exchanging a new code.

import Foundation
import Observation

@MainActor
@Observable
public final class GraphAccountSetupModel {
    /// The sheet session's stable idempotency key.
    public let idempotencyKey: String

    private let source: any GraphAccountSetupSource
    private let prepare: @MainActor () throws -> Void

    public init(
        source: any GraphAccountSetupSource,
        idempotencyKey: String = UUID().uuidString.lowercased(),
        prepare: @escaping @MainActor () throws -> Void = {}
    ) {
        self.source = source
        self.idempotencyKey = idempotencyKey
        self.prepare = prepare
    }

    /// Finish the sign-in. Reusing the model replays the same key.
    @discardableResult
    public func connect(
        tenant: String?, client: String, code: Data, verifier: Data
    ) async throws -> String {
        try prepare()
        return try await source.connectGraph(
            idempotencyKey: idempotencyKey, tenant: tenant, client: client,
            code: code, verifier: verifier
        )
    }
}
