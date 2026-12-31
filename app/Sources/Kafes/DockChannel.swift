import CKafes
import Foundation

/// Each endpoint can only send the other endpoint's message type.
protocol DockMessage: Codable, Sendable {
    associatedtype Reply: DockMessage where Reply.Reply == Self
    var update: WindowEvent? { get }
}

enum DockCommand: DockMessage, Equatable {
    typealias Reply = DockRequest

    /// The first message: the app's name, the desktop it shares with Kafes, whether Mac text
    /// editing shortcuts become their Windows equivalents, and whether windows take Mac files.
    case setup(name: String, geometry: DesktopGeometry, textShortcuts: Bool, takesFiles: Bool)
    /// The Mac's displays changed, and the shared desktop with them.
    case geometry(DesktopGeometry)
    case display(WindowEvent)
    /// Come to the front: Windows activated one of this app's windows.
    case activate
    /// Let another Dock app come to the front.
    case yieldActivation(bundleID: String)
    /// Where a window from an earlier Dock app process belongs after full screen.
    case home(id: UInt32, RemoteWindow.Home)
    /// Whether the app is in the Start menu of Kafes, or `nil` if it cannot be.
    case startMenu(kept: Bool?)

    var update: WindowEvent? {
        if case let .display(event) = self { return event }
        return nil
    }
}

/// A message from a Dock app to Kafes.
enum DockRequest: DockMessage, Equatable {
    typealias Reply = DockCommand
    var update: WindowEvent? { nil }

    /// The first message: which app this process is.
    case hello(key: String)
    case input(RemoteInput)
    /// This app let `bundleID` come to the front, as Kafes asked.
    case yielded(bundleID: String)
    /// Where a window belongs after full screen, or that it is there.
    case home(id: UInt32, RemoteWindow.Home?)
    /// Keep this app in the Start menu of Kafes, or remove it. Kafes knows which app it is.
    case keepInStartMenu(Bool)
    /// The user dropped Mac files on a window.
    case dropped([URL], window: UInt32)
}

/// The producer and the proxy take turns owning one large paint at a time.
/// Keep the mapping alive even if a message outlives its socket. `PictureSlots` has more of them, for
/// what the GPU of either process reads or writes.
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
/// The first message with a picture in a new slot carries a descriptor too. A zero length and the number
/// of the slot, from one, release that.
/// Reads happen on a thread of their own and are delivered on the
/// main queue; writes happen in order on a serial queue, so a slow reader never blocks the
/// main thread.
final class DockChannel<Incoming: DockMessage> {
    private static var maxMessage: Int { 1 << 20 }
    private static var maxPayload: Int { 1 << 28 }

    private let fd: Int32
    private let writes = DispatchQueue(label: "dev.kafes.dock.write")
    private let lock = NSLock()
    private let deliveries = DeliveryBudget()
    private var closed = false
    private var started = false
    // Confined to the writer queue. A busy slot never blocks subsequent messages.
    private enum Slot {
        case unallocated, unavailable
        case ready(DockPixels), busy(DockPixels)
    }
    private var slot = Slot.unallocated
    /// Where pictures wait for the other end.
    let pictures = PictureSlots()

    /// Called on the main queue with the complete message.
    var onMessage: ((Incoming) -> Void)?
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
        dockSocket(path, Foundation.connect).map(DockChannel.init)
    }

    /// Starts delivering messages. The reading thread owns the socket from here on and
    /// closes it when the stream ends.
    func start() {
        started = true
        let thread = Thread { [self] in readLoop() }
        thread.name = "kafes-dock-read"
        thread.start()
    }

    func send(_ message: Incoming.Reply) {
        // Each event has at most one Data field. Keep the bytes out of JSON (and base64).
        let payload = message.update?.payload ?? Data()
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, encoder in
            var field = encoder.singleValueContainer()
            try field.encode(data.count)
        }
        guard let header = try? encoder.encode(message),
              header.count <= Self.maxMessage, payload.count <= Self.maxPayload else {
            close()
            return
        }
        writes.async { [self] in
            guard !isClosed else { return }
            var reader: Int32 = -1
            defer { if reader >= 0 { Darwin.close(reader) } }
            var size = UInt32(payload.count)
            if case let .windowPicture(_, _, _, update) = message.update {
                // Without the picture, what follows would be painted over the wrong pixels.
                guard let copy = update.copy, let descriptor = pictures.send(copy) else {
                    close()
                    return
                }
                reader = descriptor
            }
            if case .windowPixels = message.update, payload.count >= 256 << 10, payload.count <= DockPixels.capacity {
                if case .unallocated = slot {
                    slot = kafes_dock_create(&reader).map { .ready(DockPixels($0)) } ?? .unavailable
                }
                if case let .ready(pixels) = slot {
                    payload.copyBytes(to: pixels.base.assumingMemoryBound(to: UInt8.self), count: payload.count)
                    slot = .busy(pixels)
                    size |= DockPixels.flag
                }
            }
            var frame = Data(capacity: 8 + header.count)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: size.littleEndian) { frame.append(contentsOf: $0) }
            frame.append(header)
            guard writeAll(frame),
                  reader < 0 || kafes_dock_send_reader(fd, reader) != 0,
                  size & DockPixels.flag != 0 || writeAll(payload) else {
                close()
                return
            }
        }
    }

    /// Called on the main queue after previously submitted writes finish.
    func afterWrites(_ completion: @escaping @MainActor @Sendable () -> Void) {
        writes.async { [self] in
            guard !isClosed else { return }
            DispatchQueue.main.async(execute: completion)
        }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    /// Shuts the socket down once. Under the lock, so it cannot race the reading thread
    /// closing the descriptor, whose number may then belong to another socket.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        deliveries.cancel()
        Darwin.shutdown(fd, SHUT_RDWR)
    }

    private func readLoop() {
        var incoming: DockPixels?
        var memories: [Int: PictureMemory] = [:]
        while let lengths = readExactly(8) {
            let messageLength = Int(lengths.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
            let size = lengths.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
            }.littleEndian
            if messageLength == 0, size == 0, Incoming.self == DockRequest.self {
                writes.async { [self] in
                    if case let .busy(pixels) = slot { slot = .ready(pixels) }
                }
                continue
            }
            if messageLength == 0, Incoming.self == DockRequest.self {
                guard size <= UInt32(PictureSlots.limit), pictures.release(Int(size) - 1) else { break }
                continue
            }
            let payloadLength = Int(size & ~DockPixels.flag)
            guard messageLength > 0, messageLength <= Self.maxMessage, payloadLength <= Self.maxPayload,
                  payloadLength == 0 || Incoming.self == DockCommand.self,
                  let header = readExactly(messageLength) else { break }
            let payload: Data
            if size & DockPixels.flag != 0 {
                guard payloadLength > 0, payloadLength <= DockPixels.capacity else { break }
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
            guard deliver(header, payload: payload, shared: size & DockPixels.flag != 0, memories: &memories) else { break }
        }
        close()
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

    private func deliver(_ header: Data, payload: Data, shared: Bool, memories: inout [Int: PictureMemory]) -> Bool {
        let decoder = JSONDecoder()
        decoder.dataDecodingStrategy = .custom { decoder in
            let field = try decoder.singleValueContainer()
            guard try field.decode(Int.self) == payload.count else {
                throw DecodingError.dataCorruptedError(in: field, debugDescription: "Wrong Dock payload length")
            }
            return payload
        }
        guard var message = try? decoder.decode(Incoming.self, from: header),
              (message.update?.payload.count ?? 0) == payload.count else { return false }
        if shared { guard case .windowPixels = message.update else { return false } }
        if case let .windowScroll(_, move, rows) = message.update,
           rows.count != Int(move.region.height) * MemoryLayout<UInt16>.size { return false }
        if case let .windowPicture(id, width, height, update) = message.update {
            guard let picture = receive(update, memories: &memories),
                  let command = DockCommand.display(.windowPicture(id: id, contentWidth: width, contentHeight: height, picture))
                    as? Incoming else { return false }
            message = command
        }
        return deliveries.deliver(header.count + (message.update?.deliveryBytes ?? 0)) { [weak self] in
            self?.onMessage?(message)
        }
    }

    /// Finds the picture in shared memory, which goes back to the other end with its last reference.
    private func receive(_ update: PictureUpdate, memories: inout [Int: PictureMemory]) -> PictureUpdate? {
        guard let index = update.slot, (0..<PictureSlots.limit).contains(index),
              update.layout.fits(PictureMemory.capacity),
              let memory = memories[index] ?? kafes_dock_receive(fd).map(PictureMemory.init) else { return nil }
        memories[index] = memory
        let shared = SharedPicture(slot: index, layout: update.layout, memory: memory) { [weak self] in
            self?.releasePicture(index)
        }
        var update = update
        update.picture = WindowPicture(.shared(shared), mappedWidth: update.mappedWidth, mappedHeight: update.mappedHeight,
                                       isOpaque: update.isOpaque)
        return update.picture == nil ? nil : update
    }

    private func releasePicture(_ index: Int) {
        writes.async { [self] in
            var frame = Data(count: 4)
            withUnsafeBytes(of: UInt32(index + 1).littleEndian) { frame.append(contentsOf: $0) }
            if !isClosed, !writeAll(frame) { close() }
        }
    }

    private func releasePixels() {
        writes.async { [self] in
            if !isClosed, !writeAll(Data(count: 8)) { close() }
        }
    }

    private func readExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        let complete = data.withUnsafeMutableBytes { buffer in
            transfer(count) { read(fd, buffer.baseAddress! + $0, $1) }
        }
        return complete ? data : nil
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            transfer(buffer.count) { write(fd, buffer.baseAddress! + $0, $1) }
        }
    }

    private func transfer(_ count: Int, using io: (_ offset: Int, _ remaining: Int) -> Int) -> Bool {
        var done = 0
        while done < count {
            let result = io(done, count - done)
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { return false }
            done += result
        }
        return true
    }
}

/// Both ends use the same bounded Unix socket address.
func dockSocket(_ path: String, _ open: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            open(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else { Darwin.close(fd); return nil }
    return fd
}

extension DispatchSourceRead {
    /// Owns a nonblocking listening socket. Each client gets a blocking stream of its own.
    func acceptConnections(_ receive: @escaping @Sendable (Int32) -> Void) {
        let fd = Int32(handle)
        setCancelHandler { Darwin.close(fd) }
        setEventHandler {
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    return
                }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                _ = fcntl(client, F_SETFL, 0)
                receive(client)
            }
        }
        resume()
    }
}
