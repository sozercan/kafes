import CKafes
import Foundation
import Metal

#if os(macOS)
/// Memory for one picture that Kafes and a Dock app both have, and nobody else.
final class PictureMemory {
    static let capacity = Int(KAFES_DOCK_CAPACITY)
    let base: UnsafeMutableRawPointer
    /// `nil` if the GPU cannot use it.
    let buffer: MTLBuffer?

    init(_ base: UnsafeMutableRawPointer) {
        self.base = base
        // The GPU can still use the buffer when nothing else does, so the memory goes with it.
        buffer = PictureRenderer.shared?.device.makeBuffer(bytesNoCopy: base, length: Self.capacity,
                                                           options: .storageModeShared) { munmap($0, $1) }
    }

    deinit { if buffer == nil { munmap(base, Self.capacity) } }
}

/// A picture in shared memory. Whoever releases it last gives the memory back for the next one.
final class SharedPicture {
    let slot: Int
    let layout: PictureLayout
    private let memory: PictureMemory
    private let onRelease: () -> Void

    var base: UnsafeRawPointer { UnsafeRawPointer(memory.base) }
    var buffer: MTLBuffer? { memory.buffer }

    init(slot: Int, layout: PictureLayout, memory: PictureMemory, onRelease: @escaping () -> Void) {
        self.slot = slot
        self.layout = layout
        self.memory = memory
        self.onRelease = onRelease
    }

    deinit { onRelease() }
}

/// The memory for pictures that Kafes sends to one Dock app.
///
/// A slot is free, held by a picture that waits to be sent, or with the Dock app until that says
/// that it is done.
final class PictureSlots {
    /// Two for each of a few windows that play at once: the one on screen, and the next.
    static let limit = 6

    private struct Slot {
        let memory: PictureMemory
        /// Goes to the Dock app with the first picture.
        var reader: Int32
        var isFree = true
    }

    private let lock = NSLock()
    private var slots: [Slot] = []

    deinit { slots.filter { $0.reader >= 0 }.forEach { Darwin.close($0.reader) } }

    /// A picture that is on its way into shared memory.
    final class Copy {
        let slot: Int
        let layout: PictureLayout
        fileprivate let commands: MTLCommandBuffer
        fileprivate weak var slots: PictureSlots?
        fileprivate var isSent = false

        fileprivate init(slot: Int, layout: PictureLayout, commands: MTLCommandBuffer, slots: PictureSlots) {
            self.slot = slot
            self.layout = layout
            self.commands = commands
            self.slots = slots
        }

        /// A picture that something newer replaced before it was sent.
        deinit {
            guard !isSent, let slots else { return }
            // The GPU can still write there. Windows must not wait for that.
            DispatchQueue.global(qos: .userInitiated).async { [commands, slot] in
                commands.waitUntilCompleted()
                slots.release(slot)
            }
        }
    }

    /// Starts to copy a decoded picture, or returns `nil` if the Dock app still has all others.
    func copy(_ picture: WindowPicture) -> Copy? {
        guard PictureLayout(width: picture.width, height: picture.height).fits(PictureMemory.capacity), let renderer = PictureRenderer.shared,
              let (index, memory) = claim() else { return nil }
        guard let buffer = memory.buffer, let (commands, layout) = renderer.copy(picture, into: buffer) else {
            release(index)
            return nil
        }
        return Copy(slot: index, layout: layout, commands: commands, slots: self)
    }

    private func claim() -> (Int, PictureMemory)? {
        lock.lock()
        defer { lock.unlock() }
        if let index = slots.firstIndex(where: \.isFree) {
            slots[index].isFree = false
            return (index, slots[index].memory)
        }
        guard slots.count < Self.limit else { return nil }
        var reader: Int32 = -1
        guard let memory = kafes_dock_create(&reader).map(PictureMemory.init) else { return nil }
        guard memory.buffer != nil else {
            Darwin.close(reader)
            return nil
        }
        slots.append(Slot(memory: memory, reader: reader, isFree: false))
        return (slots.count - 1, memory)
    }

    /// Waits for the copy, which then belongs to the Dock app. Returns the descriptor to send with a
    /// slot that the Dock app does not know, or -1, and `nil` if the GPU failed.
    func send(_ copy: Copy) -> Int32? {
        copy.commands.waitUntilCompleted()
        guard copy.commands.status == .completed else { return nil }
        copy.isSent = true
        lock.lock()
        defer { lock.unlock() }
        let reader = slots[copy.slot].reader
        slots[copy.slot].reader = -1
        return reader
    }

    /// Returns `false` for a slot that is not in use, which only a broken Dock app names.
    @discardableResult
    func release(_ index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard slots.indices.contains(index), !slots[index].isFree else { return false }
        slots[index].isFree = true
        return true
    }
}
#endif

/// What a window shows of a picture, on its way from the session to the window, which can be in a Dock app.
struct PictureUpdate: Codable, Equatable {
    /// In content pixels. They do not overlap.
    let regions: [KafesRect]
    let mappedWidth: Int
    let mappedHeight: Int
    let isOpaque: Bool
    var layout: PictureLayout
    /// Where a Dock app finds the picture.
    var slot: Int?
    /// The picture itself, which each process has for itself.
    var picture: WindowPicture?
    #if os(macOS)
    var copy: PictureSlots.Copy?
    #endif

    private enum CodingKeys: CodingKey { case regions, mappedWidth, mappedHeight, isOpaque, layout, slot }

    init(_ picture: WindowPicture, regions: [KafesRect]) {
        self.regions = regions
        self.picture = picture
        mappedWidth = picture.mappedWidth
        mappedHeight = picture.mappedHeight
        isOpaque = picture.isOpaque
        layout = PictureLayout(width: picture.width, height: picture.height)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.regions == rhs.regions && lhs.mappedWidth == rhs.mappedWidth && lhs.mappedHeight == rhs.mappedHeight
            && lhs.isOpaque == rhs.isOpaque && lhs.layout == rhs.layout && lhs.slot == rhs.slot && lhs.picture === rhs.picture
    }

    /// Whether nothing is left to see of `other` with this picture over it.
    func covers(_ other: PictureUpdate) -> Bool {
        // This one can keep the alpha that an opaque picture sets.
        (isOpaque || !other.isOpaque) && other.regions.allSatisfy { region in regions.contains { $0.cgRect.contains(region.cgRect) } }
    }
}
