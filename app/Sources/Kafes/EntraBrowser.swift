import AppKit
import WebKit

/// Handle callbacks only inside the sign-in sheet, without registering a
/// system-wide URL scheme or claiming Microsoft's associated domain.
final class EntraBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let nativeRedirect = "https://login.microsoftonline.com/common/oauth2/nativeclient"

    private let redirect: String
    private let sheet = NSPanel(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
    private let host = NSTextField(labelWithString: "")
    private lazy var back = NSButton(title: "Back", target: self, action: #selector(closePopup))
    private let webView: WKWebView
    private var popup: WKWebView?
    private var completion: ((Result<URL, Error>) -> Void)?

    init(redirect: String) {
        self.redirect = redirect
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        sheet.title = "Microsoft sign-in"
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true

        // Show the actual site, including when a work account uses a federated provider.
        host.lineBreakMode = .byTruncatingMiddle
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        back.isHidden = true
        let bar = NSStackView(views: [back, host, NSView(), cancel])
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 16, bottom: 10, right: 12)
        let stack = NSStackView(views: [bar, webView])
        stack.orientation = .vertical
        stack.spacing = 0
        bar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        webView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sheet.contentView = stack
    }

    func open(_ url: URL, in window: NSWindow, completion: @escaping (Result<URL, Error>) -> Void) {
        self.completion = completion
        host.stringValue = url.host ?? ""
        let height = min(660, (window.screen?.visibleFrame.height ?? 800) - 120)
        sheet.setContentSize(NSSize(width: 520, height: height))
        window.beginSheet(sheet) { [weak self] _ in self?.cancel() }
        webView.load(URLRequest(url: url))
    }

    @objc func cancel() {
        finish(.failure(SessionError(message: "Microsoft sign-in cancelled.")))
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let deliver = completion else { return }
        completion = nil
        closePopup()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        sheet.sheetParent?.endSheet(sheet)
        deliver(result)
    }

    // Federated providers may open a second window and signal the original page
    // through window.opener. Use WebKit's supplied configuration to keep that link.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard webView === self.webView, popup == nil, action.sourceFrame.isMainFrame,
              let stack = sheet.contentView as? NSStackView else { return nil }
        let child = WKWebView(frame: .zero, configuration: configuration)
        popup = child
        child.navigationDelegate = self
        child.uiDelegate = self
        back.isHidden = false
        host.stringValue = ""
        stack.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        webView.isHidden = true
        return child
    }

    func webViewDidClose(_ view: WKWebView) {
        if view === popup { closePopup() }
    }

    @objc private func closePopup() {
        guard let view = popup else { return }
        popup = nil
        back.isHidden = true
        view.uiDelegate = nil
        view.navigationDelegate = nil
        view.stopLoading()
        view.removeFromSuperview()
        webView.isHidden = false
        host.stringValue = webView.url?.host ?? ""
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        let endpoint = url.absoluteString.prefix(while: { $0 != "?" && $0 != "#" })
        // Never load the HTTPS callback, even when a different redirect is expected.
        if endpoint == redirect || endpoint == Self.nativeRedirect {
            decisionHandler(.cancel)
            if endpoint == redirect, action.targetFrame?.isMainFrame == true { finish(.success(url)) }
            return
        }
        decisionHandler(url.scheme == "https" || url.absoluteString == "about:blank" ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === (popup ?? self.webView) else { return }
        host.stringValue = webView.url?.host ?? ""
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadFailed()
    }

    private func loadFailed(_ error: Error? = nil) {
        guard (error as? URLError)?.code != .cancelled else { return }
        // A WebKit error can contain the full URL and private sign-in parameters.
        finish(.failure(SessionError(message: "Could not load Microsoft sign-in. Check your connection and try again.")))
    }
}
