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

/// WebKit ends a page's process when memory is short. The message comes
/// back by itself; a body that ends it again is reported instead.
@Test(.timeLimit(.minutes(1))) @MainActor
func htmlReaderShowsABodyAgainAfterItsProcessEnds() async throws {
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket })
    let body = try htmlFixture("<html><body>Body</body></html>")
    defer { try? FileManager.default.removeItem(at: body.directory) }
    var failures: [any Error] = []
    pane.loadFailed = { _, error in failures.append(error) }
    pane.webViewWebContentProcessDidTerminate(pane.webView)
    #expect(pane.showCount == 0, "nothing was shown")

    await pane.show(body, ticket: ticket)
    try #require(await waitForHTML { !pane.webView.isHidden })
    pane.webViewWebContentProcessDidTerminate(pane.webView)
    try #require(await waitForHTML { pane.showCount == 2 && !pane.webView.isHidden })
    #expect(failures.isEmpty)

    pane.webViewWebContentProcessDidTerminate(pane.webView)
    #expect(pane.webView.isHidden)
    #expect(failures.count == 1 && failures[0] is HTMLReaderView.BodyProcessEnded)
    #expect(pane.showCount == 2)

    // Another message still shows, and has its own second chance.
    ticket = 2
    await pane.show(body, ticket: ticket)
    try #require(await waitForHTML { !pane.webView.isHidden })
    pane.webViewWebContentProcessDidTerminate(pane.webView)
    try #require(await waitForHTML { pane.showCount == 4 && !pane.webView.isHidden })
    #expect(failures.count == 1)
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

/// The rendition is a body fragment, so a body without colours of its own
/// must carry the window's own surface rather than WebKit's default white,
/// behind the body and in the overscroll area.
@Test @MainActor
func htmlReaderCanvasMatchesTheWindowSurface() throws {
    let pane = HTMLReaderView(currentTicket: { 1 })
    // The under-page color is set, so the overscroll area is not white.
    #expect(pane.webView.underPageBackgroundColor != nil)
    let style = HTMLReaderView.canvasStyle(NSApp.effectiveAppearance, paint: .adaptive)
    // The doctype comes first, so the loaded document is standards mode,
    // not quirks: a doctype anywhere else in the string would be ignored.
    #expect(style.hasPrefix("<!DOCTYPE html><style>:root{color-scheme:"))
    #expect(style.contains("html,body{background:#"))
    #expect(style.hasSuffix("</style>"))
    // The overscroll colour is the canvas: the window's surface, or the
    // white of a page.
    #expect(HTMLReaderView.canvasColor(for: .adaptive) == NSColor.windowBackgroundColor)
    #expect(HTMLReaderView.canvasColor(for: .page) == .white)
    // The default text is solved for the surface: light on the dark one.
    let dark = try #require(NSAppearance(named: .darkAqua))
    let darkStyle = HTMLReaderView.canvasStyle(dark, paint: .adaptive)
    var surface = "", text = ""
    dark.performAsCurrentDrawingAppearance {
        surface = HTMLReaderView.hex(NSColor.windowBackgroundColor)
        text = HTMLReaderView.hex(NSColor.textColor)
    }
    #expect(darkStyle.contains(":root{color-scheme:dark}"))
    #expect(darkStyle.contains("html,body{background:\(surface)}body{color:\(text);"))
    #expect(surface != text)
}

/// The body begins where the reader's header does: the pane insets it
/// already, so WebKit's default 8 px body margin adds nothing, on
/// either canvas (spec/08 "Reader", "Canvas").
@Test @MainActor
func htmlReaderBodyAddsNoMarginOfItsOwn() {
    typealias View = HTMLReaderView
    for paint in [View.CanvasPaint.adaptive, .page] {
        let style = View.canvasStyle(NSApp.effectiveAppearance, paint: paint)
        #expect(style.contains("body{color:#"), "\(paint)")
        #expect(style.contains(";margin:0;padding:0}"), "\(paint)")
    }
}

/// Only a colour, background colour or background image the sanitizer
/// kept in a `style` attribute makes a body "coloured"; borders, fonts and
/// text that merely mentions CSS don't (spec/08 "Reader", "Canvas").
@Test func htmlReaderCanvasPaintFollowsTheBodysOwnColours() {
    typealias View = HTMLReaderView
    #expect(View.canvasPaint(for: "<p>Plain</p>") == .adaptive)
    #expect(View.canvasPaint(for: #"<p style="font-size:14px;font-weight:bold;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(for: #"<td style="border-color:red;border-top-color:blue;">x</td>"#) == .adaptive)
    #expect(View.canvasPaint(for: "<p>Set color:red; in a style attribute</p>") == .adaptive)
    #expect(View.canvasPaint(for: "<p>Set your color: red and background: blue</p>") == .adaptive)
    #expect(View.canvasPaint(
        for: #"<a title="color: red > background" href="https://x.test">x</a>"#) == .adaptive)
    #expect(View.canvasPaint(for: #"<p style="font-size:14px;color:#222222;">x</p>"#) == .page)
    #expect(View.canvasPaint(for: #"<table style="background-color:#ffffff;">x</table>"#) == .page)
    #expect(View.canvasPaint(for: #"<p>a</p><div style="COLOR:red;">b</div>"#) == .page)
    #expect(View.canvasPaint(
        for: #"<td style="background-image:url(&quot;sweetbriar-cid://t/1&quot;);">x</td>"#) == .page)
}

/// Only a `style` attribute inside a tag counts. Text keeps its quotes
/// (the serializer escapes `<` and `>` there, not `"`), so prose that
/// mentions `style="` can neither fake a colour nor swallow the quote
/// that opens a real one; a value may hold `>` without ending its tag.
@Test func htmlReaderCanvasPaintReadsOnlyStyleAttributes() {
    typealias View = HTMLReaderView
    #expect(View.canvasPaint(for: #"<p>Write style="color:red" in the tag</p>"#) == .adaptive)
    #expect(View.canvasPaint(
        for: #"<p>An unclosed style=" in prose</p><p style="color:#222222;">Dark</p>"#) == .page)
    #expect(View.canvasPaint(for: #"<p title="color:red;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(for: #"<a title="a > b" style="color:red;">x</a>"#) == .page)
    #expect(View.canvasPaint(for: #"<!-- style="color:red;" --><p>x</p>"#) == .adaptive)
}

/// A colour's name inside a font family's CSS string, behind an escape
/// or in a `url(…)` is part of a value, not a declaration: the
/// serializer writes the string's quotes as `&quot;`, and a `;` inside
/// it ends nothing. A real colour after a string still counts.
@Test func htmlReaderCanvasPaintSkipsStringsAndEscapesInAStyle() {
    typealias View = HTMLReaderView
    #expect(View.canvasPaint(for: #"<p style="font-family:&quot;color:red&quot;;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(for: #"<p style="font-family:&quot;a;color:red&quot;;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(
        for: #"<p style="font-family:&quot;a\&quot;;color:red&quot;;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(
        for: #"<p style="font-family:&quot;A&amp;B;color:red&quot;;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(for: #"<p style="font-family:a\;color:red;">x</p>"#) == .adaptive)
    #expect(View.canvasPaint(
        for: #"<p style="font-family:&quot;Helvetica Neue&quot;,sans-serif;color:#222222;">x</p>"#) == .page)
}

/// An anchor without a destination is text, not a link, so it keeps
/// the body's colour on the adaptive canvas.
@Test(.timeLimit(.minutes(1))) @MainActor
func onlyAnchorsWithADestinationTakeTheLinkColour() async throws {
    let html = #"<p><a id="top">Top</a> <a href="https://example.invalid/">Site</a></p>"#
    let colours = try await computedStyle(
        html, appearance: .darkAqua,
        script: "Array.from(document.querySelectorAll('a')).map(a => getComputedStyle(a).color).join('|')")
    let parts = colours?.split(separator: "|").map(String.init) ?? []
    try #require(parts.count == 2)
    #expect(parts[0] == "rgb(255, 255, 255)")
    #expect(parts[1] != parts[0])
}

/// Shows `html` in a pane under `appearance` and answers a computed style.
@MainActor
private func computedStyle(
    _ html: String, appearance: NSAppearance.Name, script: String
) async throws -> String? {
    let pane = HTMLReaderView(currentTicket: { 1 })
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.appearance = NSAppearance(named: appearance)
    window.contentView = pane
    defer { window.close() }
    let rendition = try htmlFixture(html)
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(rendition, ticket: 1)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)
    return try await pane.webView.evaluateJavaScript(script) as? String
}

/// In Dark Mode a body with no colour of its own reads as the app's text:
/// WebKit's default black text on the dark canvas was unreadable.
@Test(.timeLimit(.minutes(1))) @MainActor
func anUncolouredBodyReadsLightOnTheDarkCanvas() async throws {
    let color = try await computedStyle(
        "<p>No colours</p>", appearance: .darkAqua,
        script: "getComputedStyle(document.querySelector('p')).color")
    #expect(color == "rgb(255, 255, 255)")
}

/// A body that sets its own text colour keeps it, on a white page in
/// either appearance, so dark text never lands on a dark canvas.
@Test(.timeLimit(.minutes(1))) @MainActor
func aColouredBodyKeepsAWhitePageInDarkMode() async throws {
    let html = #"<p style="color:#222222;">Dark text</p>"#
    let page = try await computedStyle(
        html, appearance: .darkAqua, script: "getComputedStyle(document.body).backgroundColor")
    #expect(page == "rgb(255, 255, 255)")
    let text = try await computedStyle(
        html, appearance: .darkAqua, script: "getComputedStyle(document.querySelector('p')).color")
    #expect(text == "rgb(34, 34, 34)")
}

/// The base font is the system font, not WebKit's Times; a font the
/// sender sets still wins.
@Test(.timeLimit(.minutes(1))) @MainActor
func theBaseFontIsTheSystemFontUnlessTheSenderSetsOne() async throws {
    let html = #"<p>Base</p><p style="font-family:Georgia;">Sender</p>"#
    let base = try await computedStyle(
        html, appearance: .aqua, script: "getComputedStyle(document.querySelector('p')).fontFamily")
    #expect(base?.contains("system") == true)
    let sender = try await computedStyle(
        html, appearance: .aqua,
        script: "getComputedStyle(document.querySelectorAll('p')[1]).fontFamily")
    #expect(sender == "Georgia")
}

/// The overscroll area takes the canvas the body is shown on: a body
/// with colours of its own gets its white page around it, and a body
/// with none keeps the window's surface in the appearance shown.
@Test(.timeLimit(.minutes(1))) @MainActor
func theOverscrollAreaTakesTheCanvasColour() async throws {
    let dark = try #require(NSAppearance(named: .darkAqua))
    func overscrollColour(_ html: String) async throws -> String {
        let pane = HTMLReaderView(currentTicket: { 1 })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.appearance = dark
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { window.close() }
        let rendition = try htmlFixture(html)
        defer { try? FileManager.default.removeItem(at: rendition.directory) }
        var failure: (any Error)?
        pane.loadFailed = { _, error in failure = error }
        await pane.show(rendition, ticket: 1)
        try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
        try #require(failure == nil)
        var colour = ""
        dark.performAsCurrentDrawingAppearance {
            colour = pane.webView.underPageBackgroundColor.map(HTMLReaderView.hex) ?? ""
        }
        return colour
    }
    let page = try await overscrollColour(#"<p style="color:#222222;">Dark text</p>"#)
    #expect(page == "#ffffff")
    var surface = ""
    dark.performAsCurrentDrawingAppearance { surface = HTMLReaderView.hex(NSColor.windowBackgroundColor) }
    let adaptive = try await overscrollColour("<p>No colours</p>")
    #expect(adaptive == surface)
    #expect(surface != "#ffffff")
}

/// The reader's text size is the web view's zoom (View → Bigger Text),
/// and it outlasts the canvas: the re-load a new appearance asks for,
/// and the next message, keep it.
@Test(.timeLimit(.minutes(1))) @MainActor
func theHTMLZoomOutlastsTheCanvasReload() async throws {
    var ticket: UInt64 = 1
    let pane = HTMLReaderView(currentTicket: { ticket })
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = pane
    defer { window.close() }
    let rendition = try htmlFixture("<p>Base</p>")
    defer { try? FileManager.default.removeItem(at: rendition.directory) }
    var failure: (any Error)?
    pane.loadFailed = { _, error in failure = error }
    await pane.show(rendition, ticket: ticket)
    try #require(await waitForHTML { !pane.webView.isHidden || failure != nil })
    try #require(failure == nil)

    let zoom = ReaderTextSize.zoom(for: ReaderTextSize.defaultSize * 2)
    #expect(zoom > 1)
    pane.applyTextSize(ReaderTextSize.defaultSize * 2)
    #expect(pane.zoom == zoom)
    #expect(pane.webView.pageZoom == zoom)

    // A new appearance re-loads the body with its canvas re-resolved.
    let dark = pane.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    pane.appearance = NSAppearance(named: dark ? .aqua : .darkAqua)
    try #require(await waitForHTML { pane.showCount == 2 && !pane.webView.isHidden })
    #expect(pane.webView.pageZoom == zoom)

    // So does the next message.
    ticket = 2
    await pane.show(rendition, ticket: ticket)
    #expect(pane.showCount == 3)
    #expect(pane.webView.pageZoom == zoom)
}

/// A table keeps the body's size: in quirks mode, which the fragment
/// would be without the doctype, a table restarts at 16 px.
@Test(.timeLimit(.minutes(1))) @MainActor
func tablesKeepTheBaseFontSize() async throws {
    let html = "<p>Text</p><table><tr><td>Cell</td></tr></table>"
    let paragraph = try await computedStyle(
        html, appearance: .aqua, script: "getComputedStyle(document.querySelector('p')).fontSize")
    let cell = try await computedStyle(
        html, appearance: .aqua, script: "getComputedStyle(document.querySelector('td')).fontSize")
    #expect(paragraph == "\(Int(NSFont.systemFontSize))px")
    #expect(cell == paragraph)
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

    // Marked text belongs to the input method. Find must neither search
    // its intermediate bytes nor consume the keys that commit or cancel it.
    editor.setMarkedText(
        "に", selectedRange: NSRange(location: 1, length: 0),
        replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
    #expect(editor.hasMarkedText())
    pane.findBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    #expect(!pane.findBar.performKeyEquivalent(with: try command("g")))
    #expect(!pane.findBar.control(
        pane.findBar.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(!pane.findBar.control(
        pane.findBar.field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(steps == [false, true, false])
    #expect(pane.isShowingFindBar)
    editor.unmarkText()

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

@Test(.timeLimit(.minutes(1))) @MainActor
func typingHTMLFindWaitsForAQuietPeriod() async {
    let bar = ReaderFindBar()
    var searches: [(String, Bool)] = []
    bar.onFind = { string, backwards in searches.append((string, backwards)) }
    bar.field.stringValue = "beta"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))

    #expect(searches.isEmpty, "typing must not start a WebKit find immediately")
    #expect(await waitForHTML { searches.count == 1 })
    #expect(searches.map(\.0) == ["beta"])
    #expect(searches.map(\.1) == [false])
}

private actor FindSleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var delays: [Duration] = []

    func sleep(_ delay: Duration) async {
        delays.append(delay)
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseNext() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }
}

@MainActor
private func waitForFindSleeps(_ gate: FindSleepGate, count: Int) async {
    let deadline = ContinuousClock.now + .seconds(1)
    while await gate.delays.count < count, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(1))
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func typingHTMLFindCoalescesAndImmediateNavigationCancelsPending() async {
    let gate = FindSleepGate()
    let bar = ReaderFindBar(debounce: .milliseconds(150), sleep: {
        await gate.sleep($0)
    })
    var searches: [(String, Bool)] = []
    bar.onFind = { string, backwards in searches.append((string, backwards)) }

    bar.field.stringValue = "a"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    bar.field.stringValue = "ab"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    await waitForFindSleeps(gate, count: 2)
    #expect(await gate.delays == [.milliseconds(150), .milliseconds(150)])

    await gate.releaseNext()
    await Task.yield()
    #expect(searches.isEmpty, "a superseded typing search must not run")
    await gate.releaseNext()
    #expect(await waitForHTML { searches.count == 1 })
    #expect(searches.map(\.0) == ["ab"])

    bar.field.stringValue = "abc"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    await waitForFindSleeps(gate, count: 3)
    bar.findAgain(backwards: true)
    #expect(searches.map(\.0) == ["ab", "abc"])
    #expect(searches.map(\.1) == [false, true])
    await gate.releaseNext()
    await Task.yield()
    #expect(searches.count == 2, "immediate navigation owns the pending search")
}

@Test(.timeLimit(.minutes(1))) @MainActor
func clearingAndClosingHTMLFindCancelPendingSearches() async {
    let gate = FindSleepGate()
    let bar = ReaderFindBar(debounce: .milliseconds(150), sleep: {
        await gate.sleep($0)
    })
    var searches: [String] = []
    var clears = 0
    var closes = 0
    bar.onFind = { string, _ in searches.append(string) }
    bar.onClearQuery = { clears += 1 }
    bar.onClose = { closes += 1 }

    bar.field.stringValue = "a"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    await waitForFindSleeps(gate, count: 1)
    bar.field.stringValue = ""
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    #expect(clears == 1)
    await gate.releaseNext()
    #expect(searches.isEmpty)

    bar.field.stringValue = "b"
    bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    await waitForFindSleeps(gate, count: 2)
    #expect(bar.control(
        bar.field, textView: NSTextView(),
        doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(closes == 1)
    await gate.releaseNext()
    #expect(searches.isEmpty)
}
