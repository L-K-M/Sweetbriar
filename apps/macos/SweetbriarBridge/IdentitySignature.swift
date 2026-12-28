// One identity's signature across the L1 boundary (spec/07
// "Identities", spec/08 "Signatures"): the request typed text becomes
// and the source protocol the Settings editor writes through.

import Foundation

/// One identity's signature as the core takes it (spec/07): line
/// endings already normalized, nil to clear.
public struct IdentitySignatureRequest: Sendable, Equatable {
    public let identityId: String
    public let expectedRevision: Int64
    public let signature: String?

    public init(identityId: String, expectedRevision: Int64, text: String) {
        self.identityId = identityId
        self.expectedRevision = expectedRevision
        self.signature = Self.stored(text)
    }

    /// What `text` stores: CRLF and CR become LF, because the core
    /// refuses every control character but line feed and tab; blank text
    /// clears the signature. Everything else stays literal source.
    public static func stored(_ text: String) -> String? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : normalized
    }
}

/// Writes one identity's signature (spec/07 "Identities"); `CoreBridge`
/// adopts it, tests substitute a fake.
public protocol IdentitySignatureSource: Sendable {
    func setIdentitySignature(request: IdentitySignatureRequest) async throws -> Receipt
}

extension CoreBridge: IdentitySignatureSource {}
