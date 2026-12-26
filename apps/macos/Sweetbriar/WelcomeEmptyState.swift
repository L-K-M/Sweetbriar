// The first-run empty state (list pane): a fresh archive shows the
// unified inbox with no rows and no guidance. This island offers the
// ways forward, all existing commands (a Proton account first, then
// import, then Microsoft 365 or IMAP), and stays out of the way once an
// account or imported mail exists.

import SwiftUI

struct WelcomeEmptyState: View {
    var onAddAccount: @MainActor () -> Void
    var onImport: @MainActor () -> Void
    /// File → Add IMAP Account…: a server other than Proton.
    var onAddImapAccount: @MainActor () -> Void = {}
    var onAddGraphAccount: @MainActor () -> Void = {}

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "envelope.stack")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                // The same empty-state line the list shows elsewhere;
                // here it headlines the first-run welcome.
                Text("No messages")
                    .font(.title2.bold())
                Text(
                    "Welcome to Sweetbriar. Add an account to sync your mail, "
                        + "or import mail you already have. Nothing is sent or moved until you say so."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            }
            VStack(spacing: 10) {
                WelcomeActions(onAddAccount: onAddAccount, onImport: onImport)
                // Quieter than the two actions: Proton is the account
                // Sweetbriar is built around, and IMAP accounts can't send.
                Button("Add Microsoft 365 Account…") { Task { @MainActor in onAddGraphAccount() } }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("welcomeAddGraphAccount")
                Button("Add IMAP Account…") { Task { @MainActor in onAddImapAccount() } }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("welcomeAddImapAccount")
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome")
    }
}

/// The welcome's two commands: side by side when both whole titles fit,
/// stacked when they don't. The list pane's 320 pt minimum leaves 256 pt
/// inside the padding, less than the pair needs, and a title must never
/// truncate ("Add Proton Accou…").
struct WelcomeActions: View {
    var onAddAccount: @MainActor () -> Void
    var onImport: @MainActor () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(spacing: 8) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Add Proton Account…") { Task { @MainActor in onAddAccount() } }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .fixedSize()
            .accessibilityIdentifier("welcomeAddAccount")
        Button("Import Mail…") { Task { @MainActor in onImport() } }
            .controlSize(.large)
            .fixedSize()
            .accessibilityIdentifier("welcomeImport")
    }
}
