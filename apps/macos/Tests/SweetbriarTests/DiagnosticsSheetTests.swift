import Foundation
import Testing

@testable import Sweetbriar

/// Saving the diagnostics package (spec/10 "Privacy"): the error line
/// follows the latest save, and a cancelled panel changes nothing.
@MainActor
struct DiagnosticsSheetTests {
    @Test func aFailedSaveSaysSoAndARetryThatSucceedsClearsIt() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("sweetbriar-diagnostics-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Sweetbriar Diagnostics.json")

        // The folder doesn't exist yet, so the write fails.
        let failed = try #require(DiagnosticsSheet.saveOutcome("{}", to: file, previous: nil))
        #expect(failed.hasPrefix("The diagnostics package was not saved."))

        // Cancelling the next panel keeps the error: nothing was saved.
        #expect(DiagnosticsSheet.saveOutcome("{}", to: nil, previous: failed) == failed)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(DiagnosticsSheet.saveOutcome("{\"a\":1}", to: file, previous: failed) == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "{\"a\":1}")
    }
}
