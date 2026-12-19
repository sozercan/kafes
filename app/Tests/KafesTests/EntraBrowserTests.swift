import AppKit
import WebKit
import XCTest

@testable import Kafes

final class EntraBrowserTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func openBrowser(
        _ browser: EntraBrowser, completion: @escaping (Result<URL, Error>) -> Void
    ) throws -> WKWebView {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: .titled, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        addTeardownBlock {
            browser.cancel()
            window.close()
        }
        browser.open(try XCTUnwrap(URL(string: "about:blank")), in: window, completion: completion)
        let content = try XCTUnwrap(window.attachedSheet?.contentView)
        content.layoutSubtreeIfNeeded()
        return try XCTUnwrap(content.subviews.compactMap { $0 as? WKWebView }.first)
    }

    func testFederatedWindowCanReturnToItsOpener() throws {
        let browser = EntraBrowser(redirect: EntraBrowser.nativeRedirect)
        let done = expectation(description: "Provider returned to the main sign-in page")
        let callback = EntraBrowser.nativeRedirect + "?code=federated&state=synthetic"
        let web = try openBrowser(browser) { result in
            XCTAssertEqual(try? result.get().absoluteString, callback)
            done.fulfill()
        }
        let loaded = keyValueObservingExpectation(for: web, keyPath: "loading", expectedValue: false)
        wait(for: [loaded], timeout: 10)
        // Exercise WebKit's actual window.opener and window.close on a local page.
        web.evaluateJavaScript("""
            window.onmessage = () => location.replace('\(callback)');
            const child = window.open('about:blank');
            child.opener.postMessage('done', '*');
            child.close();
            """) { _, error in
                XCTAssertNil(error)
            }
        wait(for: [done], timeout: 10)
        XCTAssertFalse(web.isHidden)
    }

    func testOnlyTopLevelRedirectCompletesSignIn() throws {
        try checkTopLevelRedirect(EntraBrowser.nativeRedirect)
        try checkTopLevelRedirect("msauth.com.microsoft.rdc.macos://auth")
    }

    private func checkTopLevelRedirect(_ redirect: String) throws {
        let browser = EntraBrowser(redirect: redirect)
        let done = expectation(description: "Microsoft redirect handled by WebKit")
        let callback = redirect + "?code=a%2Bb&state=synthetic"
        let web = try openBrowser(browser) { result in
            XCTAssertEqual(try? result.get().absoluteString, callback)
            done.fulfill()
        }
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        XCTAssertGreaterThan(web.bounds.height, 300)
        XCTAssertGreaterThan(web.bounds.width, 400)
        // Synthetic sign-in page. Neither redirect should load over the network.
        web.loadHTMLString("""
            <body onload="location.replace('\(callback)')">
              <iframe src="\(redirect)?code=frame&amp;state=synthetic"></iframe>
            </body>
            """, baseURL: nil)
        wait(for: [done], timeout: 10)
        XCTAssertNil(web.navigationDelegate)
        XCTAssertNotEqual(web.backForwardList.currentItem?.url.absoluteString, callback)
    }

    func testCancelFinishesOnlyOnce() throws {
        let browser = EntraBrowser(redirect: EntraBrowser.nativeRedirect)
        var results: [Result<URL, Error>] = []
        let web = try openBrowser(browser) { results.append($0) }
        browser.cancel()
        browser.cancel()
        XCTAssertEqual(results.count, 1)
        XCTAssertThrowsError(try XCTUnwrap(results.first).get())
        XCTAssertNil(web.navigationDelegate)
    }

    func testLoadFailureKeepsSignInParametersPrivate() throws {
        let browser = EntraBrowser(redirect: EntraBrowser.nativeRedirect)
        var outcome: Result<URL, Error>?
        let web = try openBrowser(browser) { outcome = $0 }
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse, userInfo: [
            NSLocalizedDescriptionKey: "Could not load \(EntraBrowser.nativeRedirect)?code=synthetic"
        ])
        browser.webView(web, didFailProvisionalNavigation: nil, withError: error)
        guard case .failure(let failure) = outcome else { return XCTFail("Expected sign-in failure") }
        XCTAssertFalse(failure.localizedDescription.contains("synthetic"))
        XCTAssertNil(web.navigationDelegate)
    }
}
