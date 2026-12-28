// "Change Password…" for a generic IMAP account (spec/08 "Changing the
// password"): one field, checked against the server before the core
// stores it.

import AppKit
import SwiftUI
import SweetbriarBridge

/// Presents the sheet on `window` and reports a changed password.
@MainActor
final class ImapPasswordSheet {
    var onChanged: @MainActor () -> Void = {}

    private weak var window: NSWindow?
    private let source: any ImapPasswordSource
    private let writes: ArchiveWriteTasks
    private let canWrite: @MainActor () -> Bool
    private var sheet: NSWindow?

    init(
        window: NSWindow, source: any ImapPasswordSource, writes: ArchiveWriteTasks,
        canWrite: @escaping @MainActor () -> Bool
    ) {
        self.window = window
        self.source = source
        self.writes = writes
        self.canWrite = canWrite
    }

    /// Show the sheet for `account`, unless another sheet is up.
    /// `address` is its primary identity address, when the caller
    /// already resolved one.
    func begin(for account: Account, address: String? = nil) {
        guard canWrite(), let window, window.attachedSheet == nil else { return }
        let view = ImapPasswordView(
            model: ImapPasswordModel(source: source, account: account, address: address),
            finish: { [weak self] in self?.end() },
            changed: { [weak self] in self?.onChanged() },
            writes: writes, revision: writes.revision, canWrite: canWrite
        )
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.title = "Change Password"
        // Only the buttons end the sheet, so its bookkeeping always runs.
        sheet.styleMask.remove([.closable, .miniaturizable, .resizable])
        self.sheet = sheet
        window.beginSheet(sheet)
    }

    /// End the sheet without reporting a change: the window's content is
    /// being replaced.
    func retire() {
        onChanged = {}
        end()
    }

    private func end() {
        guard let sheet else { return }
        window?.endSheet(sheet)
        self.sheet = nil
    }
}

struct ImapPasswordView: View {
    @Bindable var model: ImapPasswordModel
    let finish: @MainActor () -> Void
    let changed: @MainActor () -> Void
    let writes: ArchiveWriteTasks
    let revision: UInt64
    let canWrite: @MainActor () -> Bool

    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New password for \(model.account.displayName)").font(.headline)
            if let username = model.account.username {
                Text(username).foregroundStyle(.secondary)
            }
            // Above the password: macOS covers what is below it with
            // its Passwords button while the field is empty.
            if let note = model.providerNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SecureField("New password", text: $model.password)
                .textContentType(.password)
                .focused($focused)
                .disabled(model.phase != .editing)
                .accessibilityIdentifier("imap-password")
            if let failure = model.failure {
                Text(failure)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("imap-password-failure")
            }
            HStack {
                if model.phase == .submitting {
                    ProgressView().controlSize(.small)
                    Text("Signing in…").foregroundStyle(.secondary)
                }
                Spacer()
                // A begun command runs to completion (spec/07), so the
                // sheet waits for its answer rather than dropping it.
                Button("Cancel", action: finish)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase == .submitting)
                Button("Change Password") {
                    guard canWrite() else { return }
                    writes.run(revision: revision) {
                        await model.submit()
                        focused = model.phase == .editing
                        guard model.phase == .changed else { return }
                        changed()
                        finish()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSubmit || !canWrite())
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { focused = true }
    }
}
