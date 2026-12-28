import Foundation
import Testing

@testable import SweetbriarBridge

private final class MemorySource: ReadingViewMemorySource, @unchecked Sendable {
    var stored: [String]
    var writes = 0
    var error: (any Error)?
    var readError: (any Error)?
    init(_ stored: [String] = [], error: (any Error)? = nil) {
        self.stored = stored
        self.error = error
    }
    func readingViewSenders() async throws -> [String] {
        if let readError { throw readError }
        return stored
    }
    func setReadingViewSenders(_ senders: [String]) async throws -> Receipt {
        writes += 1
        if let error { throw error }
        stored = senders
        return Receipt(command: "set_setting", resultJson: "{}", createdAtMs: Int64(writes))
    }
}

/// A source whose read and write can each be held, so a test can place
/// one operation in flight and interleave another.
private actor GatedMemorySource: ReadingViewMemorySource {
    var stored: [String] = []
    var writes = 0
    private var readGate: CheckedContinuation<Void, Never>?
    private var writeGate: CheckedContinuation<Void, Never>?
    private var holdRead = false
    private var holdWrite = false
    var isHoldingRead: Bool { readGate != nil }
    var isHoldingWrite: Bool { writeGate != nil }
    func holdNextRead() { holdRead = true }
    func holdNextWrite() { holdWrite = true }
    func releaseRead() { readGate?.resume() }
    func releaseWrite() { writeGate?.resume() }
    func readingViewSenders() async throws -> [String] {
        if holdRead {
            holdRead = false
            await withCheckedContinuation { readGate = $0 }
        }
        return stored
    }
    func setReadingViewSenders(_ senders: [String]) async throws -> Receipt {
        writes += 1
        if holdWrite {
            holdWrite = false
            await withCheckedContinuation { writeGate = $0 }
        }
        stored = senders
        return Receipt(command: "set_setting", resultJson: "{}", createdAtMs: Int64(writes))
    }
}

@MainActor
private func waitUntil(
    _ deadline: ContinuousClock.Instant = .now + .seconds(5),
    _ condition: @MainActor () async -> Bool
) async -> Bool {
    while !(await condition()) {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@Suite @MainActor
struct ReadingViewMemoryTests {
    @Test func canonicalEncodingIsLowercaseSortedUnique() {
        #expect(ReadingViewMemory.encode(["B@x", "a@x", "A@x"]) == "a@x\nb@x")
        // The engine requires byte order; a non-NFC address sorts first.
        #expect(ReadingViewMemory.encode(["z@x", "e\u{301}@x"]) == "e\u{301}@x\nz@x")
        #expect(ReadingViewMemory.decode("") == [])
        #expect(ReadingViewMemory.decode("a@x\nb@x") == ["a@x", "b@x"])
    }

    @Test func addAndRemoveWriteTheCanonicalList() async throws {
        let source = MemorySource()
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        try await memory.addSender("One@Example")
        #expect(memory.senders == ["one@example"])
        #expect(source.stored == ["one@example"])
        try await memory.addSender("two@example")
        try await memory.removeSender("ONE@example")
        #expect(memory.senders == ["two@example"])
        #expect(source.stored == ["two@example"])
        #expect(source.writes == 3)
        try await memory.removeSender("absent@example")
        #expect(source.writes == 3)
    }

    @Test func anUnavailableSenderListCannotBeOverwritten() async throws {
        let source = MemorySource(["old@x"])
        let memory = ReadingViewMemory(source: source)
        source.readError = CoreFailure.unavailable(reason: "offline")
        await memory.reload()
        await #expect(throws: CoreFailure.self) { try await memory.addSender("new@x") }
        #expect(source.writes == 0)
        #expect(source.stored == ["old@x"])

        source.readError = nil
        try await memory.addSender("new@x")
        // The fake records the input before CoreBridge encodes it.
        #expect(source.stored.sorted() == ["new@x", "old@x"])
        #expect(memory.senders == ["new@x", "old@x"])
    }

    @Test func aFailedReloadKeepsTheDisplayButInvalidatesTheSnapshot() async throws {
        let source = MemorySource(["old@x"])
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        source.readError = CoreFailure.unavailable(reason: "offline")
        await memory.reload()
        #expect(memory.opensReadingView(from: "old@x"))

        source.readError = nil
        source.stored = (0..<ReadingViewMemory.limit).map { "u\($0)@x" }
        #expect(try await memory.addSender("new@x") == .listFull)
        #expect(source.writes == 0)
    }

    @Test func removingBeforeTheFirstLoadPreservesOtherSenders() async throws {
        let source = MemorySource(["keep@x", "remove@x"])
        let memory = ReadingViewMemory(source: source)
        try await memory.removeSender("remove@x")
        #expect(source.stored == ["keep@x"])
        #expect(memory.senders == source.stored)
    }

    @Test func aLostWriteAnswerMakesTheNextEditReadAgain() async throws {
        let source = MemorySource(["a@x"], error: CoreFailure.unavailable(reason: "offline"))
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        await #expect(throws: CoreFailure.self) { try await memory.addSender("b@x") }
        // The write reached the store even though the receipt was lost.
        source.stored = ["a@x", "b@x"]
        source.error = nil
        try await memory.addSender("c@x")
        #expect(source.stored == ["a@x", "b@x", "c@x"])
    }

    @Test func rememberedSenderOpensReadingViewAndUnknownDoesNot() async throws {
        let memory = ReadingViewMemory(source: MemorySource(["a@x"]))
        await memory.reload()
        #expect(memory.opensReadingView(from: "A@X"))
        #expect(!memory.opensReadingView(from: "b@x"))
        #expect(!memory.opensReadingView(from: nil))
    }

    @Test func fullListRefusesAnotherSender() async throws {
        let source = MemorySource((0..<1000).map { "u\($0)@x" })
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        #expect(try await memory.addSender("new@x") == .listFull)
        #expect(memory.senders.count == 1000)
        #expect(source.writes == 0)
    }

    @Test func writeFailureKeepsThePreviousState() async throws {
        let source = MemorySource(["a@x"], error: CoreFailure.unavailable(reason: "offline"))
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        do {
            _ = try await memory.addSender("b@x")
            Issue.record("The write must fail")
        } catch {}
        #expect(memory.senders == ["a@x"])
        #expect(source.stored == ["a@x"])
    }

    @Test func anOffClickBehindAnInFlightOnClickStillRemoves() async throws {
        let source = GatedMemorySource()
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        await source.holdNextWrite()
        let on = Task { try await memory.addSender("a@x") }
        try #require(await waitUntil { await source.isHoldingWrite })
        let off = Task { try await memory.removeSender("a@x") }
        await source.releaseWrite()
        _ = try await on.value
        try await off.value
        #expect(memory.senders.isEmpty)
        #expect(await source.stored.isEmpty)
    }

    @Test func aLateReloadDoesNotReplaceAWrite() async throws {
        let source = GatedMemorySource()
        let memory = ReadingViewMemory(source: source)
        await memory.reload()
        await source.holdNextRead()
        let reload = Task { await memory.reload() }
        try #require(await waitUntil { await source.isHoldingRead })
        // The add queues behind the held reload; release the read so both
        // can finish, then check the write landed after the stale load.
        let add = Task { try await memory.addSender("b@x") }
        await source.releaseRead()
        _ = try await add.value
        await reload.value
        #expect(memory.senders == ["b@x"])
        #expect(await source.stored == ["b@x"])
    }
}
