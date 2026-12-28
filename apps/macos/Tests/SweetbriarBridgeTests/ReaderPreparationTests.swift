import Foundation
import Testing
@testable import SweetbriarBridge

/// Counts each lease separately: two opens of one message must differ.
private final class PreparationSource: ReaderSource, @unchecked Sendable {
    private let lock = NSLock()
    private var opens: [Int64] = []
    private var releases: [String] = []
    private var subjects: [Int64: String] = [:]
    let file: URL
    let remote: Set<Int64>
    let delayedID: Int64?
    let gate = Gate()

    /// Messages without a text part: a request for text brings HTML.
    let htmlOnly: Bool

    init(file: URL, remote: Set<Int64> = [], delayedID: Int64? = nil, htmlOnly: Bool = false) {
        self.file = file
        self.remote = remote
        self.htmlOnly = htmlOnly
        self.delayedID = delayedID
    }

    var opened: [Int64] { lock.withLock { opens } }
    var released: [String] { lock.withLock { releases } }
    func rename(_ id: Int64, to subject: String) { lock.withLock { subjects[id] = subject } }

    func messageForOccurrence(occurrenceId: Int64) async throws -> Int64 { occurrenceId }

    func getMessage(messageId: Int64) async throws -> ReaderMessage {
        let subject = lock.withLock { subjects[messageId] } ?? "Message \(messageId)"
        return ReaderMessage(
            messageId: messageId,
            headers: .init(from: [], to: [], cc: [], date: nil, subject: subject, messageId: nil),
            accountId: "test", accountDisplayName: "Test", occurrences: [], threadId: nil, tags: [], note: nil,
            bodyAvailability: remote.contains(messageId) ? .notAcquired : .acquired)
    }

    func openBody(messageID: Int64, preferred: BodyKind) async throws -> BodyLease {
        let serial = lock.withLock {
            opens.append(messageID)
            return opens.count
        }
        if messageID == delayedID { await gate.wait() }
        return BodyLease(
            leaseId: "\(messageID)#\(serial)", kind: htmlOnly ? .sanitizedHtml : preferred,
            filePath: file.path, byteLength: 0,
            remoteContentBlocked: 0, warnings: [], manifestPath: file.path + ".json")
    }

    func openAttachment(messageID: Int64, partID: String) async throws -> AttachmentLease {
        throw CoreFailure.unavailable(reason: "No attachments here.")
    }

    func releaseLease(_ leaseID: String) { lock.withLock { releases.append(leaseID) } }
}

@Suite("Preparing the next message") @MainActor
struct ReaderPreparationTests {
    private func withBody(_ test: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("body.html")
        try Data("<p>Body</p>".utf8).write(to: file)
        try Data(#"{"v":1,"resources":[],"links":[],"attachments":[]}"#.utf8)
            .write(to: URL(fileURLWithPath: file.path + ".json"))
        try await test(file)
    }

    private func shownLease(_ model: ReaderModel) -> String? {
        guard case .html(_, let rendition) = model.state else { return nil }
        return rendition.token
    }

    @Test("A selection takes the prepared body instead of opening another")
    func selectionTakesThePreparedBody() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })

            #expect(await model.show(occurrenceID: 2))
            #expect(shownLease(model) == "2#2")
            #expect(model.currentMessage?.messageId == 2)
            #expect(source.opened == [1, 2])
            #expect(source.released == ["1#1"])
            model.close()
            #expect(source.released == ["1#1", "2#2"])
        }
    }

    @Test("A selection waits for the body being prepared for it")
    func selectionWaitsForItsPreparation() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file, delayedID: 2)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })
            let selection = Task { await model.show(occurrenceID: 2) }
            while model.occurrenceID != 2 { await Task.yield() }
            await source.gate.open()

            #expect(await selection.value)
            #expect(shownLease(model) == "2#2")
            #expect(source.opened == [1, 2])
            model.close()
        }
    }

    @Test("A slow selection cannot discard a later selection's preparation")
    func lateSelectionLeavesNewPreparationAlone() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file, delayedID: 2)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })
            let slow = Task { await model.show(occurrenceID: 2) }
            try #require(await eventually { await model.occurrenceID == 2 })

            try #require(await model.show(occurrenceID: 3))
            model.prepare(occurrenceID: 4)
            try #require(await eventually { source.opened == [1, 2, 3, 4] })
            await source.gate.open()
            #expect(!(await slow.value))
            #expect(shownLease(model) == "3#3")

            try #require(await model.show(occurrenceID: 4))
            #expect(shownLease(model) == "4#4")
            #expect(source.opened == [1, 2, 3, 4])
            model.close()
            #expect(await eventually { source.released.sorted() == ["1#1", "2#2", "3#3", "4#4"] })
        }
    }

    @Test("Selecting another message releases an unused body")
    func anotherSelectionReleasesTheUnusedBody() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file, delayedID: 2)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })

            await model.show(occurrenceID: 3)
            #expect(shownLease(model) == "3#3")
            await source.gate.open()
            #expect(await eventually { source.released.sorted() == ["1#1", "2#2"] })
            model.close()
        }
    }

    @Test("HTML is never shown ahead of a reader that can't block remote content")
    func refusedHTMLIsNotPrepared() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file, htmlOnly: true)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            await model.ruleListUnavailable(ticket: model.navigationTicket)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened.last == 2 })

            await model.show(occurrenceID: 2)
            guard case .failed = model.state else {
                Issue.record("shown: \(model.state)")
                return
            }
            model.close()
        }
    }

    @Test("A message that isn't downloaded is not opened ahead")
    func undownloadedMessageIsLeftAlone() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file, remote: [2])
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            model.prepare(occurrenceID: 3)
            model.prepare(occurrenceID: 2)
            // The last preparation has ended once its selection returns.
            await model.show(occurrenceID: 2)
            #expect(source.opened.filter { $0 == 2 }.count == 1)
            model.close()
        }
    }

    @Test("Changed headers open the body again")
    func changedHeadersOpenAgain() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })
            source.rename(2, to: "Edited elsewhere")

            await model.show(occurrenceID: 2)
            #expect(shownLease(model) == "2#3")
            #expect(source.released == ["1#1", "2#2"])
            model.close()
        }
    }

    @Test("Closing the pane releases what was prepared")
    func closingReleasesThePreparedBody() async throws {
        try await withBody { file in
            let source = PreparationSource(file: file)
            let model = ReaderModel(source: source, preferred: .sanitizedHtml)
            await model.show(occurrenceID: 1)
            model.prepare(occurrenceID: 2)
            try #require(await eventually { source.opened == [1, 2] })
            model.close()
            #expect(await eventually { source.released.sorted() == ["1#1", "2#2"] })
            model.prepare(occurrenceID: 3)
            #expect(source.opened == [1, 2])
        }
    }
}
