import AppKit
import WebKit
import SweetbriarBridge

/// A process-wide compilation, including a cached failure. No pane can load
/// HTML until it has installed this independent network barrier.
@MainActor
enum ReaderContentRules {
    static let source = #"""
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^sweetbriar-cid:"},"action":{"type":"ignore-previous-rules"}}]
    """#
    private static var compilation: Task<WKContentRuleList, Error>?

    static func compiled() async throws -> WKContentRuleList {
        if let compilation { return try await compilation.value }
        let task = Task { @MainActor in
            guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "SweetbriarReader-v1", encodedContentRuleList: source
            ) else { throw URLError(.cannotLoadFromNetwork) }
            return rules
        }
        compilation = task
        return try await task.value
    }
}

@MainActor
final class ReaderCIDHandler: NSObject, WKURLSchemeHandler {
    private struct Pending {
        let task: any WKURLSchemeTask
        let ticket: UInt64
    }
    private var pending: [ObjectIdentifier: Pending] = [:]
    private var resolver: CIDResourceResolver?
    private var ticket: UInt64 = 0
    private let currentTicket: () -> UInt64
    private let readResource: @Sendable (URL) async throws -> Data

    /// `readResource` is the generation tests' deterministic read seam;
    /// shipping callers take the file-read default.
    init(
        currentTicket: @escaping () -> UInt64,
        readResource: @escaping @Sendable (URL) async throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.currentTicket = currentTicket
        self.readResource = readResource
    }

    func replace(with rendition: HTMLRendition?, ticket: UInt64) {
        // Revoke before answering anything: a callback can reenter WebKit.
        let obsolete = pending.values
        pending.removeAll()
        self.ticket = ticket
        resolver = rendition.map { CIDResourceResolver(rendition: $0, ticket: ticket) }
        for item in obsolete { item.task.didFailWithError(URLError(.cancelled)) }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        start(urlSchemeTask)
    }

    /// The task handle lets qualification await the entire late completion.
    @discardableResult
    func start(_ urlSchemeTask: any WKURLSchemeTask) -> Task<Void, Never>? {
        guard let url = urlSchemeTask.request.url,
              let resource = resolver?.resolve(url, currentTicket: currentTicket()) else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return nil
        }
        let id = ObjectIdentifier(urlSchemeTask)
        let requestedTicket = ticket
        pending[id] = Pending(task: urlSchemeTask, ticket: requestedTicket)
        let readResource = self.readResource
        return Task { @MainActor [weak self] in
            let result: Result<Data, any Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try await readResource(resource.fileURL))
                } catch {
                    return .failure(error)
                }
            }.value
            // Retain task identity across I/O, even if WebKit stops it meanwhile.
            guard let self, let item = self.pending[id], item.task === urlSchemeTask else { return }
            guard self.activeTask(id) != nil else { return }
            switch result {
            case .success(let data):
                let response = URLResponse(
                    url: url, mimeType: resource.mediaType,
                    expectedContentLength: data.count, textEncodingName: nil
                )
                item.task.didReceive(response)
                guard self.activeTask(id) != nil else { return }
                item.task.didReceive(data)
                guard self.activeTask(id) != nil else { return }
                self.pending.removeValue(forKey: id)
                item.task.didFinish()
            case .failure(let error):
                self.pending.removeValue(forKey: id)
                item.task.didFailWithError(error)
            }
        }
    }

    private func activeTask(_ id: ObjectIdentifier) -> Pending? {
        guard let item = pending[id] else { return nil }
        guard item.ticket == ticket, item.ticket == currentTicket() else {
            pending.removeValue(forKey: id)
            item.task.didFailWithError(URLError(.cancelled))
            return nil
        }
        return item
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }
}

/// The caller supplies the model's live ticket so invalidation is
/// effective even before the next show.
@MainActor
final class HTMLReaderView: NSView, WKNavigationDelegate, WKUIDelegate {
    /// Created once in `init` and never replaced, so its configuration's
    /// content controller lives as long as this view and needs the rule
    /// list installed only once.
    let webView: WKWebView
    private let cidHandler: ReaderCIDHandler
    private let currentTicket: () -> UInt64
    private var ticket: UInt64 = 0
    // A rendition toggle can revoke HTML without changing the model ticket.
    private var preparation: UInt64 = 0
    private var bodyURL: URL?
    private var initialNavigationPending = false
    private var navigation: WKNavigation?
    /// The rendition the web view currently holds, so an appearance
    /// change can re-load it with the re-resolved canvas color.
    private var currentRendition: HTMLRendition?
    private let compileRules: @MainActor () async throws -> WKContentRuleList
    /// How many rule lists were installed. The rules never change, so a
    /// web view installs them once; tests assert it.
    private(set) var rulesAddedCount = 0
    /// How many renditions were shown; tests assert a metadata write
    /// does not re-show an unchanged body.
    private(set) var showCount = 0

    /// Edit → Find's bar for this body; WebKit runs the search.
    let findBar = ReaderFindBar()
    /// Whether the last search found a match; nil before any.
    private(set) var lastFindFound: Bool?
    private var findRequest: UInt64 = 0
    private var webViewTop: NSLayoutConstraint!
    private var webViewBelowFindBar: NSLayoutConstraint!

    var linkActivated: ((URL) -> Void)?
    var ruleListUnavailable: ((UInt64) -> Void)?
    var loadFailed: ((UInt64, any Error) -> Void)?
    /// The body for `ticket` is on screen: its navigation finished.
    var didShowBody: ((UInt64) -> Void)?

    init(
        currentTicket: @escaping () -> UInt64,
        readResource: @escaping @Sendable (URL) async throws -> Data = { try Data(contentsOf: $0) },
        compileRules: @escaping @MainActor () async throws -> WKContentRuleList = { try await ReaderContentRules.compiled() }
    ) {
        self.currentTicket = currentTicket
        self.compileRules = compileRules
        cidHandler = ReaderCIDHandler(currentTicket: currentTicket, readResource: readResource)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController = WKUserContentController() // no scripts
        configuration.setURLSchemeHandler(cidHandler, forURLScheme: "sweetbriar-cid")
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        // The rendition is a body fragment, so a message that sets no
        // background would paint WebKit's default white canvas. The
        // under-page color carries the window's surface into the overscroll
        // area; the loaded style carries it behind the body itself.
        webView.underPageBackgroundColor = NSColor.windowBackgroundColor
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isHidden = true
        addSubview(webView)
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        addSubview(findBar)
        webViewTop = webView.topAnchor.constraint(equalTo: topAnchor)
        webViewBelowFindBar = webView.topAnchor.constraint(equalTo: findBar.bottomAnchor)
        NSLayoutConstraint.activate([
            findBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            findBar.topAnchor.constraint(equalTo: topAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webViewTop,
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        findBar.onFind = { [weak self] string, backwards in self?.find(string, backwards: backwards) }
        findBar.onClearQuery = { [weak self] in self?.clearFindResult() }
        findBar.onClose = { [weak self] in self?.hideFindBar() }
    }

    required init?(coder: NSCoder) { fatalError("HTMLReaderView is built in code") }

    /// Re-resolve the canvas when Dark Mode or Increase Contrast changes.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            webView.underPageBackgroundColor = NSColor.windowBackgroundColor
        }
        // The loaded style has the old color baked in; re-load the body.
        let rendition = currentRendition
        let ticket = ticket
        guard let rendition, ticket == currentTicket() else { return }
        Task { @MainActor in await self.show(rendition, ticket: ticket) }
    }

    /// The zoom the message's own layout is shown at, so the reader's
    /// text size reaches HTML mail too (View → Bigger Text, ⌘+).
    private var textZoom: CGFloat = 1

    /// Show the message at `size`: the reader's text size, in points.
    /// The message keeps its own layout; the zoom scales it, as a
    /// browser's zoom does.
    func applyTextSize(_ size: CGFloat) {
        let zoom = ReaderTextSize.zoom(for: size)
        guard zoom != textZoom else { return }
        textZoom = zoom
        webView.pageZoom = zoom
    }

    /// The zoom the message is shown at.
    var zoom: CGFloat { textZoom }

    func clear(ticket: UInt64) {
        guard ticket == currentTicket() else { return }
        self.ticket = ticket
        preparation += 1
        bodyURL = nil
        navigation = nil
        initialNavigationPending = false
        currentRendition = nil
        webView.isHidden = true
        webView.stopLoading()
        cidHandler.replace(with: nil, ticket: ticket)
        // The bar stays open across messages, as Safari's does across
        // pages; the last result belonged to the old body.
        clearFindResult()
    }

    func show(_ rendition: HTMLRendition, ticket: UInt64) async {
        guard ticket == currentTicket() else { return }
        clear(ticket: ticket)
        let preparation = self.preparation
        let rules: WKContentRuleList
        do {
            rules = try await compileRules()
        } catch {
            guard isPreparing(preparation, ticket: ticket) else { return }
            ruleListUnavailable?(ticket)
            return
        }
        guard isPreparing(preparation, ticket: ticket) else { return }
        do {
            let html = try await Task.detached(priority: .userInitiated) {
                String(decoding: try Data(contentsOf: rendition.htmlFile), as: UTF8.self)
            }.value
            guard isPreparing(preparation, ticket: ticket) else { return }
            currentRendition = rendition
            let styled = Self.canvasStyle(effectiveAppearance) + html
            // Substitute data needs no file: exemption or WebKit file access.
            // The base is unique per selection; the body is supplied directly.
            var base = URLComponents()
            base.scheme = "sweetbriar-cid"
            base.host = rendition.token
            base.path = "/__body_\(ticket)"
            guard let url = base.url else { throw URLError(.badURL) }
            if rulesAddedCount == 0 {
                webView.configuration.userContentController.add(rules)
                rulesAddedCount += 1
            }
            cidHandler.replace(with: rendition, ticket: ticket)
            bodyURL = url
            initialNavigationPending = true
            navigation = webView.loadHTMLString(styled, baseURL: url)
            showCount += 1
        } catch {
            guard isPreparing(preparation, ticket: ticket) else { return }
            loadFailed?(ticket, error)
        }
    }

    private func isPreparing(_ preparation: UInt64, ticket: UInt64) -> Bool {
        self.preparation == preparation && ticket == currentTicket()
    }

    /// The doctype and a short style that paint the canvas the window's own
    /// surface. The doctype pins standards mode: the rendition is a body
    /// fragment with no doctype of its own, and `loadHTMLString` without one
    /// would render in quirks mode. The style precedes the rendition, so a
    /// message's own `background` — inline or later in the document — still
    /// wins.
    static func canvasStyle(_ appearance: NSAppearance) -> String {
        var hex = "#ffffff"
        appearance.performAsCurrentDrawingAppearance {
            let color = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .white
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: nil)
            hex = String(
                format: "#%02x%02x%02x",
                Int((red * 255).rounded()),
                Int((green * 255).rounded()),
                Int((blue * 255).rounded())
            )
        }
        return "<!DOCTYPE html><style>html,body{background:\(hex)}</style>"
    }

    /// Shared by the delegate and tests. Admit the exact initial body once;
    /// clicks are reported but never admitted as a WebKit navigation.
    func policy(
        url: URL?, sourceURL: URL?, sourceIsMainFrame: Bool, targetIsMainFrame: Bool?,
        type: WKNavigationType, shouldPerformDownload: Bool
    ) -> WKNavigationActionPolicy {
        guard ticket == currentTicket(), let bodyURL, let url, !shouldPerformDownload else { return .cancel }
        if initialNavigationPending, type == .other, targetIsMainFrame == true, url == bodyURL {
            initialNavigationPending = false
            return .allow
        }
        if type == .linkActivated, sourceIsMainFrame, sourceURL == bodyURL,
           targetIsMainFrame == true || targetIsMainFrame == nil,
           ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            linkActivated?(url)
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(policy(
            url: navigationAction.request.url, sourceURL: navigationAction.sourceFrame.request.url,
            sourceIsMainFrame: navigationAction.sourceFrame.isMainFrame,
            targetIsMainFrame: navigationAction.targetFrame?.isMainFrame,
            type: navigationAction.navigationType, shouldPerformDownload: navigationAction.shouldPerformDownload
        ))
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        let allowed = ticket == currentTicket() && navigationResponse.isForMainFrame &&
            navigationResponse.response.url == bodyURL && navigationResponse.canShowMIMEType &&
            navigationResponse.response.mimeType == "text/html"
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard isCurrent(navigation) else { return }
        webView.stopLoading()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard isCurrent(navigation) else { return }
        webView.isHidden = false
        didShowBody?(ticket)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        report(error, navigation: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        report(error, navigation: navigation)
    }

    private func isCurrent(_ candidate: WKNavigation?) -> Bool {
        ticket == currentTicket() && candidate != nil && candidate === navigation
    }

    private func report(_ error: any Error, navigation: WKNavigation?) {
        guard isCurrent(navigation) else { return }
        webView.isHidden = true
        loadFailed?(ticket, error)
    }

    // target=_blank is reported by the action policy and never creates a view.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? { nil }

    // MARK: Find (spec/08 "Reader")

    /// Edit → Find → Find…, Find Next and Find Previous while the body
    /// is focused. WKWebView answers none of them, so they reach this
    /// view through the responder chain.
    @objc func performFindPanelAction(_ sender: Any?) {
        let tag = (sender as? NSValidatedUserInterfaceItem)?.tag
            ?? Int(NSFindPanelAction.showFindPanel.rawValue)
        switch NSFindPanelAction(rawValue: UInt(tag)) {
        case .showFindPanel?:
            showFindBar()
        case .next?:
            findAgainOrShow(backwards: false)
        case .previous?:
            findAgainOrShow(backwards: true)
        default:
            NSSound.beep()
        }
    }

    var isShowingFindBar: Bool { !findBar.isHidden }

    func showFindBar() {
        if findBar.isHidden {
            findBar.isHidden = false
            webViewTop.isActive = false
            webViewBelowFindBar.isActive = true
        }
        window?.makeFirstResponder(findBar.field)
        findBar.field.selectText(nil)
    }

    func hideFindBar() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        clearFindResult()
        webViewBelowFindBar.isActive = false
        webViewTop.isActive = true
        window?.makeFirstResponder(webView)
    }

    private func findAgainOrShow(backwards: Bool) {
        guard !findBar.isHidden, !findBar.field.stringValue.isEmpty else {
            showFindBar()
            return
        }
        findBar.findAgain(backwards: backwards)
    }

    private func clearFindResult() {
        findRequest &+= 1
        lastFindFound = nil
        findBar.clearResult()
    }

    /// WebKit's own find: it highlights and scrolls to the match and
    /// wraps at either end. Only the current request can update the bar.
    func find(_ string: String, backwards: Bool) {
        guard isShowingFindBar, !webView.isHidden, ticket == currentTicket() else { return }
        clearFindResult()
        let request = findRequest
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        let ticket = ticket
        webView.find(string, configuration: configuration) { [weak self] result in
            guard let self, request == findRequest, ticket == currentTicket(), !webView.isHidden
            else { return }
            lastFindFound = result.matchFound
            findBar.showResult(found: result.matchFound)
        }
    }
}

extension HTMLReaderView: NSMenuItemValidation {
    /// Find, Find Next and Find Previous work while a body is shown;
    /// Find and Replace and Use Selection for Find don't apply to a
    /// read-only web view.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(performFindPanelAction(_:)) else { return true }
        guard !webView.isHidden else { return false }
        switch NSFindPanelAction(rawValue: UInt(item.tag)) {
        case .showFindPanel?, .next?, .previous?: return true
        default: return false
        }
    }
}
