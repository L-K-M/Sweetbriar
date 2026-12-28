import CoreServices
import Foundation

// Read only the named properties in Mail.sdef. Never ask for a whole
// properties record. Use Mail's references rather than joining parallel
// lists by position if the user changes accounts during discovery.
enum AppleMailAccounts {
    typealias Descriptor = NSAppleEventDescriptor
    private typealias Failure = AccountImportPreview.Failure

    private enum Mail {
        static let account: OSType = 0x6d616374 // mact
        static let imap: OSType = 0x6574696d // etim
        static let iCloud: OSType = 0x65746974 // etit
    }

    private enum Property: OSType {
        case accountType = 0x61747970 // atyp
        case server = 0x686f7374 // host
        case port = 0x706f7274 // port
        case usesSSL = 0x75737373 // usss
        case login = 0x756e6d65 // unme
        case addresses = 0x656d6164 // emad
        case fullName = 0x666c6c6e // flln
        case name = 0x706e616d // pnam
    }

    static func read(
        processID: pid_t,
        send: (Descriptor) throws -> Descriptor = {
            try $0.sendEvent(options: [.waitForReply, .dontRecord], timeout: 10)
        }
    ) throws -> [ImportedImapAccount?] {
        let target = Descriptor(processIdentifier: processID)
        let end = ContinuousClock.now.advanced(by: .seconds(30))
        func get(_ object: Descriptor) throws -> Descriptor {
            // An account or property can disappear between the list
            // and the read. Only that row is unavailable in this case.
            func check(_ code: Int) throws -> Descriptor {
                switch code {
                case Int(errAENoSuchObject), Int(errAEEventNotHandled), Int(errAEIllegalIndex):
                    return .null()
                case Int(errAEEventNotPermitted), Int(errAEEventWouldRequireUserConsent):
                    throw Failure.automationDenied
                default:
                    throw Failure.mailUnavailable
                }
            }

            try Task.checkCancellation()
            guard ContinuousClock.now < end else { throw Failure.mailUnavailable }
            let event = Descriptor(
                eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(object, forKeyword: AEKeyword(keyDirectObject))
            let reply: Descriptor
            do {
                reply = try send(event)
            } catch {
                return try check((error as NSError).code)
            }
            if let number = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), number.int32Value != 0 {
                return try check(Int(number.int32Value))
            }
            guard let value = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else {
                throw Failure.mailUnavailable
            }
            return value
        }

        guard let all = Descriptor(descriptorType: OSType(typeAbsoluteOrdinal),
                                   data: Descriptor(enumCode: OSType(kAEAll)).data) else {
            throw Failure.mailUnavailable
        }
        let accounts = try get(specifier(Mail.account, in: .null(), form: formAbsolutePosition, key: all))
        guard accounts.descriptorType == typeAEList, accounts.numberOfItems <= 256 else {
            throw Failure.mailUnavailable
        }
        return try (0..<accounts.numberOfItems).map { index in
            guard let account = accounts.atIndex(index + 1), account.descriptorType == typeObjectSpecifier else {
                return nil
            }
            return try settings { property in
                try get(specifier(OSType(cProperty), in: account, form: formPropertyID,
                                  key: Descriptor(typeCode: property.rawValue)))
            }
        }
    }

    private static func settings(get: (Property) throws -> Descriptor) throws -> ImportedImapAccount? {
        let kind = try get(.accountType).enumCodeValue
        guard kind == Mail.imap || kind == Mail.iCloud else { return nil }
        let addresses = try get(.addresses)
        return try ImportedImapAccount(
            name: get(.name).stringValue ?? "", host: get(.server).stringValue ?? "",
            port: Int(get(.port).int32Value), ssl: get(.usesSSL).booleanValue,
            username: get(.login).stringValue ?? "",
            email: addresses.atIndex(1)?.stringValue ?? "", senderName: get(.fullName).stringValue ?? ""
        )
    }

    private static func specifier(_ type: OSType, in parent: Descriptor,
                                  form: Int, key: Descriptor) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: type), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(parent, forKeyword: AEKeyword(keyAEContainer))
        guard let object = record.coerce(toDescriptorType: OSType(typeObjectSpecifier)) else {
            throw Failure.mailUnavailable
        }
        return object
    }
}
