import Foundation
import Observation
import SweetbriarBridge

/// Settings → Sending's Signature section (spec/08 "Signatures"): the
/// identities that can send, one edit per identity and the write that
/// stores one of them. It reads and writes through `ComposeCatalogSource`
/// and `IdentitySignatureSource`, so tests substitute a fake.
@MainActor
@Observable
final class SignatureSettingsModel {
    /// The identities that can send, in catalog order.
    private(set) var identities: [ComposeIdentity] = []
    /// The address the editor shows; nil until the first list lands.
    private(set) var selectedIdentityId: String?
    private(set) var isLoading = false
    private(set) var isSaving = false
    /// A successful load confirmed the list is empty.
    private var loadSucceeded = false
    /// The last list read's failure; the last good list stays shown.
    private(set) var loadError: String?
    /// The last save's failure, shown until the next save.
    private(set) var saveError: String?
    /// The last save's short success text, shown until the next edit or save.
    private(set) var status: String?
    /// One edit per identity, keyed by the id's UTF-8 bytes and kept
    /// until the window closes: switching the address loses nothing.
    private var edits: [Data: String] = [:]

    private let source: any ComposeCatalogSource & IdentitySignatureSource

    init(source: any ComposeCatalogSource & IdentitySignatureSource) {
        self.source = source
    }

    /// The selected identity, matched by its stored bytes.
    var selected: ComposeIdentity? {
        identities.first { sameStoredID($0.identityId, selectedIdentityId) }
    }

    /// No address can send, and a load that says so: a failed read is
    /// not an empty list.
    var showsEmptyState: Bool { loadSucceeded && !isLoading && identities.isEmpty }

    /// Read the catalog. The catalog's own default is selected first,
    /// then the first identity that can send.
    @discardableResult
    func load() async -> Bool {
        isLoading = true
        defer { isLoading = false }
        do {
            let catalog = try await source.composeCatalog(preferredAccountId: nil)
            identities = catalog.identities.filter { ComposeIdentityModel.isSelectable($0) }
            loadError = nil
            loadSucceeded = true
            if selected == nil {
                let preferred = identities.first {
                    sameStoredID($0.identityId, catalog.defaultIdentityId)
                }
                selectedIdentityId = (preferred ?? identities.first)?.identityId
            }
            return true
        } catch {
            // A cancelled read (the tab went away) is no failure to show.
            if !(error is CancellationError) { loadError = error.localizedDescription }
            loadSucceeded = false
            return false
        }
    }

    func select(_ identityId: String?) {
        guard let identity = identity(identityId) else { return }
        selectedIdentityId = identity.identityId
    }

    /// The editor's text: the identity's edit, or its stored signature
    /// until the user types.
    func text(for identityId: String) -> String {
        edits[Data(identityId.utf8)] ?? identity(identityId)?.signatureSource ?? ""
    }

    func setText(_ text: String, for identityId: String) {
        edits[Data(identityId.utf8)] = text
        status = nil
    }

    /// Whether saving would change what is stored.
    func isDirty(_ identityId: String) -> Bool {
        guard let identity = identity(identityId) else { return false }
        let stored = IdentitySignatureRequest.stored(text(for: identityId))
        return !Self.same(stored, identity.signatureSource)
    }

    /// Store the identity's edit, then read the catalog again for its
    /// new revision. A failure keeps the typed text and says why. A
    /// conflict reads the catalog again, so the next Save replaces what
    /// changed meanwhile knowingly.
    func save(identityId: String) async {
        guard !isSaving else { return }
        guard let identity = identity(identityId) else {
            saveError = "That address is no longer listed."
            status = nil
            return
        }
        guard isDirty(identityId) else { return }
        let request = IdentitySignatureRequest(
            identityId: identity.identityId, expectedRevision: identity.revision,
            text: text(for: identityId))
        isSaving = true
        saveError = nil
        status = nil
        defer { isSaving = false }
        do {
            _ = try await source.setIdentitySignature(request: request)
        } catch is CancellationError {
            saveError = "The save was interrupted. Read the stored signature before saving again."
            return
        } catch {
            if let failure = error as? CoreFailure, case .conflict = failure {
                let reloaded = await load()
                saveError = reloaded
                    ? "The signature changed meanwhile. Save again to replace it."
                    : "The signature changed meanwhile, and it could not be read again: "
                        + (loadError ?? "the catalog is unavailable.")
            } else {
                saveError = error.localizedDescription
            }
            return
        }
        status = request.signature == nil ? "Signature cleared." : "Signature saved."
        if !(await load()) {
            // The command landed; only the list is stale.
            status = "Saved, but the stored signature could not be read again: "
                + (loadError ?? "the catalog is unavailable.")
        }
    }

    private func identity(_ identityId: String?) -> ComposeIdentity? {
        identities.first { sameStoredID($0.identityId, identityId) }
    }

    /// Stored text compares by its UTF-8 bytes, as the composer does.
    private static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (.some(let left), .some(let right)): return left.utf8.elementsEqual(right.utf8)
        default: return false
        }
    }
}
