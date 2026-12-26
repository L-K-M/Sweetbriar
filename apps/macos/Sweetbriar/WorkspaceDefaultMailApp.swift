// The Mac's default for `mailto:` links, read and set through
// NSWorkspace (spec/08 "mailto links"). Only the Settings row's click
// reaches the set; nothing here runs at launch.

import AppKit
import SweetbriarBridge

struct WorkspaceDefaultMailApp: DefaultMailAppSource {
    /// A link no one is addressed by: it asks which app macOS would open
    /// `mailto:` URLs with, and sends nothing.
    private static let probe = URL(string: "mailto:probe@example.invalid")

    func defaultMailAppBundleID() -> String? {
        guard let probe = Self.probe,
            let application = NSWorkspace.shared.urlForApplication(toOpen: probe)
        else { return nil }
        return Bundle(url: application)?.bundleIdentifier
    }

    func setDefaultApplication(at url: URL, scheme: String) async throws {
        try await NSWorkspace.shared.setDefaultApplication(
            at: url, toOpenURLsWithScheme: scheme)
    }
}
