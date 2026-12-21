import AppKit
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import WebKit

private let authorURL = URL(string: "https://fanqienovel.com/main/writer/")!

struct AuthorAccount: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var avatar: Data? = nil
}

private struct AccountState: Codable {
    var accounts: [AuthorAccount] = []
    var selectedID: UUID?
}

@MainActor
final class AuthorBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    let store: WKWebsiteDataStore
    var accountName: String
    var onNavigationFinished: (() -> Void)?
    @Published var location = authorURL.host ?? ""
    @Published var loading = false
    @Published var canGoBack = false
    @Published var errorMessage: String?
    @Published private(set) var inlinePage: WKWebView?
    @Published private(set) var fitsPage = false
    @Published private(set) var zoomPercent = 90
    private let zoomPreferenceKey: String
    private var layoutSize: CGSize = .zero
    private var popup: NSWindow?
    private var observations = [NSKeyValueObservation]()

    private static let authorLayoutScript = """
        (() => {
            if (location.hostname !== 'fanqienovel.com' ||
                !location.pathname.startsWith('/main/writer') ||
                location.pathname.startsWith('/main/writer/login')) return;

            const sheet = new CSSStyleSheet();
            sheet.replaceSync(`
                .muye-header {
                    left: 0 !important;
                    right: auto !important;
                    margin-inline: 0 !important;
                    width: var(--workbench-author-width, 100%) !important;
                    background: white;
                }

                .muye-header .muye-header-bg,
                .muye-header .muye-header-content {
                    box-sizing: border-box;
                    width: 100% !important;
                    max-width: none !important;
                }

                .muye-header .muye-header-content {
                    padding-inline: 12px !important;
                }

                #app .content.new-content {
                    width: auto !important;
                    margin-inline: 0 12px !important;
                }

                #app .new-nav-container {
                    border-radius: 0 !important;
                }

                :root:not([data-workbench-fit]) #app .byte-affix:has(> .new-nav) {
                    top: 80px !important;
                }

                :root:not([data-workbench-fit]) #app .new-nav-container {
                    box-sizing: border-box;
                    height: max(0px, calc(var(--workbench-author-height, 100vh) - 80px)) !important;
                    min-height: 0 !important;
                    max-height: none !important;
                    overflow-y: auto !important;
                }
            `);
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];

            let width = 0;
            let height = 0;
            const resizeLayout = () => {
                const root = document.documentElement;
                const bodyWidth = document.body.clientWidth;
                const paintedWidth = document.body.getBoundingClientRect().width;
                const visibleHeight = paintedWidth > 0
                    ? Math.ceil(root.clientHeight * bodyWidth / paintedWidth)
                    : root.clientHeight;
                if (width !== bodyWidth) {
                    width = bodyWidth;
                    root.style.setProperty('--workbench-author-width', width + 'px');
                }
                if (height !== visibleHeight) {
                    height = visibleHeight;
                    root.style.setProperty('--workbench-author-height', height + 'px');
                }
            };
            resizeLayout();
            const observer = new ResizeObserver(resizeLayout);
            observer.observe(document.body);
            window.addEventListener('resize', resizeLayout);
            new MutationObserver(resizeLayout).observe(document.body, {
                attributes: true, attributeFilter: ['style']
            });
        })();
        """

    init(account: AuthorAccount) {
        accountName = account.name
        zoomPreferenceKey = "authorZoom.\(account.id.uuidString)"
        if let savedZoom = UserDefaults.standard.object(forKey: zoomPreferenceKey) as? Int {
            switch savedZoom {
            case 0:
                fitsPage = true
                zoomPercent = 100
            case 1...100:
                zoomPercent = savedZoom
            default:
                break
            }
        }
        store = WKWebsiteDataStore(forIdentifier: account.id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.authorLayoutScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.updateNavigation() }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.updateNavigation() }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.updateNavigation() }
            }
        ]
        goHome()
    }

    private func updateNavigation() {
        location = webView.url?.host ?? authorURL.host ?? ""
        loading = webView.isLoading
        canGoBack = webView.canGoBack
    }

    func enableAutomaticFit() {
        guard !fitsPage else { return }
        fitsPage = true
        UserDefaults.standard.set(0, forKey: zoomPreferenceKey)
        setZoom(1)
    }

    func setManualZoom(_ percent: Int) {
        let percent = min(100, max(1, percent))
        fitsPage = false
        zoomPercent = percent
        UserDefaults.standard.set(percent, forKey: zoomPreferenceKey)
        applyManualZoom(to: webView)
        if let inlinePage { applyManualZoom(to: inlinePage) }
    }

    private func applyManualZoom(to target: WKWebView) {
        guard !fitsPage else { return }
        target.evaluateJavaScript("""
            (() => {
                for (const [node, properties] of window.__authorFitPanes || []) {
                    for (const [name, value, priority] of properties) {
                        if (value) node.style.setProperty(name, value, priority);
                        else node.style.removeProperty(name);
                    }
                }
                delete window.__authorFitPanes;
                document.documentElement.removeAttribute('data-workbench-fit');
                if (window.__authorFitRoot) {
                    const [value, priority] = window.__authorFitRoot;
                    if (value) document.documentElement.style.setProperty('overflow', value, priority);
                    else document.documentElement.style.removeProperty('overflow');
                    delete window.__authorFitRoot;
                }
                if (window.__authorFitBody) {
                    for (const [name, value, priority] of window.__authorFitBody) {
                        if (value) document.body.style.setProperty(name, value, priority);
                        else document.body.style.removeProperty(name);
                    }
                    delete window.__authorFitBody;
                }
                const body = document.body;
                const scale = \(Double(zoomPercent) / 100);
                if (body && scale !== 1) {
                    window.__authorFitBody = [['zoom', body.style.getPropertyValue('zoom'),
                        body.style.getPropertyPriority('zoom')]];
                    body.style.setProperty('zoom', String(scale), 'important');
                }
            })();
            """, completionHandler: nil)
    }

    func fitPage(in size: CGSize) async {
        guard fitsPage, inlinePage == nil, size.width > 0, size.height > 0 else { return }
        if layoutSize != size {
            layoutSize = size
            setZoom(1)
        }

        while !Task.isCancelled && fitsPage && inlinePage == nil {
            if !webView.isLoading {
                await shrinkToFit()
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    private func setZoom(_ scale: CGFloat) {
        if scale == 1 { webView.pageZoom = 1 }
        zoomPercent = Int((scale * 100).rounded())
    }

    private func shrinkToFit() async {
        let measuredURL = webView.url
        let measuredZoom = Double(zoomPercent) / 100
        let availableScale = try? await webView.evaluateJavaScript("""
            (() => {
                const root = document.scrollingElement;
                if (!root || !root.clientWidth || !root.clientHeight) return 1;

                const body = document.body;
                if (!body) return null;
                document.documentElement.setAttribute('data-workbench-fit', '');
                if (!window.__authorFitBody) {
                    window.__authorFitBody = ['zoom', 'width'].map(name =>
                        [name, body.style.getPropertyValue(name), body.style.getPropertyPriority(name)]);
                }
                const scale = \(measuredZoom);
                const originalWidth = Math.max(1320, \(layoutSize.width));
                body.style.setProperty('zoom', String(scale), 'important');
                body.style.setProperty('width', originalWidth + 'px', 'important');

                const expandedPanes = window.__authorFitPanes ||= new Map();
                for (const pane of expandedPanes.keys()) {
                    if (!pane.isConnected) expandedPanes.delete(pane);
                }

                function remember(pane) {
                    if (expandedPanes.has(pane)) return;
                    expandedPanes.set(pane, ['height', 'min-height', 'max-height', 'min-width',
                        'max-width', 'overflow-x', 'overflow-y', 'box-sizing'].map(name =>
                        [name, pane.style.getPropertyValue(name), pane.style.getPropertyPriority(name)]));
                }

                // A 100vh section below a header creates another scroll gap at every zoom.
                // Let its content determine its height in fit mode.
                for (const pane of document.querySelectorAll('body > div, main, section, div')) {
                    if (!(pane instanceof HTMLElement)) continue;
                    const box = pane.getBoundingClientRect();
                    if (box.width < Math.min(originalWidth * scale * 0.45, 300) ||
                        box.bottom + window.scrollY <= root.clientHeight + 2 ||
                        box.height < root.clientHeight * 0.8) continue;
                    const style = getComputedStyle(pane);
                    if (style.position === 'fixed' || style.position === 'absolute') continue;
                    const viewportFloor = Math.abs(parseFloat(style.minHeight) * scale - root.clientHeight) < 24;
                    const fixedViewportHeight = Math.abs(box.height - root.clientHeight) < 24 &&
                        pane.scrollHeight <= pane.clientHeight + 3;
                    if (!viewportFloor && !fixedViewportHeight) continue;
                    remember(pane);
                    if (viewportFloor) pane.style.setProperty('min-height', '0', 'important');
                    if (fixedViewportHeight) pane.style.setProperty('height', 'auto', 'important');
                }

                // Expand the main overflow panes from deepest to shallowest.
                // Their original CSS takes effect again in actual-size mode.
                const panes = document.querySelectorAll('body *');
                for (let index = panes.length - 1; index >= 0; index--) {
                    const pane = panes[index];
                    if (!(pane instanceof HTMLElement) || pane instanceof HTMLTextAreaElement ||
                        pane.isContentEditable || pane.closest('[role="dialog"], dialog') ||
                        pane.clientWidth < Math.min(300, root.clientWidth * 0.35) ||
                        pane.clientHeight < Math.min(160, root.clientHeight * 0.35)) continue;
                    const style = getComputedStyle(pane);
                    if (style.position === 'fixed' || style.position === 'absolute') continue;
                    const expanded = expandedPanes.has(pane);
                    const height = pane.scrollHeight > pane.clientHeight + 3 &&
                        (expanded || /auto|scroll|hidden|clip/.test(style.overflowY));
                    const width = pane.scrollWidth > pane.clientWidth + 3 &&
                        (expanded || /auto|scroll|hidden|clip/.test(style.overflowX));
                    if (!height && !width) continue;
                    const verticalEdges = pane.offsetHeight - pane.clientHeight;
                    const horizontalEdges = pane.offsetWidth - pane.clientWidth;
                    remember(pane);
                    if (height) {
                        pane.style.setProperty('min-height',
                            Math.ceil(pane.scrollHeight + verticalEdges + 2) + 'px', 'important');
                        pane.style.setProperty('max-height', 'none', 'important');
                    }
                    if (width) {
                        pane.style.setProperty('min-width',
                            Math.ceil(pane.scrollWidth + horizontalEdges + 2) + 'px', 'important');
                        pane.style.setProperty('max-width', 'none', 'important');
                    }
                    pane.style.setProperty('box-sizing', 'border-box', 'important');
                    pane.style.setProperty('overflow-x', 'visible', 'important');
                    pane.style.setProperty('overflow-y', 'visible', 'important');
                    pane.scrollTo(0, 0);
                }

                // Measure actual rendered boxes. The root scroll range may also include
                // trailing blank space from viewport-height wrappers and CSS zoom.
                let right = 0;
                let bottom = 0;
                for (const pane of panes) {
                    const box = pane.getBoundingClientRect();
                    if (!box.width || !box.height || box.right <= 0 || box.bottom <= 0) continue;
                    if (box.right <= right && box.bottom <= bottom) continue;
                    const style = getComputedStyle(pane);
                    if (style.visibility === 'hidden' || style.opacity === '0') continue;
                    right = Math.max(right, box.right + window.scrollX);
                    bottom = Math.max(bottom, box.bottom + window.scrollY);
                }
                const width = Math.ceil(right);
                const height = Math.ceil(bottom);
                if (width <= root.clientWidth && height <= root.clientHeight) {
                    const html = document.documentElement;
                    window.__authorFitRoot ||= [html.style.getPropertyValue('overflow'),
                                               html.style.getPropertyPriority('overflow')];
                    html.style.setProperty('overflow', 'clip', 'important');
                    window.scrollTo(0, 0);
                }
                return Math.min(root.clientWidth / Math.max(1, width),
                                root.clientHeight / Math.max(1, height), 1);
            })()
            """) as? Double
        guard fitsPage, inlinePage == nil, !Task.isCancelled, measuredURL == webView.url,
              Int((measuredZoom * 100).rounded()) == zoomPercent, let ratio = availableScale,
              ratio.isFinite else { return }
        guard ratio < 0.995 else { return }
        let target = max(0.05, floor(measuredZoom * ratio * 97) / 100)
        if target < measuredZoom {
            setZoom(target)
            _ = try? await webView.evaluateJavaScript("window.scrollTo(0, 0)")
        }
    }

    func authorAvatarURL() async -> URL? {
        guard webView.url?.host == authorURL.host,
              webView.url?.path.hasPrefix("/main/writer") == true,
              webView.url?.path.hasPrefix("/main/writer/login") == false else { return nil }

        let source = try? await webView.evaluateJavaScript("""
            (() => {
                const image = document.querySelector('.muye-header-user img.slogin-user-avatar__info__avatar');
                return image?.complete && image.naturalWidth > 0 ? (image.currentSrc || image.src) : '';
            })()
            """) as? String
        guard let source, let url = URL(string: source), Self.isAvatarURL(url) else { return nil }
        return url
    }

    static func isAvatarURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["fqnovelpic.com", "fanqienovel.com", "byteimg.com", "bytednsdoc.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    func goHome() {
        dismissInlinePage()
        errorMessage = nil
        webView.load(URLRequest(url: authorURL))
    }

    func reload() {
        errorMessage = nil
        if let inlinePage {
            inlinePage.reload()
        } else if webView.url != nil {
            webView.reload()
        } else {
            goHome()
        }
    }

    func goBack() {
        if inlinePage != nil {
            dismissInlinePage()
        } else {
            webView.goBack()
        }
    }

    private func dismissInlinePage() {
        guard let inlinePage else { return }
        inlinePage.stopLoading()
        inlinePage.navigationDelegate = nil
        inlinePage.uiDelegate = nil
        self.inlinePage = nil
        errorMessage = nil
        updateNavigation()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased()
        decisionHandler(scheme == "https" || scheme == "about" || scheme == "blob" ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView {
            errorMessage = nil
            if fitsPage { setZoom(1) }
        } else if webView === inlinePage {
            loading = true
            errorMessage = nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === inlinePage {
            loading = false
            applyManualZoom(to: webView)
            return
        }
        guard webView === self.webView else { return }
        applyManualZoom(to: webView)
        onNavigationFinished?()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        reportFailure(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportFailure(error, in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView || webView === inlinePage {
            loading = false
            errorMessage = "网页已停止运行，请重新载入。"
        }
    }

    private func reportFailure(_ error: Error, in view: WKWebView) {
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
        if view === webView || view === inlinePage {
            loading = false
            errorMessage = failure.localizedDescription
        } else if let popup {
            let alert = NSAlert()
            alert.messageText = "无法打开网页"
            alert.informativeText = failure.localizedDescription
            alert.beginSheetModal(for: popup)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let hostWindow = webView.window,
              popup == nil,
              configuration.websiteDataStore.identifier == store.identifier else { return nil }
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.navigationDelegate = self
        child.uiDelegate = self

        if webView === self.webView,
           opensInsideWorkbench(from: webView.url, to: navigationAction.request.url) {
            guard inlinePage == nil else { return nil }
            // Return the WebKit-created child so the editor retains window.opener.
            inlinePage = child
            return child
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = accountName
        window.contentView = NSHostingView(rootView: PopupView(webView: child, close: { [weak self] in
            self?.closePopup()
        }))
        popup = window
        hostWindow.beginSheet(window) { [weak self] _ in self?.popup = nil }
        return child
    }

    private func opensInsideWorkbench(from source: URL?, to destination: URL?) -> Bool {
        guard let source, source.host == authorURL.host,
              source.path.hasPrefix("/main/writer"),
              !source.path.hasPrefix("/main/writer/login") else { return false }
        guard let destination else { return true }
        if destination.absoluteString == "about:blank" { return true }
        return destination.scheme == "https" && destination.host == authorURL.host
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView === inlinePage {
            dismissInlinePage()
        } else if webView !== self.webView {
            closePopup()
        }
    }

    private func closePopup() {
        guard let popup else { return }
        popup.sheetParent?.endSheet(popup)
    }
}

@MainActor
final class AccountBook: ObservableObject {
    @Published private(set) var accounts: [AuthorAccount]
    @Published private(set) var selectedID: UUID?
    private var browsers = [UUID: AuthorBrowser]()
    private var avatarSources = [UUID: URL]()
    private var avatarsInFlight = Set<UUID>()
    private var avatarRetryTasks = [UUID: Task<Void, Never>]()
    private let avatarSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 8
        return URLSession(configuration: config)
    }()
    private let defaults: UserDefaults
    private let stateKey = "authorAccounts.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let state = defaults.data(forKey: stateKey).flatMap {
            try? JSONDecoder().decode(AccountState.self, from: $0)
        } ?? AccountState()
        accounts = state.accounts
        selectedID = state.accounts.first { $0.id == state.selectedID }?.id ?? state.accounts.first?.id
    }

    var activeBrowser: AuthorBrowser? {
        guard let account = accounts.first(where: { $0.id == selectedID }) else { return nil }
        if let existing = browsers[account.id] { return existing }
        let browser = AuthorBrowser(account: account)
        browsers[account.id] = browser
        let id = account.id
        browser.onNavigationFinished = { [weak self, weak browser] in
            guard let browser else { return }
            self?.startAvatarSync(for: id, using: browser)
        }
        startAvatarSync(for: id, using: browser)
        return browser
    }

    private func startAvatarSync(for id: UUID, using browser: AuthorBrowser) {
        avatarRetryTasks[id]?.cancel()
        avatarRetryTasks[id] = Task { [weak self, weak browser] in
            var retryDelay = 1
            while !Task.isCancelled, let browser {
                guard let found = await self?.refreshAvatar(for: id, using: browser) else { return }
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(found ? 15 : retryDelay))
                retryDelay = found ? 1 : min(15, retryDelay * 2)
            }
        }
    }

    func refreshOtherAvatars() async {
        for account in accounts where account.id != selectedID && account.avatar == nil {
            guard !Task.isCancelled else { return }
            guard accounts.contains(where: { $0.id == account.id }) else { continue }
            let browser = browsers[account.id] ?? AuthorBrowser(account: account)
            for _ in 0..<16 {
                if await refreshAvatar(for: account.id, using: browser) { break }
                if browser.webView.url?.path.hasPrefix("/main/writer/login") == true { break }
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
            }
        }
    }

    @discardableResult
    func refreshAvatar(for id: UUID, using browser: AuthorBrowser) async -> Bool {
        guard !avatarsInFlight.contains(id), let url = await browser.authorAvatarURL(),
              accounts.contains(where: { $0.id == id }), avatarsInFlight.insert(id).inserted else {
            return false
        }
        defer { avatarsInFlight.remove(id) }
        if avatarSources[id] == url { return true }

        guard let (data, response) = try? await avatarSession.data(from: url),
              !Task.isCancelled,
              let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              let responseURL = response.url, AuthorBrowser.isAvatarURL(responseURL),
              data.count <= 3_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 80
              ] as CFDictionary),
              let index = accounts.firstIndex(where: { $0.id == id }) else { return false }

        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
              else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return false }
        avatarSources[id] = url
        accounts[index].avatar = png as Data
        save()
        return true
    }

    func select(_ id: UUID) {
        guard accounts.contains(where: { $0.id == id }) else { return }
        selectedID = id
        save()
    }

    func add(_ name: String) {
        let account = AuthorAccount(id: UUID(), name: name)
        accounts.append(account)
        select(account.id)
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].name = name
        browsers[id]?.accountName = name
        save()
    }

    @discardableResult
    func move(_ id: UUID, to targetID: UUID) -> Bool {
        guard id != targetID,
              let source = accounts.firstIndex(where: { $0.id == id }),
              let target = accounts.firstIndex(where: { $0.id == targetID }) else { return false }
        let account = accounts.remove(at: source)
        accounts.insert(account, at: target)
        save()
        return true
    }

    func remove(_ id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        avatarRetryTasks.removeValue(forKey: id)?.cancel()
        avatarSources.removeValue(forKey: id)
        let browser = browsers.removeValue(forKey: id)
        browser?.onNavigationFinished = nil
        browser?.webView.stopLoading()
        browser?.webView.loadHTMLString("", baseURL: nil)

        accounts.remove(at: index)
        if selectedID == id {
            let nextIndex = min(index, accounts.count - 1)
            selectedID = accounts.indices.contains(nextIndex) ? accounts[nextIndex].id : nil
        }
        save()

        defaults.removeObject(forKey: "authorZoom.\(id.uuidString)")
        let store = browser?.store ?? WKWebsiteDataStore(forIdentifier: id)
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                         modifiedSince: .distantPast) { _ = store }
    }

    private func save() {
        let state = AccountState(accounts: accounts, selectedID: selectedID)
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: stateKey) }
    }
}

struct WebSurface: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        view.subviews.forEach { $0.removeFromSuperview() }
    }
}

private struct PopupView: View {
    let webView: WKWebView
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("关闭", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            WebSurface(webView: webView)
        }
        .frame(minWidth: 620, minHeight: 440)
    }
}

private let accent = Color(red: 0.82, green: 0.23, blue: 0.17)

private struct FitLayout: Equatable {
    let size: CGSize
    let enabled: Bool
}

struct BrowserPanel: View {
    let account: AuthorAccount
    @ObservedObject var browser: AuthorBrowser
    @State private var showingZoom = false
    @State private var zoomInput = ""

    private var zoomSlider: Binding<Double> {
        Binding(get: { Double(browser.zoomPercent) }, set: { value in
            let percent = Int(value.rounded())
            zoomInput = String(percent)
            browser.setManualZoom(percent)
        })
    }

    private var zoomPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("网页缩放").font(.headline)
                Spacer()
                TextField("比例", text: $zoomInput)
                    .frame(width: 44)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(applyZoomInput)
                Text("%")
                Button("应用", action: applyZoomInput)
                    .disabled(Int(zoomInput.trimmingCharacters(in: .whitespaces)) == nil)
            }
            HStack {
                Text("1%")
                Slider(value: zoomSlider, in: 1...100, step: 1)
                    .accessibilityLabel("网页缩放比例")
                Text("100%")
            }
            .font(.caption)
            HStack {
                Button("整页适应") {
                    browser.enableAutomaticFit()
                    showingZoom = false
                }
                Spacer()
                Button("原尺寸") {
                    browser.setManualZoom(100)
                    showingZoom = false
                }
            }
        }
        .padding(15)
        .frame(width: 275)
    }

    private func applyZoomInput() {
        guard let percent = Int(zoomInput.trimmingCharacters(in: .whitespaces)) else { return }
        browser.setManualZoom(percent)
        zoomInput = String(browser.zoomPercent)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(account.name).font(.headline).lineLimit(1)
                Text(browser.location)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                Spacer()
                if browser.loading {
                    ProgressView().controlSize(.small).accessibilityLabel("正在加载")
                }
                Button { browser.goBack() } label: {
                    Label(browser.inlinePage == nil ? "后退" : "返回上一页",
                          systemImage: "chevron.left").labelStyle(.iconOnly)
                }
                .disabled(browser.inlinePage == nil && !browser.canGoBack)
                .help(browser.inlinePage == nil ? "后退" : "返回上一页")
                Button { browser.reload() } label: {
                    Label("刷新", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("刷新")
                .keyboardShortcut("r", modifiers: .command)
                Button {
                    zoomInput = String(browser.zoomPercent)
                    showingZoom.toggle()
                } label: {
                    Label(browser.fitsPage ? "整页 \(browser.zoomPercent)%" : "\(browser.zoomPercent)%",
                          systemImage: "magnifyingglass")
                }
                .help("设置网页缩放比例")
                .keyboardShortcut("0", modifiers: .command)
                .popover(isPresented: $showingZoom, arrowEdge: .bottom) { zoomPopover }
                Button { browser.goHome() } label: {
                    Label("工作台", systemImage: "house")
                }
                .help("打开番茄官方作者后台")
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Divider()
            ZStack {
                GeometryReader { geometry in
                    WebSurface(webView: browser.webView)
                        .allowsHitTesting(browser.inlinePage == nil)
                        .accessibilityHidden(browser.inlinePage != nil)
                        .task(id: FitLayout(size: geometry.size,
                                            enabled: browser.fitsPage && browser.inlinePage == nil)) {
                            await browser.fitPage(in: geometry.size)
                        }
                }
                if let inlinePage = browser.inlinePage {
                    WebSurface(webView: inlinePage)
                        .id(ObjectIdentifier(inlinePage))
                        .background(.background)
                }
                if let error = browser.errorMessage {
                    ContentUnavailableView {
                        Label("网页加载失败", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("重新加载") { browser.reload() }
                    }
                    .background(.background)
                }
            }
        }
    }
}

struct WorkbenchView: View {
    @StateObject private var book = AccountBook()
    @State private var showEditor = false
    @State private var editedAccount: AuthorAccount?
    @State private var accountToRemove: AuthorAccount?
    @State private var dropTargetID: UUID?
    private let accountDragPrefix = "fanqie-author-account:"
    @State private var accountName = ""

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("作者账号", systemImage: "person.2").font(.headline)
                    Spacer()
                    Button { edit() } label: {
                        Label("添加账号", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .help("添加账号")
                    .keyboardShortcut("n", modifiers: .command)
                }
                .padding(.horizontal, 12)
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(book.accounts) { account in
                            let selected = account.id == book.selectedID
                            HStack(spacing: 2) {
                                Button { book.select(account.id) } label: {
                                    HStack(spacing: 9) {
                                        accountAvatar(account)
                                        Text(account.name).lineLimit(1)
                                        Spacer(minLength: 4)
                                        if selected {
                                            Image(systemName: "checkmark").accessibilityLabel("当前账号")
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .contextMenu { Button("重命名") { edit(account) } }
                                .draggable(accountDragPrefix + account.id.uuidString)

                                Button(role: .destructive) { accountToRemove = account } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 26, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除账号 \(account.name)")
                                .onHover { hovering in
                                    (hovering ? NSCursor.pointingHand : NSCursor.arrow).set()
                                }
                                .help("从工作台移除此账号")
                            }
                            .padding(7)
                            .background(selected ? accent.opacity(0.13) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .overlay {
                                if dropTargetID == account.id {
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(accent, lineWidth: 1)
                                        .allowsHitTesting(false)
                                }
                            }
                            .dropDestination(for: String.self) { items, _ in
                                guard let item = items.first, item.hasPrefix(accountDragPrefix),
                                      let id = UUID(uuidString: String(item.dropFirst(accountDragPrefix.count)))
                                else { return false }
                                return withAnimation(.easeInOut(duration: 0.18)) {
                                    book.move(id, to: account.id)
                                }
                            } isTargeted: { targeted in
                                if targeted {
                                    dropTargetID = account.id
                                } else if dropTargetID == account.id {
                                    dropTargetID = nil
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            .padding(.top, 14)
            .frame(width: 210)
            .background(.regularMaterial)
            Divider()
            if let account = book.accounts.first(where: { $0.id == book.selectedID }),
               let browser = book.activeBrowser {
                BrowserPanel(account: account, browser: browser)
                    .id(account.id)

            } else {
                ContentUnavailableView {
                    Label("添加一个作者账号", systemImage: "person.crop.circle.badge.plus")
                } description: {
                    Text("添加后，在右侧番茄官方网页登录。")
                } actions: {
                    Button("添加账号") { edit() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await book.refreshOtherAvatars() }
        .tint(accent)
        .frame(minWidth: 850, minHeight: 560)
        .alert("移除作者账号", isPresented: Binding(
            get: { accountToRemove != nil },
            set: { if !$0 { accountToRemove = nil } }
        ), presenting: accountToRemove) { account in
            Button("移除", role: .destructive) { book.remove(account.id) }
            Button("取消", role: .cancel) {}
        } message: { account in
            Text("将从本机工作台移除「\(account.name)」并清除它保存在本机的登录状态。")
        }
        .sheet(isPresented: $showEditor) {
            VStack(alignment: .leading, spacing: 14) {
                Text(editedAccount == nil ? "添加作者账号" : "重命名账号").font(.headline)
                TextField("笔名或备注名", text: $accountName)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { showEditor = false }.keyboardShortcut(.cancelAction)
                    Button("保存") { saveName() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(accountName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22)
            .frame(width: 365)
        }
    }

    private func accountAvatar(_ account: AuthorAccount) -> some View {
        ZStack {
            if let data = account.avatar, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 7).fill(accent.opacity(0.14))
                Text(String(account.name.prefix(1)))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
    }

    private func edit(_ account: AuthorAccount? = nil) {
        editedAccount = account
        accountName = account?.name ?? ""
        showEditor = true
    }

    private func saveName() {
        let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let editedAccount {
            book.rename(editedAccount.id, to: name)
        } else {
            book.add(name)
        }
        showEditor = false
    }
}

@main
struct FanqieWorkbenchApp: App {
    var body: some Scene {
        Window("番茄作者工作台", id: "workbench") {
            WorkbenchView()
        }
        .defaultSize(width: 1220, height: 790)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
