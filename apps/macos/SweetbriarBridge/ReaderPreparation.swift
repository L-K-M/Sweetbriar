import Foundation

/// One message's body, opened and read before its selection (spec/08
/// "Reader", "Preparing the next message"): everything `ReaderModel`
/// shows apart from the metadata, which is read again.
struct PreparedBody: Sendable {
    /// The message as it was when its body was opened.
    let message: ReaderMessage
    let kind: BodyKind
    let lease: ReaderLeaseOwner
    let manifest: RenditionManifest
    let document: ReadingDocument?
    /// The decoded text of a plain-text lease; nil for HTML.
    let text: String?
}

/// Opens at most one body ahead of its selection, and holds at most one
/// that is ready. The lease is an ordinary one: the first selection takes
/// it, and an unused one is released when another replaces it.
@MainActor
final class ReaderPreparation {
    /// An unused body older than this is opened again rather than shown:
    /// a message's body can be replaced (a draft edited elsewhere).
    static let lifetime: Duration = .seconds(300)

    private struct Ready {
        let occurrenceID: Int64
        let body: PreparedBody
        let since: ContinuousClock.Instant
    }

    private struct Running {
        let occurrenceID: Int64
        let task: Task<PreparedBody?, Never>
    }

    private let source: any ReaderSource
    private var ready: Ready?
    private var running: Running?

    init(source: any ReaderSource) {
        self.source = source
    }

    /// Prepare `occurrenceID`, dropping whatever else was prepared.
    func prepare(_ occurrenceID: Int64, kind: BodyKind) {
        if let ready, ready.occurrenceID == occurrenceID, ready.body.kind == kind, isFresh(ready) { return }
        if let running, running.occurrenceID == occurrenceID { return }
        drop()
        let source = source
        let task = Task { await Self.open(occurrenceID, kind: kind, from: source) }
        running = Running(occurrenceID: occurrenceID, task: task)
        Task { [weak self] in
            let body = await task.value
            guard let self, running?.task == task else { return }
            running = nil
            ready = body.map { Ready(occurrenceID: occurrenceID, body: $0, since: .now) }
        }
    }

    /// The body prepared for `occurrenceID`, waiting for one being opened;
    /// nil when there is none. Any other preparation stops, so it can't
    /// slow the selection down.
    func take(_ occurrenceID: Int64, kind: BodyKind) async -> PreparedBody? {
        if let ready, ready.occurrenceID == occurrenceID {
            self.ready = nil
            return ready.body.kind == kind && isFresh(ready) ? ready.body : nil
        }
        guard let running, running.occurrenceID == occurrenceID else {
            drop()
            return nil
        }
        // Claim before waiting. A newer selection can start preparing
        // its neighbour while this task runs, so leave the slot alone
        // when the wait ends.
        self.running = nil
        let body = await running.task.value
        return body?.kind == kind ? body : nil
    }

    /// Release what is ready and stop what is running.
    func drop() {
        ready = nil
        running?.task.cancel()
        running = nil
    }

    private func isFresh(_ ready: Ready) -> Bool {
        ready.since.duration(to: .now) < Self.lifetime
    }

    /// Open the body as a selection would. Only one already on this Mac:
    /// opening another would ask the server for it. A failure prepares
    /// nothing, and the selection reports its own.
    private static func open(
        _ occurrenceID: Int64, kind: BodyKind, from source: any ReaderSource
    ) async -> PreparedBody? {
        do {
            let id = try await source.messageForOccurrence(occurrenceId: occurrenceID)
            let message = try await source.getMessage(messageId: id)
            guard message.bodyAvailability == .acquired, !Task.isCancelled else { return nil }

            let opened = try await source.openBody(messageID: id, preferred: kind)
            let lease = ReaderLeaseOwner(lease: opened, source: source)
            // The reader asks for text once it can't block remote content;
            // a selection refuses the HTML such a request can still bring.
            guard !Task.isCancelled, opened.kind != .source,
                opened.kind == .plainText || kind == .sanitizedHtml
            else { return nil }

            let manifest = try await RenditionManifest.read(besideBodyOf: opened)
            let text = opened.kind == .plainText ? try await opened.decodedText() : nil
            let document = try await source.readingDocument(messageId: id)
            guard !Task.isCancelled else { return nil }
            return PreparedBody(
                message: message, kind: kind, lease: lease, manifest: manifest, document: document, text: text)
        } catch {
            return nil
        }
    }
}

/// Immutable ownership can be destroyed off the main actor under Swift 6.
/// Dropping the sole owner releases synchronously, including model teardown.
final class ReaderLeaseOwner: Sendable {
    let lease: BodyLease
    private let source: any ReaderSource

    init(lease: BodyLease, source: any ReaderSource) {
        self.lease = lease
        self.source = source
    }

    deinit { source.releaseLease(lease.leaseId) }
}

extension RenditionManifest {
    /// The manifest of a rendition lease, which lies beside its body.
    static func read(besideBodyOf lease: BodyLease) async throws -> RenditionManifest {
        try await Task.detached {
            guard let path = lease.manifestPath else { throw Invalid.unsafeResource }
            let bodyFile = URL(fileURLWithPath: lease.filePath)
            let manifestFile = URL(fileURLWithPath: path)
            guard manifestFile.deletingLastPathComponent() == bodyFile.deletingLastPathComponent() else {
                throw Invalid.unsafeResource
            }
            return try read(from: manifestFile)
        }.value
    }
}

extension BodyLease {
    /// The lease's bytes as text. Source is arbitrary acquisition bytes,
    /// not necessarily UTF-8: replacement characters keep it inspectable
    /// without interpreting it.
    func decodedText() async throws -> String {
        try await Task.detached {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            return String(decoding: data, as: UTF8.self)
        }.value
    }
}
