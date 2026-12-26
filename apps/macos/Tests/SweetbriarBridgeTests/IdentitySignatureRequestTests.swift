import Foundation
import Testing

@testable import SweetbriarBridge

/// The request the bridge builds for `set_identity_signature` (spec/07
/// "Identities", spec/08 "Signatures"). It needs no store: the line
/// endings and the clear rule are decided before the call.
@Suite
struct IdentitySignatureRequestTests {
    @Test func theRequestKeepsTheIdentityAndRevisionAndNormalizesLineEndings() {
        let request = IdentitySignatureRequest(
            identityId: "id-e\u{301}", expectedRevision: Int64.max,
            text: "Alex\r\nExample\rOrg\n\tindented")
        #expect(request.identityId.utf8.elementsEqual("id-e\u{301}".utf8))
        #expect(request.expectedRevision == Int64.max)
        #expect(request.signature == "Alex\nExample\nOrg\n\tindented")
    }

    @Test func blankTextClearsTheSignature() {
        for blank in ["", " ", "\n", "\r\n", "\t \n", "\u{00A0}"] {
            #expect(
                IdentitySignatureRequest.stored(blank) == nil,
                "blank: \(blank.debugDescription)")
        }
    }

    @Test func everythingElseStaysLiteralSource() {
        #expect(IdentitySignatureRequest.stored("  -- \nAlex  ") == "  -- \nAlex  ")
        #expect(IdentitySignatureRequest.stored("**Alex**") == "**Alex**")
        // The core refuses the other control characters; the request
        // passes them through so its refusal reaches the user.
        #expect(IdentitySignatureRequest.stored("a\u{0}b\u{7}") == "a\u{0}b\u{7}")
    }

    @Test func twoRequestsDifferByTheirIdentityRevisionAndText() {
        let first = IdentitySignatureRequest(identityId: "a", expectedRevision: 1, text: "One")
        let same = IdentitySignatureRequest(identityId: "a", expectedRevision: 1, text: "One")
        let otherIdentity = IdentitySignatureRequest(
            identityId: "b", expectedRevision: 1, text: "One")
        let otherRevision = IdentitySignatureRequest(
            identityId: "a", expectedRevision: 2, text: "One")
        let otherText = IdentitySignatureRequest(identityId: "a", expectedRevision: 1, text: "Two")
        #expect(first == same)
        #expect(first != otherIdentity)
        #expect(first != otherRevision)
        #expect(first != otherText)
    }
}
