// MailMaven 1.3's SettingsBackup/MailAccounts.plist. Decode only the
// fields used by the form, ignoring opaque account properties and secrets.
import Foundation

enum MailMavenBackup {
    private typealias Failure = AccountImportPreview.Failure
    private static let maxBytes = 4 * 1024 * 1024

    static func read(_ url: URL) throws -> [ImportedImapAccount?] {
        guard url.isFileURL, url.pathExtension.lowercased() == "plist" else {
            throw Failure.invalidBackup
        }
        // Check the opened file. A named pipe must not hold up discovery.
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.unreadableBackup }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure.unreadableBackup
        }
        guard info.st_size <= maxBytes else { throw Failure.tooLarge }
        guard let bytes = try? file.read(upToCount: maxBytes + 1) else {
            throw Failure.unreadableBackup
        }
        guard bytes.count <= maxBytes else { throw Failure.tooLarge }
        do {
            return try PropertyListDecoder().decode(Backup.self, from: bytes).rows
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.invalidBackup
        }
    }

    private struct Backup: Decodable {
        enum Keys: CodingKey { case accounts }
        var rows: [ImportedImapAccount?] = []

        init(from decoder: any Decoder) throws {
            let root = try decoder.container(keyedBy: Keys.self)
            var accounts = try root.nestedUnkeyedContainer(forKey: .accounts)
            while !accounts.isAtEnd {
                guard rows.count < 256 else { throw Failure.tooLarge }
                // Advance even for a broken row so it cannot hide later accounts.
                let row = try accounts.superDecoder()
                rows.append((try? Account(from: row))?.settings)
            }
        }
    }

    private struct Account: Decodable {
        struct Address: Decodable {
            let address: String
            let address_comment: String?
        }

        // The form uses one identity. Ignore the rest of the list, even
        // if an alias has a different shape from the primary address.
        struct Addresses: Decodable {
            let first: Address?

            init(from decoder: any Decoder) throws {
                var list = try decoder.unkeyedContainer()
                first = list.isAtEnd ? nil : try list.decode(Address.self)
            }
        }

        let type: Int
        let name: String?
        let hostname: String
        let port_number: Int
        let ssl: Bool
        let login_name: String
        let email_address_list: Addresses?

        var settings: ImportedImapAccount? {
            // MailMaven's IMAP, Gmail IMAP and iCloud account classes.
            guard [0, 1, 6].contains(type) else { return nil }
            let first = email_address_list?.first
            return ImportedImapAccount(
                name: name ?? "", host: hostname, port: port_number, ssl: ssl,
                username: login_name, email: first?.address ?? "",
                senderName: first?.address_comment ?? ""
            )
        }
    }
}
