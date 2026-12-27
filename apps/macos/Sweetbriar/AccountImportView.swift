import AppKit
import SwiftUI
import SweetbriarBridge
import UniformTypeIdentifiers

/// Source → preview → the normal setup form or Microsoft 365 sign-in,
/// all in the same sheet.
struct AccountImportView: View {
    let source: any MailAccountSetupSource
    let finish: (Bool) -> Void
    let didAdd: () -> Void
    let writes: ArchiveWriteTasks
    let revision: UInt64
    let canWrite: @MainActor () -> Bool

    private enum Client { case mailMaven, backup, appleMail, thunderbird }
    @State private var client = Client.mailMaven
    @State private var choosingFile = false
    @State private var request: AccountImportPreview.Source?
    @State private var failure: AccountImportPreview.Failure?
    @State private var preview: AccountImportPreview?
    @State private var review: ImapAccountSetupModel?
    @State private var signIn: ImportedExchangeAccount?
    /// The registration last used: an organization's accounts share it.
    @State private var registration = GraphRegistration()
    @State private var connected = false
    /// The mailbox Microsoft signed in instead of the imported one.
    @State private var otherMailbox: (address: String, imported: String)?

    var body: some View {
        Group {
            if let review {
                ImapAccountSetupView(
                    model: review, finish: finish, writes: writes, revision: revision, canWrite: canWrite,
                    back: { review.password = ""; self.review = nil },
                    addAnother: preview?.hasAnotherAccount(after: review) == true ? {
                        preview?.recordAddition(review)
                        didAdd()
                        self.review = nil
                    } : nil
                )
                .id(review.idempotencyKey)
            } else if let signIn {
                GraphAccountSheet(
                    writes: writes, revision: revision,
                    connect: { tenant, client, code, verifier in
                        registration = tenant.map { GraphRegistration(isOwn: true, tenant: $0, client: client) }
                            ?? GraphRegistration()
                        let id = try await source.connectGraph(
                            tenant: tenant, client: client, code: code, verifier: verifier)
                        didAdd()
                        connected = true
                        guard var updated = preview else { return }
                        let other = await updated.recordSignIn(signIn, connected: id, catalog: source)
                        otherMailbox = other.map { ($0, signIn.email) }
                        preview = updated
                    },
                    // Cancel ends the import. A finished sign-in returns
                    // to the accounts still to add.
                    dismiss: {
                        if connected, preview?.hasAnotherAccount == true {
                            self.signIn = nil
                        } else {
                            finish(false)
                        }
                    },
                    address: signIn.email,
                    back: { entered in
                        registration = entered
                        self.signIn = nil
                    },
                    registration: registration
                )
                .id(signIn.id)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    if let preview {
                        accounts(preview)
                    } else {
                        sources
                    }
                    HStack {
                        if preview != nil {
                            Button("Back") {
                                self.preview = nil
                                otherMailbox = nil
                            }
                        }
                        Spacer()
                        Button("Cancel") { finish(false) }
                            .keyboardShortcut(.cancelAction)
                        if preview == nil {
                            Button(client == .backup ? "Choose File…" : "Find Accounts", action: findAccounts)
                                .keyboardShortcut(.defaultAction)
                                .disabled(request != nil)
                        }
                    }
                }
                .padding(20)
                .frame(width: 500)
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.propertyList]) { result in
            switch result {
            case .success(let url): request = .mailMaven(url)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { failure = .unreadableBackup }
            }
        }
        .task(id: request) {
            guard let request else { return }
            defer { self.request = nil }
            do {
                let result = try await AccountImportPreview.load(request, catalog: source)
                guard !Task.isCancelled else { return }
                preview = result
            } catch is CancellationError {
                return
            } catch {
                failure = error as? AccountImportPreview.Failure ?? .catalog
            }
        }
    }

    private var sources: some View {
        Group {
            Text("Import Accounts").font(.title2.bold())
            Text("Choose where to look for accounts. You’ll review each one and enter its password or sign in before Sweetbriar connects.")
            Picker("Import from", selection: $client) {
                Text("MailMaven on this Mac").tag(Client.mailMaven)
                Text("MailMaven backup file").tag(Client.backup)
                Text("Apple Mail").tag(Client.appleMail)
                Text("Thunderbird on this Mac").tag(Client.thunderbird)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(request != nil)
            .onChange(of: client) { failure = nil }

            if let failure {
                Text(failure.localizedDescription).foregroundStyle(.red)
            } else if request != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Looking for accounts…")
                }
            } else {
                Group {
                    switch client {
                    case .mailMaven:
                        Text("Sweetbriar reads MailMaven’s settings backup. Messages and passwords stay in MailMaven.")
                    case .backup:
                        Text("Choose MailAccounts.plist from MailMaven’s SettingsBackup folder.")
                    case .appleMail:
                        Text("Open Mail first. macOS may ask you to allow Sweetbriar to read its account settings.")
                    case .thunderbird:
                        Text("Sweetbriar reads the default profile. Passwords stay in Thunderbird.")
                    }
                }
                .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func findAccounts() {
        failure = nil
        switch client {
        case .mailMaven:
            request = .mailMaven(URL.applicationSupportDirectory
                .appending(path: "MailMaven/SettingsBackup/MailAccounts.plist"))
        case .backup:
            choosingFile = true
        case .appleMail:
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail")
                .first(where: { $0.isFinishedLaunching && !$0.isTerminated }) else {
                failure = .mailUnavailable
                return
            }
            request = .appleMail(processID: app.processIdentifier)
        case .thunderbird:
            request = .thunderbird(profile: nil)
        }
    }

    @ViewBuilder
    private func accounts(_ preview: AccountImportPreview) -> some View {
        Text(preview.isEmpty ? "No accounts to import" : "Choose an Account")
            .font(.title2.bold())
        if !preview.isEmpty {
            List {
                ForEach(preview.accounts.indices, id: \.self) { index in
                    let account = preview.accounts[index]
                    row(account.email, name: account.displayName,
                        server: "\(account.host):\(account.port) · \(account.security == .tls ? "SSL/TLS" : "STARTTLS")") {
                        if preview.alreadyAdded(account) {
                            Text("Already in Sweetbriar").foregroundStyle(.secondary)
                        } else {
                            Button("Review…") { review = account.review(using: source) }
                                .accessibilityLabel("Review \(account.email)")
                                .disabled(!canWrite())
                        }
                    }
                }
                ForEach(preview.exchange) { account in
                    row(account.email, name: account.displayName, server: Self.name(of: account.server)) {
                        if preview.alreadyAdded(account) {
                            Text("Already in Sweetbriar").foregroundStyle(.secondary)
                        } else if account.server == .microsoft365 {
                            Button("Sign In…") {
                                connected = false
                                otherMailbox = nil
                                signIn = account
                            }
                                .accessibilityLabel("Sign in to \(account.email)")
                                .disabled(!canWrite())
                        } else {
                            Text("Can’t be added").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .listStyle(.inset)
            // Three-line rows and the list's own margins, so that up to
            // three accounts show without a scroll bar.
            .frame(height: CGFloat(min(3, preview.accounts.count + preview.exchange.count)) * 72 + 20)
        }
        if let otherMailbox {
            Text("You signed in as \(otherMailbox.address), and that mailbox is now in Sweetbriar. \(otherMailbox.imported) is still listed because the addresses differ.")
                .fixedSize(horizontal: false, vertical: true)
        }
        if preview.exchange.contains(where: { if case .own = $0.server { true } else { false } }) {
            note("Sweetbriar can’t connect to an organization’s own Exchange server. If yours offers IMAP, use File → Add IMAP Account instead.")
        }
        if preview.exchange.contains(where: { $0.server == .personal }) {
            note("Sweetbriar’s Microsoft 365 sign-in is for work and school accounts, not personal Outlook.com ones.")
        }
        if preview.skipped > 0 {
            let skipped = preview.skipped == 1 ? "Skipped one entry." : "Skipped \(preview.skipped) entries."
            note("\(skipped) \(importable) Add Proton accounts separately.")
        } else if preview.isEmpty {
            Text("Go back to try another source, or use File → Add IMAP Account to enter settings yourself.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What the chosen source can give, for the entries it couldn't.
    private var importable: String {
        switch client {
        case .mailMaven, .backup:
            "Only IMAP and Microsoft 365 accounts with complete settings can be imported."
        case .appleMail, .thunderbird:
            "Only IMAP accounts with a server name, username and email address can be imported."
        }
    }

    private static func name(of server: ImportedExchangeAccount.Server) -> String {
        switch server {
        case .microsoft365: "Microsoft 365"
        case .personal: "Outlook.com"
        case .own(let host): "Exchange · \(host)"
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(
        _ email: String, name: String, server: String, @ViewBuilder action: () -> some View
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: email)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(email)
                if !name.isEmpty && name != email {
                    Text(verbatim: name).lineLimit(1).help(name)
                }
                Text(verbatim: server)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(server)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            action()
        }
        .padding(.vertical, 4)
    }
}
