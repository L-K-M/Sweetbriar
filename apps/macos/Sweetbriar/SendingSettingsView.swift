import SweetbriarBridge
import SwiftUI

/// Settings → Sending safety (spec/08 "Settings"; spec/02 "Sending"):
/// the registered Undo Send delay. Only that setting exists; there is no
/// cross-account or always-choose-identity key to register here (spec/02).
struct SendingSettingsView: View {
    let model: SendSafetySettingsModel
    /// The recipient check's allowances (spec/08); nil hides the list.
    var allowances: RecipientAllowancesModel? = nil
    /// Whether Sweetbriar is the Mac's default mail app (spec/08 "mailto
    /// links"); nil hides the row.
    var defaultMailApp: DefaultMailAppModel? = nil
    /// The signature editor (spec/08 "Signatures"); nil hides the section.
    var signatures: SignatureSettingsModel? = nil
    /// Write admission, as the other Settings editors have: a read-only
    /// archive or a retired editor saves nothing.
    var editor: ArchiveWriteTasks
    var editorRevision: UInt64
    var canWrite: Bool = true
    @State private var admissionError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Sending safety").font(.title2.bold())
                Text("Undo Send holds a message before it leaves, so you can cancel it.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Undo send delay").font(.headline)
                    Picker(
                        "Undo send delay",
                        selection: Binding(
                            get: { model.undoSeconds ?? SendSafety.fallbackUndoSeconds },
                            set: { value in Task { await model.setUndoSeconds(value) } }
                        )
                    ) {
                        ForEach(SendSafety.undoSecondsChoices, id: \.self) { seconds in
                            Text("\(seconds) seconds").tag(seconds)
                        }
                    }
                    .disabled(model.isLoading || model.isSaving || model.undoSeconds == nil)
                    .accessibilityIdentifier("sendingUndoDelay")
                    Text("How long Undo Send waits before the message is queued: \(Self.choicesText).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if model.isLoading { ProgressView("Loading sending settings…") }
                    if model.isSaving { ProgressView("Saving sending settings…") }
                    if let error = model.lastError {
                        Text(error.localizedDescription)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("sendingSettingsError")
                        if model.undoSeconds == nil, !model.isLoading {
                            Button("Retry") { Task { await model.load() } }
                                .accessibilityIdentifier("sendingSettingsRetry")
                        }
                    }
                }
                if let allowances { allowanceList(allowances) }
                if let defaultMailApp { defaultMailAppRow(defaultMailApp) }
                if let signatures { signatureSection(signatures) }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task {
            await model.load()
            await allowances?.load()
            defaultMailApp?.refresh()
            await signatures?.load()
        }
        .accessibilityIdentifier("sendingSettings")
    }

    /// Which app opens `mailto:` links, and the one click that asks
    /// macOS to make it Sweetbriar. Nothing else sets the default.
    @ViewBuilder
    private func defaultMailAppRow(_ model: DefaultMailAppModel) -> some View {
        Divider()
        Text("Default mail app").font(.headline)
        if let isDefault = model.isDefault {
            Text(isDefault ? "Sweetbriar opens email links." : "Another app opens email links.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("defaultMailAppState")
        }
        Button("Use Sweetbriar for Email Links") {
            Task { await model.useSweetbriar() }
        }
        .disabled(model.isDefault == true || model.isSetting)
        .accessibilityIdentifier("sendingUseDefaultMailApp")
        if let failure = model.failure {
            Text(failure)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("defaultMailAppError")
        }
    }

    /// Addresses allowed despite the recipient check, by account, each
    /// with Remove (spec/08 "Recipient check").
    @ViewBuilder
    private func allowanceList(_ allowances: RecipientAllowancesModel) -> some View {
        Divider()
        Text("Allowed recipients").font(.headline)
        Text("Sweetbriar blocks sending to an address that has written only to your other accounts. These addresses are allowed anyway.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if allowances.showsEmptyState {
            Text("No allowed recipients.").foregroundStyle(.secondary)
        }
        ForEach(allowances.groups, id: \.accountId) { group in
            Text(group.accountName).font(.subheadline.bold())
            ForEach(group.allowances, id: \.address) { allowance in
                HStack {
                    Text(allowance.address)
                    Spacer()
                    Button("Remove") { Task { await allowances.remove(allowance) } }
                        .disabled(allowances.removing != nil)
                        .accessibilityLabel("Remove \(allowance.address) for \(group.accountName)")
                }
            }
        }
        if let error = allowances.error {
            Text(error).foregroundStyle(.red).accessibilityIdentifier("allowancesError")
        }
    }

    /// One sending identity's signature source (spec/08 "Signatures"):
    /// the address picker when there is more than one, the plain source
    /// editor, Save and the short status.
    @ViewBuilder
    private func signatureSection(_ signatures: SignatureSettingsModel) -> some View {
        Divider()
        Text("Signature").font(.headline)
        if let loadError = signatures.loadError {
            Text(loadError).foregroundStyle(.red)
                .accessibilityIdentifier("signatureLoadError")
            Button("Retry") { Task { await signatures.load() } }
                .disabled(signatures.isLoading)
        }
        if signatures.isLoading && signatures.identities.isEmpty {
            ProgressView("Loading sending addresses…")
        } else if signatures.showsEmptyState {
            Text("No sending addresses.").foregroundStyle(.secondary)
        } else if let identity = signatures.selected {
            if signatures.identities.count > 1 {
                Picker(
                    "Address",
                    selection: Binding(
                        get: { signatures.selectedIdentityId },
                        set: { signatures.select($0) }
                    )
                ) {
                    ForEach(signatures.identities, id: \.identityId) { choice in
                        Text(choice.email).tag(Optional(choice.identityId))
                    }
                }
                .accessibilityIdentifier("signatureAddress")
            }
            TextEditor(
                text: Binding(
                    get: { signatures.text(for: identity.identityId) },
                    set: { signatures.setText($0, for: identity.identityId) }
                )
            )
            .font(.system(.body))
            .frame(minHeight: 120)
            .border(.separator)
            .accessibilityLabel("Signature for \(identity.email)")
            .accessibilityIdentifier("signatureText")
            HStack(spacing: 8) {
                Button("Save") { run { await signatures.save(identityId: identity.identityId) } }
                    .disabled(
                        !canWrite || signatures.isSaving
                            || !signatures.isDirty(identity.identityId)
                    )
                    .accessibilityIdentifier("signatureSave")
                if signatures.isSaving { ProgressView() }
            }
            if let status = signatures.status {
                Text(status).foregroundStyle(.secondary)
                    .accessibilityIdentifier("signatureStatus")
            }
            if let saveError = signatures.saveError {
                Text(saveError).foregroundStyle(.red)
                    .accessibilityIdentifier("signatureError")
            }
            if let admissionError {
                Text(admissionError).foregroundStyle(.red)
                    .accessibilityIdentifier("signatureAdmissionError")
            }
        }
    }

    /// One write through the window's editor, so a restore or a
    /// read-only archive cannot be written against.
    private func run(_ work: @escaping @MainActor () async -> Void) {
        guard canWrite else {
            admissionError = "The archive is not writable. Check Backups for its status."
            return
        }
        admissionError = nil
        if !editor.run(revision: editorRevision, work) {
            admissionError = "The archive changed. Reopen Settings before making changes."
        }
    }

    /// The registered choices as the help text lists them: "5, 7, 10, 20 or 30 seconds".
    private static var choicesText: String {
        let choices = SendSafety.undoSecondsChoices.map(String.init)
        guard let last = choices.last else { return "" }
        let head = choices.dropLast().joined(separator: ", ")
        return (head.isEmpty ? last : "\(head) or \(last)") + " seconds"
    }
}
