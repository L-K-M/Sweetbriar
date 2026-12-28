import Foundation
import Testing
@testable import SweetbriarBridge

private func found(_ text: String) -> [String] {
    PlainTextLinks.find(in: text).map { (text as NSString).substring(with: $0.range) }
}

@Suite("Links in plain text")
struct PlainTextLinksTests {
    @Test("an address written out is a link")
    func writtenOut() {
        #expect(found("See https://example.org/a?id=4&b=c today") == ["https://example.org/a?id=4&b=c"])
        #expect(found("<HTTP://example.org>") == ["HTTP://example.org"])
        #expect(found("mailto:ada@example.org") == ["mailto:ada@example.org"])
    }

    @Test("nothing is guessed to be a link")
    func notGuessed() {
        for text in [
            "example.org", "www.example.org", "ada@example.org", "report.zip", "https://", "https:///a",
            "mailto:", "mailto:nobody", "javascript:alert(1)", "file:///etc/hosts", "xhttps://example.org",
        ] {
            #expect(found(text).isEmpty, "\(text)")
        }
    }

    @Test("the sentence keeps its punctuation")
    func punctuation() {
        #expect(found("Go to https://example.org/a.") == ["https://example.org/a"])
        #expect(found("(see https://example.org/a)") == ["https://example.org/a"])
        #expect(found("https://example.org/a_(b), then") == ["https://example.org/a_(b)"])
        #expect(found("\"https://example.org\"?!") == ["https://example.org"])
        #expect(found("“https://example.org/x”") == ["https://example.org/x"])
    }

    /// What follows would be read differently by the reader and a browser.
    @Test("a backslash or an invisible character ends an address")
    func deceptive() {
        #expect(found("https://good.example\\@evil.example") == ["https://good.example"])
        #expect(found("https://good.example/\u{202E}gpj.exe") == ["https://good.example/"])
        #expect(found("https://good.example\u{200B}.evil.example") == ["https://good.example"])
    }

    @Test("ranges count UTF-16, as the text view does")
    func ranges() {
        let text = "👩‍👩‍👧 größer: https://example.org\r\nnext https://example.net"
        #expect(found(text) == ["https://example.org", "https://example.net"])
    }

    @Test("a long run of brackets takes no time", .timeLimit(.minutes(1)))
    func bracketRun() {
        let brackets = String(repeating: ")", count: 200_000)
        let links = PlainTextLinks.find(in: "https://example.org/" + brackets)
        #expect(links.map(\.url.absoluteString) == ["https://example.org/"])
    }

    @Test("a message has a bounded number of links")
    func bounded() {
        let text = String(repeating: "https://example.org ", count: PlainTextLinks.limit + 5)
        #expect(PlainTextLinks.find(in: text).count == PlainTextLinks.limit)
    }

    @Test("an address warns about what it hides")
    func warnings() throws {
        func decide(_ text: String) throws -> ReaderLinkDecision {
            ReaderLinkDecision.decide(writtenOut: try #require(URL(string: text)))
        }
        for text in ["https://example.org/1", "https://1.example.org", "mailto:ada@example.org"] {
            #expect(try decide(text) == .open(try #require(URL(string: text))), "\(text)")
        }
        for text in ["http://192.0.2.1/", "http://[2001:db8::1]/", "http://3221225985/", "http://0xc0.0x2/"] {
            guard case .confirm(_, let reasons) = try decide(text) else {
                Issue.record("\(text) opened without a warning")
                continue
            }
            #expect(reasons == ["The destination uses an IP address instead of a domain name."])
        }
        guard case .confirm(_, let reasons) = try decide("https://bank.example@evil.example/") else {
            Issue.record("user information opened without a warning")
            return
        }
        #expect(reasons == ["The destination contains user information before the host name."])
        #expect(try decide("file:///etc/hosts") == .refuse)
    }
}
