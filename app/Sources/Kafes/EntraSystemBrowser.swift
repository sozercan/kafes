import AppKit
import Darwin

/// Safari owns the passkey ceremony. Kafes never reads Safari's cookies or
/// credentials; only the selected callback mode receives an OAuth response.
final class EntraSystemBrowser {
    let redirect: URL

    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private let openURL: (URL, @escaping (Bool) -> Void) -> Void
    private enum Phase {
        case ready, ended
        case waiting(state: String, completion: (Result<URL, Error>) -> Void)
    }
    private var phase = Phase.ready

    init(openURL: @escaping (URL, @escaping (Bool) -> Void) -> Void = EntraSystemBrowser.openSafari) throws {
        self.openURL = openURL
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Self.unavailable }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 8) == 0 else {
            Darwin.close(descriptor)
            throw Self.unavailable
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(descriptor, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard named == 0, port > 1023, let redirect = URL(string: "http://localhost:\(port)/") else {
            Darwin.close(descriptor)
            throw Self.unavailable
        }
        _ = Darwin.fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(descriptor, F_SETFL, O_NONBLOCK)
        self.descriptor = descriptor
        self.redirect = redirect
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global(qos: .userInitiated))
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }

    func open(_ url: URL, onOpen: (() -> Void)? = nil, completion: @escaping (Result<URL, Error>) -> Void) {
        guard let state = Self.authorizationState(in: url) else {
            cancel()
            completion(.failure(SessionError(message: "Could not prepare Microsoft sign-in.")))
            return
        }
        let started = lock.withLock {
            guard case .ready = phase else { return false }
            phase = .waiting(state: state, completion: completion)
            return true
        }
        guard started else {
            completion(.failure(SessionError(message: "This Microsoft sign-in has already ended.")))
            return
        }
        openURL(url) { [weak self] opened in
            if !opened {
                self?.finish(.failure(SessionError(message: "Could not open Safari for Microsoft sign-in.")))
            } else if let onOpen {
                DispatchQueue.main.async { [weak self] in
                    guard let self, case .waiting = self.lock.withLock({ self.phase }) else { return }
                    onOpen()
                }
            }
        }
    }

    func cancel() {
        finish(.failure(SessionError(message: "Microsoft sign-in cancelled.")))
    }

    static func authorizationState(in url: URL) -> String? {
        guard url.scheme == "https", url.host?.lowercased() == "login.microsoftonline.com",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return uniqueState(in: items)
    }

    private static func uniqueState(in items: [URLQueryItem]) -> String? {
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, let state = states.first?.value, !state.isEmpty else { return nil }
        return state
    }

    static func nativeCallback(_ text: String, state: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 16384, text.hasPrefix(EntraBrowser.nativeRedirect + "?"), !text.contains("#"),
              let components = URLComponents(string: text), let items = components.queryItems,
              matches(items, state: state), let url = URL(string: text) else { return nil }
        return url
    }

    private static func matches(_ items: [URLQueryItem], state: String) -> Bool {
        let result = items.filter { $0.name == "code" || $0.name == "error" }
        return uniqueState(in: items) == state && result.count == 1 && result.first?.value?.isEmpty == false
    }

    static func openSafari(_ url: URL, completion: @escaping (Bool) -> Void) {
        guard let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
            return completion(false)
        }
        NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: .init()) { _, error in
            completion(error == nil)
        }
    }

    private func accept() {
        while true {
            let client = Darwin.accept(descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            _ = Darwin.fcntl(client, F_SETFD, FD_CLOEXEC)
            _ = Darwin.fcntl(client, F_SETFL, 0)
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSignal: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { Darwin.close(client); return }
                self.handle(client)
            }
        }
    }

    private func handle(_ client: Int32) {
        defer { Darwin.close(client) }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while data.count < 16384 {
            let count = Darwin.recv(client, &bytes, bytes.count, 0)
            if count > 0 {
                data.append(contentsOf: bytes.prefix(count))
                if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        guard let callback = callback(from: String(decoding: data, as: UTF8.self)) else {
            respond(client, status: "400 Bad Request")
            return
        }
        respond(client, status: "200 OK")
        finish(.success(callback))
    }

    private func callback(from request: String) -> URL? {
        let lines = request.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", ["HTTP/1.0", "HTTP/1.1"].contains(String(parts[2])),
              let port = redirect.port else { return nil }
        let hosts = ["localhost:\(port)", "127.0.0.1:\(port)"]
        guard lines.dropFirst().contains(where: { line in
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0].lowercased() == "host"
                && hosts.contains(parts[1].trimmingCharacters(in: .whitespaces).lowercased())
        }) else { return nil }
        let target = String(parts[1])
        guard target.hasPrefix("/?"), !target.contains("#"),
              let items = URLComponents(string: target)?.queryItems else { return nil }
        guard case let .waiting(expected, _) = lock.withLock({ phase }),
              Self.matches(items, state: expected) else { return nil }
        return URL(string: redirect.absoluteString + String(target.dropFirst()))
    }

    private func respond(_ client: Int32, status: String) {
        let body = "<!doctype html><title>Microsoft sign-in</title><p>Return to Kafes to continue.</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
            + "Connection: close\r\n\r\n\(body)"
        let bytes = Array(response.utf8)
        var sent = 0
        while sent < bytes.count {
            let count = bytes.withUnsafeBufferPointer { Darwin.send(client, $0.baseAddress! + sent, bytes.count - sent, 0) }
            if count > 0 { sent += count } else if count < 0 && errno == EINTR { continue } else { return }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let previous = lock.withLock {
            defer { phase = .ended }
            return phase
        }
        source.cancel()
        if case let .waiting(_, deliver) = previous { DispatchQueue.main.async { deliver(result) } }
    }

    private static let unavailable = SessionError(message: "Could not listen for Microsoft sign-in on this Mac.")
}
