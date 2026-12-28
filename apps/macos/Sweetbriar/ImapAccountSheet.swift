// File → Add IMAP Account… (plan M2.18; spec/08 "IMAP account setup",
// spec/10 "Generic IMAP"): a SwiftUI sheet over the main window
// (spec/08: onboarding is a SwiftUI island). The user enters the server,
// its security, the username and password; adding is the connection
// test, since the core connects with the system's certificate checks
// and logs in before it stores anything.

import AppKit
import SwiftUI
import SweetbriarBridge

/// What setting up an account by hand or from an import needs of the core.
typealias MailAccountSetupSource = ImapAccountSetupSource & ComposeCatalogSource & GraphAccountSetupSource

/// Presents the setup sheet on `window` and reports an added account.
@MainActor
final class ImapAccountSheet {
    enum Start { case manual, importAccounts }

    /// Called after an account was added, so the sidebar can show it.
    var onAdded: @MainActor () -> Void = {}

    private weak var window: NSWindow?
    private let source: any MailAccountSetupSource
    private var sheet: NSWindow?
    private let writes: ArchiveWriteTasks
    private let canWrite: @MainActor () -> Bool

    init(window: NSWindow, source: any MailAccountSetupSource, writes: ArchiveWriteTasks? = nil,
         canWrite: @escaping @MainActor () -> Bool = { true }) {
        self.window = window
        self.source = source
        self.writes = writes ?? ArchiveWriteTasks()
        self.canWrite = canWrite
    }

    /// Show the sheet, or bring an open one forward.
    func begin(_ start: Start = .manual) {
        guard canWrite() else { return }
        if let sheet {
            // A sheet still attached comes forward; one that somehow
            // left its parent is dropped and rebuilt.
            if sheet.sheetParent != nil {
                sheet.makeKeyAndOrderFront(nil)
                return
            }
            self.sheet = nil
        }
        guard let window else { return }
        guard window.attachedSheet == nil else { return }
        let finish: (Bool) -> Void = { [weak self] added in self?.end(added: added) }
        let sheet: NSWindow
        switch start {
        case .manual:
            let view = ImapAccountSetupView(
                model: ImapAccountSetupModel(source: source), finish: finish,
                writes: writes, revision: writes.revision, canWrite: canWrite
            )
            sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
            sheet.title = "Add IMAP Account"
        case .importAccounts:
            let view = AccountImportView(
                source: source, finish: finish, didAdd: { [weak self] in self?.onAdded() },
                writes: writes, revision: writes.revision, canWrite: canWrite
            )
            sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
            sheet.title = "Import Accounts"
        }
        // Only Cancel and Done end the sheet, so its bookkeeping and
        // the sidebar refresh always run; no close box or Cmd-W.
        sheet.styleMask.remove([.closable, .miniaturizable])
        self.sheet = sheet
        window.beginSheet(sheet)
    }

    /// End the sheet without reporting an account: the window's content
    /// is being replaced (a restore, a closing archive).
    func retire() {
        onAdded = {}
        if let child = sheet?.attachedSheet {
            sheet?.endSheet(child, returnCode: .cancel)
        }
        end(added: false)
    }

    private func end(added: Bool) {
        guard let sheet else { return }
        window?.endSheet(sheet)
        self.sheet = nil
        if added { onAdded() }
    }
}

/// The form. Refusals the core names a field for sit by that field; the
/// rest show above the buttons.
struct ImapAccountSetupView: View {
    @Bindable var model: ImapAccountSetupModel
    let finish: (_ added: Bool) -> Void
    let writes: ArchiveWriteTasks
    let revision: UInt64
    let canWrite: @MainActor () -> Bool
    var back: (() -> Void)?
    var addAnother: (() -> Void)?

    @FocusState private var focus: ImapAccountSetupModel.Field?

    /// Room for every form row without scrolling at the default size.
    private static let formMinimumHeight: CGFloat = 400

    var body: some View {
        Group {
            if case .added(_, let needsAttention) = model.phase {
                added(needsAttention)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sweetbriar reads and files mail on this account. To send mail, choose a Proton or Microsoft 365 account.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if back != nil {
                Text("Verify the server before entering your password or app password.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Form {
                Section("Sign-in") {
                    TextField("Email address", text: $model.email, prompt: Text("you@example.com"))
                        .textContentType(.emailAddress)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .email)
                    inline("identities")
                    // Above the password: macOS covers what is below it
                    // with its Passwords button while the field is empty.
                    if let note = model.providerNote {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SecureField("Password", text: $model.password)
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                    inline("password")
                    TextField(
                        "Username", text: $model.username,
                        prompt: Text(model.email.isEmpty ? "Usually the email address" : model.email)
                    )
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .username)
                    inline("username")
                }
                Section("Server") {
                    TextField("Server", text: $model.host, prompt: Text("imap.example.com"))
                        .autocorrectionDisabled()
                        .focused($focus, equals: .host)
                    inline("host")
                    LabeledContent("Port") {
                        HStack {
                            TextField("Port", value: $model.port, format: .number.grouping(.never))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 70)
                            Picker("Security", selection: $model.security) {
                                Text("SSL/TLS").tag(EndpointSecurity.tls)
                                Text("STARTTLS").tag(EndpointSecurity.startTls)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    inline("imap_port")
                    inline("imap_security")
                    inline("certificate")
                }
                Section("Names") {
                    TextField("Your name", text: $model.senderName, prompt: Text("Optional"))
                    TextField(
                        "Account name", text: $model.displayName,
                        prompt: Text(model.address.isEmpty ? "Shown in the sidebar" : model.address)
                    )
                    inline("display_name")
                }
            }
            // Tab, Return and a click elsewhere all finish a field.
            .onChange(of: focus) { finished, _ in
                if let finished { model.commit(finished) }
            }
            .onSubmit { if let focus { model.commit(focus) } }
            .formStyle(.grouped)
            .disabled(model.phase == .submitting)
            // A grouped Form scrolls, so its ideal height is tiny and a
            // sheet sized to it collapses; give it room for every row.
            .frame(minHeight: back == nil ? Self.formMinimumHeight : 440)

            if let failure = model.generalFailure {
                Text(failure)
                    .foregroundStyle(.red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !model.missing.isEmpty {
                Text("Still needed: \(model.missing.joined(separator: ", ")).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let back, model.phase == .editing {
                    Button("Back", action: back)
                }
                if model.phase == .submitting {
                    ProgressView().controlSize(.small)
                    Text("Connecting to \(model.host.trimmingCharacters(in: .whitespacesAndNewlines))…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                // A begun command runs to completion (spec/07), so the
                // sheet waits for its answer rather than dropping it.
                Button("Cancel") { finish(false) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.phase == .submitting)
                Button("Add Account") {
                    guard canWrite() else { return }
                    writes.run(revision: revision) { await model.submit() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSubmit || !canWrite())
            }
        }
    }

    @ViewBuilder
    private func inline(_ field: String) -> some View {
        if let message = model.failure(for: field) {
            Text(message)
                .foregroundStyle(.red)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func added(_ needsAttention: CredentialPause?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Account added").font(.title3)
            if let needsAttention {
                Text(BridgeAccountSetupModel.explain(needsAttention))
                    .fixedSize(horizontal: false, vertical: true)
                Text("It shows as needing attention until the password is stored.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Sweetbriar signed in to the server and stored the password in your Keychain. Its mailboxes appear in the sidebar as they sync.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if let addAnother {
                    Button("Add Another Account", action: addAnother)
                }
                Button("Done") { finish(true) }.keyboardShortcut(.defaultAction)
            }
        }
    }
}
