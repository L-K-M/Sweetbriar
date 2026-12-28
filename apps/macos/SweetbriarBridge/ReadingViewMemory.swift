import Foundation
import Observation

/// The registered `reader.reading_view_senders` setting (spec/02, 08).
public protocol ReadingViewMemorySource: AnyObject, Sendable {
    func readingViewSenders() async throws -> [String]
    func setReadingViewSenders(_ senders: [String]) async throws -> Receipt
}

extension CoreBridge: ReadingViewMemorySource {
    public func readingViewSenders() async throws -> [String] {
        let settings = try await settings()
        guard let setting = settings.first(where: { $0.key == ReadingViewMemory.settingKey }) else {
            throw CoreFailure.unavailable(reason: "The reading view sender list is missing.")
        }
        return ReadingViewMemory.decode(setting.value)
    }

    public func setReadingViewSenders(_ senders: [String]) async throws -> Receipt {
        try await setSetting(key: ReadingViewMemory.settingKey, value: ReadingViewMemory.encode(senders))
    }
}

/// A full list refuses another sender (spec/08).
public enum ReadingViewRefusal: Sendable, Equatable { case listFull }

/// Serializes the memory's read-modify-write operations. A background
/// `reload()` that lands after a user's toggle must not replace the list
/// the user just wrote, and an OFF click that lands while an ON write is
/// in flight must not be dropped.
@MainActor
private final class SerialExecutor {
    private var tail: Task<Void, Never>?

    @discardableResult
    func add(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let next = Task { @MainActor in
            if let previous { await previous.value }
            await operation()
        }
        tail = next
        return next
    }
}

/// A main-actor box for a serialized operation's result.
@MainActor
private final class Box<T> {
    var value: T?
}

/// One shared owner of the per-sender Reading view memory. A failed read
/// or write leaves the previous list.
@MainActor @Observable
public final class ReadingViewMemory {
    public nonisolated static let settingKey = "reader.reading_view_senders"
    public static let limit = 1_000

    public private(set) var senders: [String] = []
    // A failed read leaves the last list useful for display, but the
    // next edit must not replace the whole setting from that snapshot.
    private var needsRead = true
    private let source: any ReadingViewMemorySource
    private let executor = SerialExecutor()

    public init(source: any ReadingViewMemorySource) {
        self.source = source
    }

    public nonisolated static func decode(_ value: String) -> [String] {
        value.isEmpty ? [] : value.components(separatedBy: "\n")
    }

    public nonisolated static func encode(_ senders: [String]) -> String {
        // Byte order, as the engine checks it: Swift's `<` compares
        // canonical forms, which disagrees for non-NFC addresses.
        Set(senders.map { $0.lowercased() })
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            .joined(separator: "\n")
    }

    public func reload() async {
        let task = executor.add { [weak self] in
            guard let self else { return }
            self.needsRead = true
            try? await self.readIfNeeded()
        }
        await task.value
    }

    public func opensReadingView(from address: String?) -> Bool {
        guard let address else { return false }
        return senders.contains(address.lowercased())
    }

    @discardableResult
    public func addSender(_ address: String) async throws -> ReadingViewRefusal? {
        let address = address.lowercased()
        let box = Box<Result<ReadingViewRefusal?, any Error>>()
        let task = executor.add { [weak self] in
            guard let self else {
                box.value = .failure(CoreFailure.unavailable(reason: "The memory was released."))
                return
            }
            do {
                try await self.readIfNeeded()
                guard !self.senders.contains(address) else { box.value = .success(nil); return }
                guard self.senders.count < Self.limit else { box.value = .success(.listFull); return }
                try await self.write(self.senders + [address])
                box.value = .success(nil)
            } catch {
                box.value = .failure(error)
            }
        }
        await task.value
        guard let result = box.value else { return nil }
        return try result.get()
    }

    public func removeSender(_ address: String) async throws {
        let address = address.lowercased()
        let box = Box<Result<Void, any Error>>()
        let task = executor.add { [weak self] in
            guard let self else {
                box.value = .failure(CoreFailure.unavailable(reason: "The memory was released."))
                return
            }
            do {
                try await self.readIfNeeded()
                guard self.senders.contains(address) else { box.value = .success(()); return }
                try await self.write(self.senders.filter { $0 != address })
                box.value = .success(())
            } catch {
                box.value = .failure(error)
            }
        }
        await task.value
        guard let result = box.value else { return }
        try result.get()
    }

    private func readIfNeeded() async throws {
        guard needsRead else { return }
        senders = try await source.readingViewSenders()
        needsRead = false
    }

    private func write(_ list: [String]) async throws {
        // If the receipt is lost, the store may already have changed.
        needsRead = true
        _ = try await source.setReadingViewSenders(list)
        senders = Self.decode(Self.encode(list))
        needsRead = false
    }
}
