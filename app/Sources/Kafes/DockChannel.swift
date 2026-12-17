import CKafes
import Foundation

/// A message from Kafes to a Dock app. Bulk data (pixels, cursor and icon bitmaps) travels
/// beside it as the frame's payload.
enum DockCommand: Codable, Equatable {
    /// The first message: the app's name and the desktop it shares with Kafes.
    case setup(name: String, screenFrame: CGRect, scale: CGFloat)
    case window(RemoteWindowInfo)
    case deleted(UInt32)
    /// Payload: BGRA pixels for `region`.
    case pixels(id: UInt32, contentWidth: Int, contentHeight: Int, region: KafesRect)
    /// Payload holds the source rows for this move, never pixel bytes.
    case scroll(id: UInt32, move: WindowScroll)
    case active(UInt32?)
    case zOrder([UInt32])
    case textInputArea(KafesRect?)
    case standardCursor
    case hiddenCursor
    /// Payload: straight-alpha RGBA rows.
    case bitmapCursor(width: Int, height: Int, hotspotX: Int, hotspotY: Int)
    /// Payload: straight-alpha RGBA rows.
    case icon(width: Int, height: Int)
    /// `nil` when the server ended the move or resize.
    case moveSize(id: UInt32, MoveSizeRequest?)
    /// Come to the front: Windows activated one of this app's windows.
    case activate
    /// Let another Dock app come to the front.
    case yieldActivation(bundleID: String)
}

/// A message from a Dock app to Kafes.
enum DockRequest: Codable, Equatable {
    /// The first message: which app this process is.
    case hello(key: String)
    case mouseMove(x: UInt16, y: UInt16)
    case mouseButton(x: UInt16, y: UInt16, button: UInt8, pressed: Bool)
    case mouseWheel(vertical: Bool, units: Int16)
    case keyboardLayout(UInt32)
    case key(code: UInt16, pressed: Bool)
    case text(String)
    case releaseAll
    case activateWindow(id: UInt32, active: Bool)
    case minimize(UInt32)
    case restore(UInt32)
    case close(UInt32)
    case move(id: UInt32, frame: KafesRect)
    /// This app let `bundleID` come to the front, as Kafes asked.
    case yielded(bundleID: String)
}

extension RemoteWindowInfo: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.ownerID == rhs.ownerID && lhs.style == rhs.style
            && lhs.extendedStyle == rhs.extendedStyle && lhs.showState == rhs.showState
            && lhs.title == rhs.title && lhs.frame == rhs.frame && lhs.visible == rhs.visible
    }
}

extension KafesRect: @retroactive Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.x == rhs.x && lhs.y == rhs.y && lhs.width == rhs.width && lhs.height == rhs.height
    }
}

/// The producer and the proxy take turns owning one large paint at a time.
/// Keep the mapping alive even if a message outlives its socket.
private final class DockPixels {
    static let capacity = Int(KAFES_DOCK_CAPACITY)
    static let flag: UInt32 = 1 << 31
    let base: UnsafeMutableRawPointer

    init(_ base: UnsafeMutableRawPointer) {
        self.base = base
    }

    deinit { munmap(base, Self.capacity) }
}

/// One end of a local stream socket between Kafes and a Dock app.
///
/// A frame is two little-endian 32-bit lengths, a JSON message of the first length and a
/// payload of the second. A high payload bit selects shared pixels instead of inline bytes.
/// The first such payload carries a descriptor. Two zero lengths release the slot.
/// Reads happen on a thread of their own and are delivered on the
/// main queue; writes happen in order on a serial queue, so a slow reader never blocks the
/// main thread.
final class DockChannel<Incoming: Decodable> {
    private static var maxMessage: Int { 1 << 20 }
    private static var maxPayload: Int { 1 << 28 }

    private let fd: Int32
    private let writes = DispatchQueue(label: "dev.kafes.dock.write")
    private let lock = NSLock()
    private let deliveries = DeliveryBudget()
    private var closed = false
    private var started = false
    // Confined to the writer queue. A busy slot never blocks subsequent messages.
    private var outgoing: DockPixels?
    private var inUse = false
    private var sharingFailed = false

    /// Called on the main queue for each message, with its payload.
    var onMessage: ((Incoming, Data) -> Void)?
    /// Called once on the main queue when the other end goes away or a frame is bad.
    var onClose: (() -> Void)?

    /// Takes ownership of a connected socket.
    init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // macOS can default to 8 KiB for local streams. A Retina frame would
        // then wake the reader and writer thousands of times. Both endpoints
        // need room. Smaller system limits are fine: we handle short I/O.
        for option in [SO_SNDBUF, SO_RCVBUF] {
            for var bytes: Int32 in [2 << 20, 512 << 10] {
                if setsockopt(fd, SOL_SOCKET, option, &bytes, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                    break
                }
            }
        }
    }

    deinit {
        close()
        if !started {
            Darwin.close(fd)
        }
    }

    /// Connects to a listening socket at `path`.
    static func connect(path: String) -> DockChannel? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard var address = socketAddress(path),
              withUnsafePointer(to: &address, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      Foundation.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                  }
              }) == 0
        else {
            Darwin.close(fd)
            return nil
        }
        return DockChannel(fd: fd)
    }

    static func socketAddress(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return address
    }

    /// Starts delivering messages. The reading thread owns the socket from here on and
    /// closes it when the stream ends.
    func start() {
        started = true
        let thread = Thread { [self] in readLoop() }
        thread.name = "kafes-dock-read"
        thread.start()
    }

    func send<Message: Encodable>(_ message: Message, payload: Data = Data()) {
        guard let header = try? JSONEncoder().encode(message),
              header.count <= Self.maxMessage, payload.count <= Self.maxPayload else {
            shutDown()
            return
        }
        let pixels: Bool
        if case .pixels = message as? DockCommand {
            pixels = payload.count >= 256 << 10 && payload.count <= DockPixels.capacity
        } else {
            pixels = false
        }
        writes.async { [self] in
            guard !isClosed else { return }
            var reader: Int32 = -1
            defer { if reader >= 0 { Darwin.close(reader) } }
            if pixels, outgoing == nil, !sharingFailed {
                outgoing = kafes_dock_create(&reader).map(DockPixels.init)
                sharingFailed = outgoing == nil
            }
            var size = UInt32(payload.count)
            if pixels, !inUse, let outgoing {
                payload.copyBytes(to: outgoing.base.assumingMemoryBound(to: UInt8.self), count: payload.count)
                inUse = true
                size |= DockPixels.flag
            }
            var frame = Data(capacity: 8 + header.count)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: size.littleEndian) { frame.append(contentsOf: $0) }
            frame.append(header)
            guard writeAll(frame),
                  reader < 0 || kafes_dock_send_reader(fd, reader) != 0,
                  size & DockPixels.flag != 0 || writeAll(payload) else {
                shutDown()
                return
            }
        }
    }

    /// Called on the main queue after previously submitted writes finish.
    func afterWrites(_ completion: @escaping () -> Void) {
        writes.async { [self] in
            guard !isClosed else { return }
            DispatchQueue.main.async(execute: completion)
        }
    }

    /// Closes the socket; the other end sees the end of the stream.
    func close() {
        shutDown()
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Shuts the socket down once. Under the lock, so it cannot race the reading thread
    /// closing the descriptor, whose number may then belong to another socket.
    private func shutDown() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        deliveries.cancel()
        Darwin.shutdown(fd, SHUT_RDWR)
    }

    private func readLoop() {
        var incoming: DockPixels?
        while let lengths = readExactly(8) {
            let messageLength = Int(lengths.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            let size = lengths.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
            }.littleEndian
            if messageLength == 0, size == 0, Incoming.self == DockRequest.self {
                writes.async { [self] in inUse = false }
                continue
            }
            let payloadLength = Int(size & ~DockPixels.flag)
            guard messageLength <= Self.maxMessage, payloadLength <= Self.maxPayload,
                  let header = readExactly(messageLength),
                  let message = try? JSONDecoder().decode(Incoming.self, from: header)
            else {
                break
            }
            let payload: Data
            if size & DockPixels.flag != 0 {
                guard case .pixels = message as? DockCommand,
                      payloadLength > 0, payloadLength <= DockPixels.capacity else { break }
                if incoming == nil { incoming = kafes_dock_receive(fd).map(DockPixels.init) }
                guard let incoming else { break }
                // Data may mutate its backing storage. The sender won't touch
                // this slot until the last reference goes away, even after close.
                payload = Data(bytesNoCopy: incoming.base, count: payloadLength, deallocator: .custom { [weak self, incoming] _, _ in
                    withExtendedLifetime(incoming) {}
                    self?.releasePixels()
                })
            } else {
                guard let inline = readExactly(payloadLength) else { break }
                payload = inline
            }
            let bytes: Int
            if case let .scroll(_, move) = message as? DockCommand {
                guard payloadLength == Int(move.region.height) * MemoryLayout<UInt16>.size else { break }
                bytes = messageLength + max(payloadLength, move.paintBytes)
            } else {
                bytes = messageLength + payloadLength
            }
            guard deliveries.reserve(bytes) else { break }
            DispatchQueue.main.async { [weak self, deliveries] in
                defer { deliveries.release(bytes) }
                self?.onMessage?(message, payload)
            }
        }
        shutDown()
        // Pending writes fail fast on the shut-down socket; then nothing uses it any more.
        writes.sync {}
        Darwin.close(fd)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let handler = onClose
            onClose = nil
            onMessage = nil
            handler?()
        }
    }

    private func releasePixels() {
        writes.async { [self] in
            if !isClosed, !writeAll(Data(count: 8)) { shutDown() }
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let result = read(fd, buffer.baseAddress! + done, count - done)
                if result > 0 {
                    done += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return complete ? data : nil
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let result = write(fd, buffer.baseAddress! + done, buffer.count - done)
                if result > 0 {
                    done += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// Accepts Dock app connections. Make one per app run.
final class DockListener {
    let path: String
    private let fd: Int32

    /// Called on the main queue with each new connection, not yet started.
    var onConnection: ((DockChannel<DockRequest>) -> Void)?

    init?(path: String) {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard var address = DockChannel<DockRequest>.socketAddress(path),
              withUnsafePointer(to: &address, {
                  $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                  }
              }) == 0,
              chmod(path, 0o600) == 0,
              listen(fd, 16) == 0
        else {
            Darwin.close(fd)
            unlink(path)
            return nil
        }
        let thread = Thread { [fd, weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, let onConnection = self.onConnection else {
                        Darwin.close(client)
                        return
                    }
                    onConnection(DockChannel(fd: client))
                }
            }
        }
        thread.name = "kafes-dock-accept"
        thread.start()
    }

    /// Removes the socket file. The listener lives as long as the app, so its socket
    /// closes when the app exits.
    func removeSocketFile() {
        unlink(path)
    }
}
