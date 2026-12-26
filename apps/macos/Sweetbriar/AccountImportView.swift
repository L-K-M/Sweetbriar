import AppKit
import SwiftUI
import SweetbriarBridge
import UniformTypeIdentifiers

/// Source → preview → the normal setup form, all in the same sheet.
struct AccountImportView: View {
    let source: any ImapAccountSetupSource & ComposeCatalogSource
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
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    if let preview {
                        accounts(preview)
                    } else {
                        sources
                    }
                    HStack {
                        if preview != nil {
                            Button("Back") { self.preview = nil }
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
            Text("Choose where to look for IMAP settings. You’ll review each account and enter its password before Sweetbriar connects.")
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
        Text(preview.accounts.isEmpty ? "No IMAP accounts found" : "Choose an Account")
            .font(.title2.bold())
        if !preview.accounts.isEmpty {
            List(preview.accounts.indices, id: \.self) { index in
                let account = preview.accounts[index]
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: account.email).fontWeight(.medium)
                        if !account.displayName.isEmpty && account.displayName != account.email {
                            Text(verbatim: account.displayName)
                        }
                        Text(verbatim: "\(account.host):\(account.port) · \(account.security == .tls ? "SSL/TLS" : "STARTTLS")")
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    Spacer()
                    if preview.alreadyAdded(account) {
                        Text("Already in Sweetbriar").foregroundStyle(.secondary)
                    } else {
                        Button("Review…") { review = account.review(using: source) }
                            .accessibilityLabel("Review \(account.email)")
                            .disabled(!canWrite())
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
            .frame(height: CGFloat(min(3, preview.accounts.count)) * 82)
        }
        if preview.skipped > 0 {
            let skipped = preview.skipped == 1 ? "Skipped one entry." : "Skipped \(preview.skipped) entries."
            Text("\(skipped) Only IMAP accounts with a server name, username and email address can be imported. Add Proton accounts separately.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if preview.accounts.isEmpty {
            Text("Go back to try another source, or use File → Add IMAP Account to enter settings yourself.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
