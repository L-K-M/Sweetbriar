import AppKit
import Foundation
import Network
import Testing
import WebKit
import SweetbriarBridge
@testable import Sweetbriar

@MainActor
private func waitForHTML(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
private func htmlFixture(_ html: String) throws -> HTMLRendition {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("body.html")
    try Data(html.utf8).write(to: file)
    return HTMLRendition(
        token: "test-token", htmlFile: file,
        manifest: try RenditionManifest.parse(Data(#"{"v":1,"resources":[],"links":[],"attachments":[]}"#.utf8))
    )
}

@Test @MainActor
func htmlReaderConfigurationIsPrivateAndScriptless() {
    let pane = HTMLReaderView(currentTicket: { 1 })
    let configuration = pane.webView.configuration
    #expect(!configuration.websiteDataStore.isPersistent)
    #expect(!configuration.defaultWebpagePreferences.allowsContentJavaScript)
    #expect(configuration.userContentController.userScripts.isEmpty)
    #expect(configuration.urlSchemeHandler(forURLScheme: "sweetbriar-cid") is ReaderCIDHandler)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderReusesViewAndRefusesNavigationButReportsCurrentClicks() async throws {
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket })
    let first = try htmlFixture("<html><body>First</body></html>")
    let second = try htmlFixture("<html><body>Second</body></html>")
    defer {
        try? FileManager.default.removeItem(at: first.directory)
        try? FileManager.default.removeItem(at: second.directory)
    }
    let firstURL = try #require(URL(string: "sweetbriar-cid://test-token/__body_1"))
    let secondURL = try #require(URL(string: "sweetbriar-cid://test-token/__body_2"))
    let webView = pane.webView
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(first, ticket: ticket)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)
    #expect(pane.webView.url == firstURL)
    let link = try #require(URL(string: "https://example.test/path"))
    var clicks: [URL] = []
    pane.linkActivated = { clicks.append($0) }
    func policy(
        _ url: URL, source: URL? = nil, main: Bool = true, target: Bool? = true,
        type: WKNavigationType = .other, download: Bool = false
    ) -> WKNavigationActionPolicy {
        pane.policy(
            url: url, sourceURL: source ?? firstURL, sourceIsMainFrame: main,
            targetIsMainFrame: target, type: type, shouldPerformDownload: download
        )
    }
    #expect(policy(firstURL) == .cancel) // initial body cannot be loaded twice
    for type: WKNavigationType in [.other, .reload, .backForward, .formSubmitted, .formResubmitted] {
        #expect(policy(link, type: type) == .cancel)
    }
    #expect(clicks.isEmpty)
    #expect(policy(link, type: .linkActivated) == .cancel)
    #expect(policy(link, target: nil, type: .linkActivated) == .cancel) // no new WebKit window
    #expect(clicks == [link, link])
    clicks.removeAll()
    #expect(policy(link, main: false, type: .linkActivated) == .cancel)
    #expect(policy(link, target: false, type: .linkActivated) == .cancel)
    #expect(policy(link, type: .linkActivated, download: true) == .cancel)
    #expect(policy(try #require(URL(string: "file:///tmp/secret")), type: .linkActivated) == .cancel)
    #expect(policy(try #require(URL(string: "javascript:alert(1)")), type: .linkActivated) == .cancel)
    #expect(clicks.isEmpty)
    ticket = 2
    #expect(policy(link, type: .linkActivated) == .cancel)
    #expect(clicks.isEmpty)
    await pane.show(second, ticket: ticket)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)
    #expect(pane.webView === webView)
    #expect(pane.webView.url == secondURL)
    #expect(policy(link, type: .linkActivated) == .cancel) // old source frame
    #expect(clicks.isEmpty)
    await pane.show(first, ticket: 1) // late body completion cannot clear the newer pane
    #expect(!pane.webView.isHidden)
    #expect(pane.webView.url == secondURL)
    ticket = 3
    pane.clear(ticket: ticket)
    #expect(pane.webView.isHidden)
}

/// The one shared rule list is installed once for the web view's life,
/// not again on every message.
/// `WKUserContentController` has no public read-back of its rule lists,
/// so the install count is the dedupe seam; content blocking itself is
/// covered by `readerRuleListCompilesAndBlocksHTTPResources`.
@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderInstallsItsRuleListOnce() async throws {
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket })
    let first = try htmlFixture("<html><body>First</body></html>")
    let second = try htmlFixture("<html><body>Second</body></html>")
    defer {
        try? FileManager.default.removeItem(at: first.directory)
        try? FileManager.default.removeItem(at: second.directory)
    }
    await pane.show(first, ticket: ticket)
    #expect(pane.rulesAddedCount == 1)
    ticket = 2
    await pane.show(second, ticket: ticket)
    #expect(pane.rulesAddedCount == 1)
}

private final class ConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func record() { lock.withLock { count += 1 } }
}

/// Real loopback connections observe WebKit's network process. The unblocked
/// control must connect, so ATS or a broken fixture cannot make this pass.
@Test(.timeLimit(.minutes(1))) @MainActor
func readerRuleListCompilesAndBlocksHTTPResources() async throws {
    let counter = ConnectionCounter()
    let listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { connection in
        counter.record()
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
            let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                listener.stateUpdateHandler = nil
                continuation.resume()
            case .failed(let error):
                listener.stateUpdateHandler = nil
                continuation.resume(throwing: error)
            default: break
            }
        }
        listener.start(queue: .global())
    }
    defer { listener.cancel() }
    let port = try #require(listener.port)
    let fixture = try htmlFixture("<html><body><img src='http://127.0.0.1:\(port.rawValue)/canary'></body></html>")
    defer { try? FileManager.default.removeItem(at: fixture.directory) }

    // Exercise the shipping pane, including admission of its initial body.
    let pane = HTMLReaderView(currentTicket: { 1 })
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(fixture, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)
    try await Task.sleep(for: .milliseconds(300))
    #expect(counter.value == 0)

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    let control = WKWebView(frame: .zero, configuration: configuration)
    // An ordinary http origin: under an unregistered custom scheme WebKit
    // may refuse the page's loads, and the control would prove nothing.
    control.loadHTMLString(
        try String(contentsOf: fixture.htmlFile, encoding: .utf8),
        baseURL: URL(string: "http://127.0.0.1:\(port.rawValue)/")
    )
    try #require(await waitForHTML { counter.value > 0 })
    control.stopLoading()
    pane.clear(ticket: 1)
    let firstRules = try await ReaderContentRules.compiled()
    let secondRules = try await ReaderContentRules.compiled()
    #expect(firstRules === secondRules)
}

@MainActor
// WKURLSchemeTask's callbacks are nonisolated; the mock stays main-actor confined.
private final class SchemeTask: NSObject, @preconcurrency WKURLSchemeTask {
    let request: URLRequest
    var response: URLResponse?
    var data = Data()
    var finished = false
    var error: (any Error)?
    var onResponse: (() -> Void)?
    init(_ url: URL) { request = URLRequest(url: url) }
    func didReceive(_ response: URLResponse) {
        self.response = response
        onResponse?()
    }
    func didReceive(_ data: Data) { self.data.append(data) }
    func didFinish() { finished = true }
    func didFailWithError(_ error: any Error) { self.error = error }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func cidHandlerServesManifestTypeAndFailsRevokedTasks() async throws {
    let base = try htmlFixture("<html></html>")
    defer { try? FileManager.default.removeItem(at: base.directory) }
    let bytes = Data([137, 80, 78, 71, 13, 10, 26, 10])
    try bytes.write(to: base.directory.appendingPathComponent("r1.png"))
    let manifest = try RenditionManifest.parse(Data(#"{"v":1,"resources":[{"id":"r1","file":"r1.png","media_type":"image/png","bytes":8}],"links":[],"attachments":[]}"#.utf8))
    let rendition = HTMLRendition(token: "test-token", htmlFile: base.htmlFile, manifest: manifest)
    var ticket: UInt64 = 1
    let handler = ReaderCIDHandler(currentTicket: { ticket })
    let webView = WKWebView()
    let url = try #require(URL(string: "sweetbriar-cid://test-token/r1"))
    handler.replace(with: rendition, ticket: 1)
    let valid = SchemeTask(url)
    handler.webView(webView, start: valid)
    try #require(await waitForHTML { valid.finished || valid.error != nil })
    #expect(valid.error == nil)
    #expect(valid.finished)
    #expect(valid.response?.mimeType == "image/png")
    #expect(valid.data == bytes)
    let stale = SchemeTask(url)
    handler.webView(webView, start: stale)
    ticket = 2 // no actor suspension before invalidation
    try #require(await waitForHTML { stale.error != nil })
    #expect(!stale.finished)
    #expect(stale.data.isEmpty)
    #expect(stale.response == nil)
    handler.replace(with: rendition, ticket: 2)
    let invalidatedDuringResponse = SchemeTask(url)
    invalidatedDuringResponse.onResponse = { ticket = 3 }
    handler.webView(webView, start: invalidatedDuringResponse)
    try #require(await waitForHTML { invalidatedDuringResponse.error != nil })
    #expect(invalidatedDuringResponse.data.isEmpty)
    #expect(!invalidatedDuringResponse.finished)
    handler.replace(with: rendition, ticket: 3)
    let stopped = SchemeTask(url)
    handler.webView(webView, start: stopped)
    handler.webView(webView, stop: stopped)
    handler.replace(with: nil, ticket: 4)
    #expect(stopped.error == nil) // WebKit forbids callbacks after stop
    #expect(!stopped.finished)
    #expect(stopped.data.isEmpty)
}

@Test @MainActor
func htmlReaderCompilationFailureNeverLoadsAndReportsOnlyCurrentTicket() async throws {
    let rendition = try htmlFixture("<html><body>Never shown</body></html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket }, compileRules: { throw URLError(.cannotLoadFromNetwork) })
    var failures: [UInt64] = []
    pane.ruleListUnavailable = { failures.append($0) }
    await pane.show(rendition, ticket: 1)
    #expect(failures == [1])
    #expect(pane.webView.isHidden)
    #expect(pane.webView.url == nil)
    #expect(pane.policy(
        url: rendition.htmlFile, sourceURL: nil, sourceIsMainFrame: true,
        targetIsMainFrame: true, type: .other, shouldPerformDownload: false
    ) == .cancel)
    ticket = 2
    await pane.show(rendition, ticket: 1)
    #expect(failures == [1])
    #expect(pane.webView.url == nil)
}

@Test @MainActor
func htmlReaderDropsLateRuleCompilationErrors() async throws {
    let rendition = try htmlFixture("<html>Old message</html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var ticket: UInt64 = 1
    var compilation: CheckedContinuation<WKContentRuleList, any Error>?
    let pane = HTMLReaderView(currentTicket: { ticket }, compileRules: {
        try await withCheckedThrowingContinuation { compilation = $0 }
    })
    var failures: [UInt64] = []
    pane.ruleListUnavailable = { failures.append($0) }
    let old = Task { await pane.show(rendition, ticket: 1) }
    try #require(await waitForHTML { compilation != nil })
    ticket = 2
    pane.clear(ticket: ticket)
    let pending = try #require(compilation)
    pending.resume(throwing: URLError(.cannotLoadFromNetwork))
    await old.value
    #expect(failures.isEmpty)
    #expect(pane.webView.url == nil)
    #expect(pane.webView.isHidden)
}

@Test @MainActor
func htmlReaderBodyReadErrorsAreReportedWithoutDisplayingHTML() async throws {
    let rendition = try htmlFixture("<html>Unavailable body</html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    try FileManager.default.removeItem(at: rendition.htmlFile)
    let pane = HTMLReaderView(currentTicket: { 1 })
    var failures: [UInt64] = []
    var compilationFailures: [UInt64] = []
    pane.loadFailed = { ticket, _ in failures.append(ticket) }
    pane.ruleListUnavailable = { compilationFailures.append($0) }
    await pane.show(rendition, ticket: 1)
    #expect(failures == [1])
    #expect(compilationFailures.isEmpty)
    #expect(pane.webView.isHidden)
    #expect(pane.webView.url == nil)
}

/// The rendition is a body fragment, so the canvas must carry the window's
/// own surface rather than WebKit's default white (spec/08 "Reader",
/// "Canvas and base style").
@Test @MainActor
func htmlReaderCanvasMatchesTheWindowSurface() throws {
    let pane = HTMLReaderView(currentTicket: { 1 })
    // The under-page color is set, so the overscroll area is not white.
    #expect(pane.webView.underPageBackgroundColor != nil)
    let dark = try #require(NSAppearance(named: .darkAqua))
    let style = HTMLReaderView.canvasStyle(dark, colors: RenditionColors())
    // The doctype comes first, so the loaded document is standards
    // mode, not quirks: a doctype anywhere else would be ignored.
    #expect(style.hasPrefix("<!DOCTYPE html><style>html,body{background:#"))
    #expect(style.contains(";color:#"))
    #expect(style.contains("}a:link{color:#"))
    #expect(style.hasSuffix("</style>"))
    // The default text is solved for the surface: light on the dark one.
    var surface = "", text = ""
    dark.performAsCurrentDrawingAppearance {
        surface = HTMLReaderView.hex(NSColor.windowBackgroundColor)
        text = HTMLReaderView.hex(NSColor.labelColor)
    }
    #expect(style.contains("background:\(surface);color:\(text)"))
    #expect(surface != text)
}

/// A message that sets a text colour and no background is shown on
/// white in both appearances, so its own colours stay readable; one
/// that paints a background keeps it; every rendition gets the base
/// font.
@Test @MainActor
func htmlReaderCanvasLeavesTheMessagesOwnColoursReadable() throws {
    let dark = try #require(NSAppearance(named: .darkAqua))
    let light = try #require(NSAppearance(named: .aqua))
    let colored = HTMLReaderView.canvasStyle(dark, colors: RenditionColors(color: true))
    #expect(colored.hasPrefix("<!DOCTYPE html><style>html,body{background:#ffffff}"))
    #expect(!colored.contains(";color:"))
    #expect(colored == HTMLReaderView.canvasStyle(light, colors: RenditionColors(color: true)))
    let painted = HTMLReaderView.canvasStyle(dark, colors: RenditionColors(background: true))
    #expect(!painted.contains("background"))
    #expect(painted.hasPrefix("<!DOCTYPE html><style>body{font-family:"))
    for style in [colored, painted] {
        #expect(style.contains("font-size:13px"))
        #expect(style.contains("line-height:1.4"))
        #expect(style.hasSuffix("</style>"))
    }
    #expect(HTMLReaderView.canvasColor(RenditionColors(color: true)) == .white)
    #expect(HTMLReaderView.canvasColor(RenditionColors(background: true)) == nil)
    #expect(HTMLReaderView.canvasColor(RenditionColors()) != nil)
}

/// The canvas rule reads the rendition's own attributes, never its
/// prose: a background wins over a colour, and a kept `style` is the
/// only place a colour counts.
@Test @MainActor
func htmlReaderReadsColorsFromAttributesOnly() {
    #expect(HTMLReaderView.renditionColors(in: "<p>Hello</p>") == RenditionColors())
    #expect(HTMLReaderView.renditionColors(in: "<p>Set your color: red and background: blue</p>")
        == RenditionColors())
    #expect(HTMLReaderView.renditionColors(in: "<p style=\"color:#222\">x</p>")
        == RenditionColors(color: true))
    #expect(HTMLReaderView.renditionColors(in: "<P STYLE='COLOR: #222'>x</P>")
        == RenditionColors(color: true))
    #expect(HTMLReaderView.renditionColors(in: "<td bgcolor=\"#ffffff\">x</td>")
        == RenditionColors(background: true))
    #expect(HTMLReaderView.renditionColors(in: "<td style=\"background-color:#fff;color:#333\">")
        == RenditionColors(background: true))
    #expect(HTMLReaderView.renditionColors(in: "<td style=\"color:#333;background:#fff\">")
        == RenditionColors(background: true))
    #expect(HTMLReaderView.renditionColors(in: "<a title=\"color: red > background\" href=\"https://x.test\">")
        == RenditionColors())
    #expect(HTMLReaderView.renditionColors(in: "<p style=color:red>x</p>")
        == RenditionColors(color: true))
    #expect(HTMLReaderView.renditionColors(in: "<p style=\"font-size:12px\">x</p>")
        == RenditionColors())
}

/// A shown rendition that sets a colour and no background carries a
/// white canvas into the overscroll area too.
@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderShowsAColoredMessageOnAWhiteCanvas() async throws {
    let pane = HTMLReaderView(currentTicket: { 1 })
    let rendition = try htmlFixture("<p style=\"color:#222\">Dark text</p>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    await pane.show(rendition, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden })
    let canvas = try #require(pane.webView.underPageBackgroundColor)
    #expect(HTMLReaderView.hex(canvas) == "#ffffff")
}

/// Edit → Find reaches an HTML body (spec/08 "Reader"): WKWebView answers
/// none of the find actions, so the view shows its own bar and runs
/// WebKit's find, says when nothing matched, and refuses Replace.
@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderFindsInTheBodyThroughEditFind() async throws {
    let pane = HTMLReaderView(currentTicket: { 1 })
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView = pane
    defer { window.close() }
    let rendition = try htmlFixture("<html><body><p>Alpha beta gamma.</p><p>Beta again.</p></body></html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(rendition, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)

    func item(_ action: NSFindPanelAction) -> NSMenuItem {
        let item = NSMenuItem(
            title: "", action: #selector(HTMLReaderView.performFindPanelAction(_:)), keyEquivalent: "")
        item.tag = Int(action.rawValue)
        return item
    }
    #expect(!pane.webView.responds(to: #selector(NSTextView.performFindPanelAction(_:))),
            "the action travels past the web view to the reader")
    #expect(pane.validateMenuItem(item(.showFindPanel)))
    #expect(pane.validateMenuItem(item(.next)))
    #expect(!pane.validateMenuItem(item(.setFindString)))
    let replace = NSMenuItem(
        title: "", action: #selector(HTMLReaderView.performFindPanelAction(_:)), keyEquivalent: "")
    replace.tag = Int(NSTextFinder.Action.showReplaceInterface.rawValue)
    #expect(!pane.validateMenuItem(replace), "a read-only body has nothing to replace")

    pane.performFindPanelAction(item(.showFindPanel))
    #expect(pane.isShowingFindBar)

    pane.find("beta", backwards: false)
    #expect(await waitForHTML { pane.lastFindFound == true })
    #expect(pane.findBar.statusText.isEmpty)

    pane.find("absent-word", backwards: false)
    #expect(await waitForHTML { pane.lastFindFound == false })
    #expect(pane.findBar.statusText == "Not found")

    pane.hideFindBar()
    #expect(!pane.isShowingFindBar)
    #expect(pane.findBar.statusText.isEmpty)

    // Find Next with an empty bar opens it rather than doing nothing.
    pane.performFindPanelAction(item(.next))
    #expect(pane.isShowingFindBar)
}

/// The HTML find bar's own keys (spec/08 "Reader"): while its field has
/// the keyboard, ⌘G and ⇧⌘G step the body's matches rather than the
/// field editor's text, Return and Shift-Return step, Escape closes,
/// and a hidden pane gives the keyboard up.
@Test(.timeLimit(.minutes(1))) @MainActor
func htmlFindBarKeysStepTheBodyAndAHiddenPaneLetsGo() async throws {
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket })
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.contentView = pane
    defer { window.close() }
    let rendition = try htmlFixture("<html><body><p>Alpha beta gamma.</p><p>Beta again.</p></body></html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(rendition, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)

    var steps: [Bool] = []
    let find = try #require(pane.findBar.onFind)
    pane.findBar.onFind = { string, backwards in
        steps.append(backwards)
        find(string, backwards)
    }
    pane.showFindBar()
    let editor = try #require(pane.findBar.field.currentEditor() as? NSTextView)
    #expect(window.firstResponder === editor)
    editor.insertText("beta", replacementRange: NSRange(location: 0, length: 0))
    #expect(await waitForHTML { pane.lastFindFound == true })
    steps.removeAll()

    func command(_ key: String, shift: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : [.command],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: shift ? key.uppercased() : key, charactersIgnoringModifiers: shift ? key.uppercased() : key,
            isARepeat: false, keyCode: key == "g" ? 5 : 3))
    }
    #expect(pane.findBar.performKeyEquivalent(with: try command("g")))
    #expect(pane.findBar.performKeyEquivalent(with: try command("g", shift: true)))
    #expect(pane.findBar.control(
        pane.findBar.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(steps == [false, true, false], "⌘G, ⇧⌘G and Return step the body")

    // ⌘F with the field focused selects its text rather than reaching
    // the field editor's own find.
    #expect(pane.findBar.performKeyEquivalent(with: try command("f")))
    #expect(editor.selectedRange() == NSRange(location: 0, length: 4))

    // A new message keeps the bar open and clears the old result.
    find("absent", false)
    #expect(await waitForHTML { pane.lastFindFound == false })
    #expect(!pane.findBar.statusText.isEmpty)
    ticket = 2
    pane.clear(ticket: ticket)
    #expect(pane.isShowingFindBar)
    #expect(pane.findBar.statusText.isEmpty)
    #expect(pane.lastFindFound == nil)

    // Hiding the pane (Reading View, Message Source) lets go of the
    // keyboard instead of keeping it in an invisible field.
    pane.isHidden = true
    #expect(window.firstResponder !== editor)
    pane.isHidden = false

    // Escape closes the bar.
    pane.showFindBar()
    let again = try #require(pane.findBar.field.currentEditor() as? NSTextView)
    #expect(pane.findBar.control(
        pane.findBar.field, textView: again, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(!pane.isShowingFindBar)
}

@Test(.timeLimit(.minutes(1))) @MainActor
func clearingHTMLFindIgnoresAnOutstandingResult() async throws {
    let pane = HTMLReaderView(currentTicket: { 1 })
    let rendition = try htmlFixture("<html><body>First message</body></html>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    await pane.show(rendition, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden })

    func waitForFindRequest() async throws {
        // A later WebKit request completes after the result we just invalidated.
        _ = try await pane.webView.find("First", configuration: WKFindConfiguration())
    }

    pane.showFindBar()
    pane.findBar.field.stringValue = "absent"
    pane.find("absent", backwards: false)
    pane.findBar.field.stringValue = ""
    pane.findBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    try await waitForFindRequest()
    #expect(pane.lastFindFound == nil)
    #expect(pane.findBar.statusText.isEmpty)

    pane.find("absent", backwards: false)
    pane.hideFindBar()
    try await waitForFindRequest()
    #expect(pane.lastFindFound == nil)
    #expect(pane.findBar.statusText.isEmpty)

    pane.showFindBar()
    pane.find("absent", backwards: false)
    pane.clear(ticket: 1)
    try await waitForFindRequest()
    #expect(pane.lastFindFound == nil)
    #expect(pane.findBar.statusText.isEmpty)
}
