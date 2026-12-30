import Foundation
import XCTest

@testable import Kafes

@MainActor
final class EntraSystemBrowserTests: XCTestCase {
    private func send(_ redirect: URL, query: String, completion: @escaping (Int, String) -> Void) throws {
        var components = try XCTUnwrap(URLComponents(url: redirect, resolvingAgainstBaseURL: false))
        components.host = "127.0.0.1"
        components.percentEncodedQuery = query
        let url = try XCTUnwrap(components.url)
        let task = URLSession.shared.dataTask(with: url) { data, response, error in
            XCTAssertNil(error)
            completion((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data ?? Data(), as: UTF8.self))
        }
        task.resume()
    }

    func testSafariCallbackOnlyCompletesForTheMatchingState() throws {
        var opened: URL?
        let browser = try EntraSystemBrowser { url, completion in
            opened = url
            completion(true)
        }
        defer { browser.cancel() }
        let authorization = try XCTUnwrap(URL(string: "https://login.microsoftonline.com/authorize?state=expected"))
        let done = expectation(description: "The Safari callback completes sign-in")
        var outcome: Result<URL, Error>?
        browser.open(authorization) { result in
            outcome = result
            done.fulfill()
        }
        XCTAssertEqual(opened, authorization)
        XCTAssertEqual(browser.redirect.host, "localhost")
        XCTAssertNotNil(browser.redirect.port)

        let rejected = expectation(description: "An unrelated local request is ignored")
        try send(browser.redirect, query: "code=wrong&state=other") { status, body in
            XCTAssertEqual(status, 400)
            XCTAssertFalse(body.contains("wrong"))
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 5)
        XCTAssertNil(outcome)

        let accepted = expectation(description: "Safari receives a private completion page")
        try send(browser.redirect, query: "code=a%2Bb&state=expected") { status, body in
            XCTAssertEqual(status, 200)
            XCTAssertTrue(body.contains("Kafes"))
            XCTAssertFalse(body.contains("a%2Bb"))
            accepted.fulfill()
        }
        wait(for: [done, accepted], timeout: 5)
        XCTAssertEqual(try outcome?.get().absoluteString, browser.redirect.absoluteString + "?code=a%2Bb&state=expected")
    }

    func testDuplicateOAuthFieldsDoNotConsumeThePendingCallback() throws {
        let browser = try EntraSystemBrowser { _, completion in completion(true) }
        defer { browser.cancel() }
        let authorization = try XCTUnwrap(URL(string: "https://login.microsoftonline.com/authorize?state=expected"))
        let done = expectation(description: "A valid callback still completes")
        var outcome: Result<URL, Error>?
        browser.open(authorization) { result in
            outcome = result
            done.fulfill()
        }
        let invalid = expectation(description: "Duplicate state is rejected")
        try send(browser.redirect, query: "code=wrong&state=expected&state") { status, _ in
            XCTAssertEqual(status, 400)
            invalid.fulfill()
        }
        wait(for: [invalid], timeout: 5)
        XCTAssertNil(outcome)
        let valid = expectation(description: "The valid callback is accepted")
        try send(browser.redirect, query: "code=right&state=expected") { status, _ in
            XCTAssertEqual(status, 200)
            valid.fulfill()
        }
        wait(for: [done, valid], timeout: 5)
        XCTAssertEqual(try outcome?.get().query, "code=right&state=expected")
    }

    func testCancellationAndSafariLaunchFailureStopTheListener() throws {
        for launch in [true, false] {
            let browser = try EntraSystemBrowser { _, completion in completion(launch) }
            let authorization = try XCTUnwrap(URL(string: "https://login.microsoftonline.com/authorize?state=expected"))
            let done = expectation(description: "The pending sign-in fails")
            browser.open(authorization) { result in
                if case .success = result { XCTFail("Unexpected sign-in") }
                done.fulfill()
            }
            if launch { browser.cancel() }
            wait(for: [done], timeout: 5)
            let closed = expectation(description: "The loopback listener is closed")
            var components = try XCTUnwrap(URLComponents(url: browser.redirect, resolvingAgainstBaseURL: false))
            components.host = "127.0.0.1"
            let url = try XCTUnwrap(components.url)
            URLSession.shared.dataTask(with: url) { _, _, error in
                XCTAssertNotNil(error)
                closed.fulfill()
            }.resume()
            wait(for: [closed], timeout: 5)
        }
    }

    func testSafariLocalhostNameReachesTheIPv4LoopbackListener() throws {
        let browser = try EntraSystemBrowser { _, completion in completion(true) }
        defer { browser.cancel() }
        let done = expectation(description: "localhost resolves to the listener")
        URLSession.shared.dataTask(with: browser.redirect) { _, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
    }

    func testNativeSafariCallbackAcceptsOnlyTheExactEndpointAndCurrentState() throws {
        let endpoint = EntraRequest.nativeRedirect
        let valid = endpoint + "?code=a%2Bb&state=expected&session_state=extra"
        XCTAssertEqual(EntraSystemBrowser.nativeCallback(" \n\(valid) ", state: "expected")?.absoluteString, valid)
        XCTAssertEqual(EntraSystemBrowser.nativeCallback(endpoint + "?error=access_denied&state=expected",
                                                         state: "expected")?.query, "error=access_denied&state=expected")
        for invalid in [
            endpoint, endpoint + "?code=secret&state=wrong", endpoint + "?code=secret&state=expected&state",
            endpoint + "?code=secret&state=expected&code=other", endpoint + "?code&state=expected",
            endpoint + "?code=secret&error=other&state=expected", endpoint + "?state=expected",
            endpoint + "?code=secret&state=expected#private", endpoint + "/?code=secret&state=expected",
            "http://login.microsoftonline.com/common/oauth2/nativeclient?code=secret&state=expected",
            "https://login.microsoftonline.com.example/common/oauth2/nativeclient?code=secret&state=expected",
            "https://login.microsoftonline.com/common/oauth2/nativeclient-other?code=secret&state=expected",
        ] {
            XCTAssertNil(EntraSystemBrowser.nativeCallback(invalid, state: "expected"), invalid)
        }
    }

    /// The status line for `request`, sent as it is. URLSession chooses the host by itself.
    private func status(of request: String, port: Int) throws -> String {
        let client = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        let connection = FileHandle(fileDescriptor: client, closeOnDealloc: true)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        XCTAssertEqual(setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)
        try connection.write(contentsOf: Data(request.utf8))
        let answer = try connection.readToEnd() ?? Data()
        return String(decoding: answer, as: UTF8.self).components(separatedBy: "\r\n")[0]
    }

    func testOnlyALocalGetRequestCompletesSignIn() throws {
        let browser = try EntraSystemBrowser { _, completion in completion(true) }
        defer { browser.cancel() }
        let port = try XCTUnwrap(browser.redirect.port)
        let done = expectation(description: "The local request completes sign-in")
        var outcome: Result<URL, Error>?
        browser.open(try XCTUnwrap(URL(string: "https://login.microsoftonline.com/authorize?state=expected"))) {
            outcome = $0
            done.fulfill()
        }
        let target = "/?code=right&state=expected"
        for (method, headers) in [
            ("GET", "Host: attacker.example:\(port)\r\n"), ("GET", "Host: localhost:1\r\n"), ("GET", "Host: localhost\r\n"),
            ("GET", ""), ("POST", "Host: localhost:\(port)\r\n"),
        ] {
            let request = "\(method) \(target) HTTP/1.1\r\n\(headers)\r\n"
            XCTAssertEqual(try status(of: request, port: port), "HTTP/1.1 400 Bad Request", request)
        }
        let local = "GET \(target) HTTP/1.1\r\nhost: LOCALHOST:\(port)\r\n\r\n"
        XCTAssertEqual(try status(of: local, port: port), "HTTP/1.1 200 OK")
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try outcome?.get().query, "code=right&state=expected")
    }
}
