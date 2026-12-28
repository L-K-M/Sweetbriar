import Foundation
import Observation

/// Reader queries only; the app never opens the store or acquisition itself.
public protocol ReaderSource: Sendable {
    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64
    func getMessage(messageId: Int64) async throws -> ReaderMessage
    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease
    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease
    func releaseLease(_ leaseID: String)
    /// The local metadata commands (spec/07 Messages). A source that
    /// cannot perform them throws; `CoreBridge` implements them.
    func addTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt
    func removeTag(idempotencyKey: String, selection: MessageSelection, tag: String) async throws -> Receipt
    func setNote(idempotencyKey: String, messageId: Int64, text: String) async throws -> Receipt
    /// The semantic reading document, or nil for sender layout (spec/08
    /// "Reading view"). Sources without one answer nil.
    func readingDocument(messageId: Int64) async throws -> ReadingDocument?
}

extension ReaderSource {
    public func addTag(
        idempotencyKey: String, selection: MessageSelection, tag: String
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "This source cannot apply tags.")
    }

    public func removeTag(
        idempotencyKey: String, selection: MessageSelection, tag: String
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "This source cannot remove tags.")
    }

    public func setNote(
        idempotencyKey: String, messageId: Int64, text: String
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "This source cannot save notes.")
    }

    public func readingDocument(messageId: Int64) async throws -> ReadingDocument? { nil }
}

extension CoreBridge: ReaderSource {}

@MainActor
@Observable
public final class ReaderModel {
    public enum State {
        case empty
        case loading
        case plainText(message: ReaderMessage, text: String)
        case source(message: ReaderMessage, text: String)
        case html(message: ReaderMessage, rendition: HTMLRendition)
        case unavailable(CoreFailure)
        case failed(any Error)
    }

    public private(set) var state: State = .empty
    public private(set) var navigationTicket: UInt64 = 0
    public private(set) var occurrenceID: Int64?
    public private(set) var isShowingSource = false
    public var currentLease: BodyLease? { leaseOwner?.lease }
    public private(set) var manifest: RenditionManifest?
    /// The shown message's semantic document, nil when the core reports an
    /// unsupported structure. Kept beside the body rendition so switching to
    /// the Reading view fetches nothing (spec/08).
    public private(set) var readingDocument: ReadingDocument?
    /// The message `readingDocument` was read for.
    private var documentMessageID: Int64?
    /// Whether the Reading view replaces the body rendition for the shown
    /// message.
    public private(set) var showsReadingView = false
    private var leaseOwner: ReaderLeaseOwner?
    private let preparation: ReaderPreparation

    private let source: any ReaderSource
    private let preferred: BodyKind
    private var closed = false
    private var htmlAvailable = true
    /// The pane's choice for this message, kept across source toggles.
    private var readingViewOverride: Bool?
    /// The per-sender memory's preference, injected by the pane.
    public var prefersReadingView: @MainActor (String?) -> Bool = { _ in false }

    public init(source: any ReaderSource, preferred: BodyKind = .plainText) {
        self.source = source
        self.preferred = preferred
        preparation = ReaderPreparation(source: source)
    }

    /// Even selecting the same occurrence takes a new ticket. Callers may
    /// overlap these operations; cancellation is not the freshness check.
    /// Returns whether the completed load still owns the presentation.
    @discardableResult
    public func show(occurrenceID: Int64) async -> Bool {
        guard !closed else { return false }
        manifest = nil
        readingDocument = nil
        documentMessageID = nil
        readingViewOverride = nil
        showsReadingView = false
        self.occurrenceID = occurrenceID
        isShowingSource = false
        return await load(occurrenceID: occurrenceID)
    }

    /// Open the body of the message the user is likely to select next, so
    /// its selection shows it at once (spec/08 "Preparing the next
    /// message"). Nil drops what was prepared.
    public func prepare(occurrenceID: Int64?) {
        guard !closed, let occurrenceID, occurrenceID != self.occurrenceID else {
            preparation.drop()
            return
        }
        preparation.prepare(occurrenceID, kind: renditionKind)
    }

    /// One action switches between the rendition and raw acquisition.
    @discardableResult
    public func showSource(_ enabled: Bool) async -> Bool {
        guard !closed else { return false }
        isShowingSource = enabled
        guard let occurrenceID else {
            invalidate()
            return false
        }
        return await load(occurrenceID: occurrenceID)
    }

    /// The pane calls this if the process-wide rule list cannot be compiled.
    /// Stale pane completions must never replace a newer selection.
    @discardableResult
    public func ruleListUnavailable(ticket: UInt64) async -> Bool {
        guard !closed, ticket == navigationTicket else { return false }
        htmlAvailable = false
        guard !isShowingSource, let occurrenceID else { return false }
        return await load(occurrenceID: occurrenceID)
    }

    public func clear() {
        invalidate()
        manifest = nil
        readingDocument = nil
        documentMessageID = nil
        readingViewOverride = nil
        showsReadingView = false
        occurrenceID = nil
        isShowingSource = false
        state = .empty
    }

    /// Call when the pane closes, including while a request is outstanding.
    /// Deinitialization also releases a displayed lease.
    public func close() {
        closed = true
        preparation.drop()
        clear()
    }

    /// The core keeps a handed-out, quarantined file until shutdown: an
    /// external app may still be opening it after this pane changes or closes.
    public func openAttachment(partID: String) async throws -> URL? {
        guard !closed, let message = currentMessage,
              manifest?.attachments.contains(where: { $0.partID == partID }) == true else { return nil }
        let ticket = navigationTicket
        let lease = try await source.openAttachment(messageID: message.messageId, partID: partID)
        guard !closed, ticket == navigationTicket else {
            source.releaseLease(lease.leaseId)
            return nil
        }
        return URL(fileURLWithPath: lease.filePath)
    }

    /// Copy an attachment to `destination`, which the user chose and may
    /// replace. The copy keeps the lease file's quarantine mark, so
    /// Gatekeeper checks it as it would a download. It finishes after the
    /// user moved on to another message: they asked for the file.
    public func saveAttachment(partID: String, to destination: URL) async throws {
        guard !closed, let message = currentMessage,
              manifest?.attachments.contains(where: { $0.partID == partID }) == true else {
            throw CoreFailure.unavailable(reason: "The message of this attachment is no longer shown.")
        }
        let source = source
        let lease = try await source.openAttachment(messageID: message.messageId, partID: partID)
        defer { source.releaseLease(lease.leaseId) }
        let file = URL(fileURLWithPath: lease.filePath)
        try await Task.detached { try Self.copy(file, to: destination) }.value
    }

    /// A whole file or none: the copy is made beside `destination` and
    /// then takes its place, so a full disk never leaves half of one or
    /// harms the file being replaced.
    nonisolated static func copy(_ file: URL, to destination: URL) throws {
        let files = FileManager.default
        let directory = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination,
            create: true)
        defer { try? files.removeItem(at: directory) }
        let copy = directory.appendingPathComponent(destination.lastPathComponent)
        try files.copyItem(at: file, to: copy)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: copy, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: copy, to: destination)
        }
    }

    /// The pane's switch for the shown message. Both renditions are
    /// already held, so switching fetches nothing; the choice lasts until
    /// another message is shown.
    public func setReadingView(_ enabled: Bool) {
        guard readingDocument != nil else { return }
        readingViewOverride = enabled
        showsReadingView = enabled
    }

    /// The message's sender address, lowercased by the memory's canonical
    /// form when recorded (spec/08).
    public static func senderAddress(_ message: ReaderMessage?) -> String? {
        message?.headers.from.first?.address
    }

    public var currentMessage: ReaderMessage? {
        switch state {
        case .plainText(let message, _), .source(let message, _), .html(let message, _): message
        default: nil
        }
    }

    /// Apply or remove `name` on the occurrence the user acted on
    /// (spec/07 Messages), then re-read its metadata if it is still
    /// shown. The caller names the target: another selection may be
    /// current by the time the write runs.
    public func setTag(
        _ name: String, applied: Bool, occurrenceID: Int64, messageID: Int64
    ) async throws {
        guard !closed else { return }
        let key = UUID().uuidString
        let selection = MessageSelection.occurrenceIds([occurrenceID])
        if applied {
            let receipt = try await source.addTag(
                idempotencyKey: key, selection: selection, tag: name)
            if let message = currentMessage, message.messageId == messageID,
                !message.tags.contains(where: { $0.name == name }),
                let tagId = Self.tagId(from: receipt.resultJson)
            {
                var updated = message
                updated.tags.append(ReaderTag(tagId: tagId, name: name, colorSrgb: nil))
                replaceCurrentMessage(messageID, updated)
            }
        } else {
            _ = try await source.removeTag(idempotencyKey: key, selection: selection, tag: name)
            if let message = currentMessage, message.messageId == messageID {
                var updated = message
                updated.tags.removeAll { $0.name == name }
                replaceCurrentMessage(messageID, updated)
            }
        }
        await refreshMessage(messageID)
    }

    /// The write that saves a note as the reader closes. It holds the
    /// source rather than this model: the close commits a note still
    /// being edited and then closes the model at once, before the
    /// commit's task runs, and `setNote` would then skip the write
    /// without a word. There is nothing left to refresh after a close.
    public func closingNoteWrite(
        _ text: String, messageID: Int64
    ) -> @Sendable () async throws -> Void {
        let source = self.source
        let key = UUID().uuidString
        return { _ = try await source.setNote(idempotencyKey: key, messageId: messageID, text: text) }
    }

    /// Save the note of the message it was edited on; empty text
    /// removes it (spec/07).
    public func setNote(_ text: String, messageID: Int64) async throws {
        guard !closed else { return }
        _ = try await source.setNote(
            idempotencyKey: UUID().uuidString, messageId: messageID, text: text
        )
        if let message = currentMessage, message.messageId == messageID {
            var updated = message
            updated.note = text.isEmpty ? nil : text
            replaceCurrentMessage(messageID, updated)
        }
        await refreshMessage(messageID)
    }

    /// Re-read the message's metadata after a write, if it is still the
    /// shown one. A read failure keeps the committed optimistic metadata:
    /// the write already succeeded and must not be reported as lost.
    private func refreshMessage(_ messageID: Int64) async {
        guard currentMessage?.messageId == messageID else { return }
        guard let fresh = try? await source.getMessage(messageId: messageID) else { return }
        replaceCurrentMessage(messageID, fresh)
    }

    private func replaceCurrentMessage(_ messageID: Int64, _ fresh: ReaderMessage) {
        guard currentMessage?.messageId == messageID else { return }
        switch state {
        case .plainText(_, let text):
            state = .plainText(message: fresh, text: text)
        case .source(_, let text):
            state = .source(message: fresh, text: text)
        case .html(_, let rendition):
            state = .html(message: fresh, rendition: rendition)
        default:
            break
        }
    }

    private static func tagId(from resultJson: String) -> String? {
        guard let data = resultJson.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["tag_id"] as? String
    }

    private func invalidate() {
        navigationTicket += 1
        leaseOwner = nil
    }

    /// The rendition a selection asks for.
    private var renditionKind: BodyKind { htmlAvailable ? preferred : .plainText }

    /// Take the document read with the message's rendition.
    private func setDocument(_ document: ReadingDocument?, for message: ReaderMessage) {
        readingDocument = document
        documentMessageID = message.messageId
        showsReadingView =
            readingViewOverride
            ?? (document != nil && prefersReadingView(Self.senderAddress(message)))
    }

    /// Show a body opened ahead, under the message's current metadata.
    private func present(_ body: PreparedBody, message: ReaderMessage) {
        setDocument(body.document, for: message)
        leaseOwner = body.lease
        manifest = body.manifest
        if let text = body.text {
            state = .plainText(message: message, text: text)
            return
        }
        let lease = body.lease.lease
        state = .html(
            message: message,
            rendition: HTMLRendition(
                token: lease.leaseId, htmlFile: URL(fileURLWithPath: lease.filePath), manifest: body.manifest))
    }

    private func load(occurrenceID: Int64) async -> Bool {
        invalidate()
        let ticket = navigationTicket
        let kind: BodyKind = isShowingSource ? .source : renditionKind
        state = .loading
        do {
            let prepared = await preparation.take(occurrenceID, kind: kind)
            guard ticket == navigationTicket else { return false }
            let id = try await source.messageForOccurrence(occurrenceId: occurrenceID)
            guard ticket == navigationTicket else { return false }
            let message = try await source.getMessage(messageId: id)
            guard ticket == navigationTicket else { return false }
            // An occurrence can come to name another message, and new
            // headers mean new content.
            if let prepared, prepared.message.messageId == id, prepared.message.headers == message.headers {
                present(prepared, message: message)
                return true
            }
            // Both renditions come back under this selection's ticket; a
            // completion for an older selection is dropped below. Source
            // never shows the semantic document, so it waits for none and
            // keeps the one already held for this message, if any.
            var documentFetch: Task<ReadingDocument?, Never>?
            if kind != .source {
                documentFetch = Task { @MainActor [source] in
                    (try? await source.readingDocument(messageId: id)) ?? nil
                }
            }
            let lease = try await source.openBody(messageID: id, preferred: kind)
            guard ticket == navigationTicket else {
                source.releaseLease(lease.leaseId)
                return false
            }
            if let documentFetch {
                let document = await documentFetch.value
                guard ticket == navigationTicket else {
                    source.releaseLease(lease.leaseId)
                    return false
                }
                setDocument(document, for: message)
            } else if documentMessageID != id {
                // The occurrence now names another message, whose
                // document isn't held.
                readingDocument = nil
                documentMessageID = nil
                showsReadingView = readingViewOverride ?? false
            }
            leaseOwner = ReaderLeaseOwner(lease: lease, source: source)
            if lease.kind == .sanitizedHtml {
                guard htmlAvailable, lease.manifestPath != nil else {
                    throw RenditionManifest.Invalid.unsafeResource
                }
                let parsed = try await RenditionManifest.read(besideBodyOf: lease)
                guard ticket == navigationTicket else { return false }
                manifest = parsed
                let rendition = HTMLRendition(
                    token: lease.leaseId, htmlFile: URL(fileURLWithPath: lease.filePath), manifest: parsed
                )
                state = .html(message: message, rendition: rendition)
                return true
            }
            if lease.kind == .plainText, lease.manifestPath != nil {
                let parsed = try await RenditionManifest.read(besideBodyOf: lease)
                guard ticket == navigationTicket else { return false }
                manifest = parsed
            }
            let text = try await lease.decodedText()
            guard ticket == navigationTicket else { return false }
            switch lease.kind {
            case .plainText: state = .plainText(message: message, text: text)
            case .source: state = .source(message: message, text: text)
            case .sanitizedHtml: preconditionFailure("HTML handled before text decoding")
            }
        } catch {
            guard ticket == navigationTicket else { return false }
            leaseOwner = nil
            if let failure = error as? CoreFailure, case .unavailable = failure {
                state = .unavailable(failure)
            } else {
                state = .failed(error)
            }
        }
        return true
    }
}
