import Testing
@testable import SweetbriarBridge

@Suite("A message that announces a file")
struct AttachmentMentionTests {
    @Test(arguments: [
        "The report is attached.", "Attached you'll find the plan", "I've attached two photos",
        "I am attaching the invoice", "Please see the attachment", "Please find enclosed the form",
        "Anbei der Vertrag.", "Die Rechnung ist angehängt", "Siehe im Anhang", "Beigefügt die Liste",
        "Vous trouverez ci-joint le devis", "Le plan est en pièce jointe",
    ])
    func announces(_ text: String) {
        #expect(AttachmentMention.isIn("Hello,\n\(text)\nAda", signature: nil), "\(text)")
    }

    @Test(arguments: [
        "Hello", "I'm quite attached to that dog", "Thanks for the attachment you sent",
        "The attachment style of children", "Detached house", "> The report is attached.",
        "Hello\n-- \nSee the attachment", "Look:\n---------- Forwarded message ----------\nIt is attached",
    ])
    func doesNotAnnounce(_ text: String) {
        #expect(!AttachmentMention.isIn(text, signature: nil), "\(text)")
    }

    @Test("a signature's disclaimer announces nothing")
    func signature() {
        let disclaimer = "This message and what is attached are confidential."
        #expect(AttachmentMention.isIn("Hello\n\n" + disclaimer, signature: nil))
        #expect(!AttachmentMention.isIn("Hello\n\n" + disclaimer, signature: disclaimer))
    }
}
