// Settings → Sending's "Default mail app" row (spec/08 "mailto links"):
// whether macOS hands `mailto:` links to Sweetbriar, and the one click
// that asks it to. The state lives here so the row needs no AppKit and
// nothing but that click can change the Mac's default.

import Foundation
import Observation

/// What the Mac's default for `mailto:` links is, and the request to
/// change it. The app's implementation goes through `NSWorkspace`.
public protocol DefaultMailAppSource: Sendable {
    /// The bundle identifier of the app macOS opens `mailto:` links
    /// with; nil when it has none.
    func defaultMailAppBundleID() -> String?
    /// Ask macOS to open `scheme` URLs with the app at `url`.
    func setDefaultApplication(at url: URL, scheme: String) async throws
}

/// The row's state: what it says, and the click's outcome.
@MainActor
@Observable
public final class DefaultMailAppModel {
    public static let scheme = "mailto"

    /// Whether macOS opens `mailto:` links with Sweetbriar; nil before
    /// the first read.
    public private(set) var isDefault: Bool?
    public private(set) var isSetting = false
    /// The last refusal, in the user's words; cleared when the next set
    /// begins.
    public private(set) var failure: String?

    private let source: any DefaultMailAppSource
    private let bundleIdentifier: String
    private let applicationURL: URL

    public init(source: any DefaultMailAppSource, bundleIdentifier: String, applicationURL: URL) {
        self.source = source
        self.bundleIdentifier = bundleIdentifier
        self.applicationURL = applicationURL
    }

    /// Read the Mac's default. Reading never changes it.
    public func refresh() {
        isDefault = source.defaultMailAppBundleID() == bundleIdentifier
    }

    /// Make Sweetbriar the default for `mailto:` links. Only the
    /// button's click calls this; a refusal says why and leaves the
    /// default as it was.
    public func useSweetbriar() async {
        guard !isSetting else { return }
        isSetting = true
        failure = nil
        defer { isSetting = false }
        do {
            try await source.setDefaultApplication(at: applicationURL, scheme: Self.scheme)
        } catch {
            failure =
                "macOS didn't make Sweetbriar the default mail app: \(error.localizedDescription)"
            return
        }
        refresh()
        if isDefault != true {
            failure = "macOS didn't make Sweetbriar the default mail app. "
                + "Choose it in System Settings."
        }
    }
}
