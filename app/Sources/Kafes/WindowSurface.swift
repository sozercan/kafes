import CKafes
import CoreGraphics
import Foundation
import IOSurface

/// Each destination row reads the same columns from a row of the previous bitmap.
/// The payload is a list of UInt16 source indices in top-to-bottom order.
struct WindowScroll: Codable, Equatable {
    let contentWidth: Int
    let contentHeight: Int
    let region: KafesRect

    // Bound queued work by the size of the equivalent paint, even for tiny commands.
    var paintBytes: Int {
        min(Int(region.width), 16384) * min(Int(region.height), 16384) * 4
    }
}

/// The pixels of one remote window: premultiplied BGRA, top row first.
final class WindowSurface {
    let width: Int
    let height: Int
    private let context: CGContext
    let storage: IOSurface?
    var allocationSize: Int { storage?.allocationSize ?? context.bytesPerRow * height }

    func matches(_ width: Int, _ height: Int) -> Bool { self.width == width && self.height == height }

    init?(width: Int, height: Int) {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else {
            return nil
        }
        // Use the actual IOSurface stride, including any driver padding. Core
        // Graphics allocates its own bitmap if the driver declines this size.
        let storage = Self.allocate(width: width, height: height)
        let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: storage?.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: storage?.bytesPerRow ?? 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: format
        ), context.data != nil else {
            return nil
        }
        self.width = width
        self.height = height
        self.storage = storage
        self.context = context
    }

    private static func allocate(width: Int, height: Int) -> IOSurface? {
        let surface = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: UInt32(0x42475241),
        ])
        // Without this, macOS shows the colors in the display's own space, which makes them
        // too vivid on a wide gamut display.
        surface?.setAttachment(CGColorSpace.sRGB, forKey: kIOSurfaceColorSpace as String)
        return surface
    }

    func makeDisplayBuffer() -> IOSurface? {
        guard storage != nil else { return nil }
        return Self.allocate(width: width, height: height)
    }

    // Keep the writable bitmap separate from the layers the compositor may
    // still be reading. Each spare only needs changes since its last use.
    struct Buffer {
        let storage: IOSurface
        fileprivate(set) var dirty: [CGRect]
        fileprivate(set) var gridPixels: CGFloat = 0
        private static let columns = 4
        private static let rows = 32

        mutating func invalidate(_ rect: CGRect) {
            if gridPixels > 0 {
                invalidateGrid(rect)
                return
            }
            // Merge strips and dense paints, but don't copy an entire window
            // just because the caret and the status bar changed together.
            for index in dirty.indices {
                let old = dirty[index]
                // A gap always adds pixels. Skip the union for scattered tiles
                // but keep touching edges eligible for merging into strips.
                if old.maxY < rect.minY || rect.maxY < old.minY ||
                    old.maxX < rect.minX || rect.maxX < old.minX { continue }
                let joined = old.union(rect)
                if joined.width * joined.height <= old.width * old.height + rect.width * rect.height {
                    dirty[index] = joined
                    return
                }
            }
            if dirty.count < Self.columns * Self.rows {
                dirty.append(rect)
            } else {
                invalidateGrid(rect)
            }
        }

        // On overflow, keep one bounding box per cell. Wide, shallow cells
        // favor contiguous row copies. A paint belongs to its top-left cell
        // but its entire extent must be copied, even across cell boundaries.
        private mutating func invalidateGrid(_ rect: CGRect) {
            let width = storage.width, height = storage.height
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            func add(_ paint: CGRect) {
                let region = paint.intersection(bounds)
                guard !region.isEmpty else { return }
                let x = Int(region.minX) * Self.columns / width
                let y = Int(region.minY) * Self.rows / height
                let index = y * Self.columns + x
                let old = dirty[index]
                let joined = old.union(region)
                gridPixels += joined.width * joined.height - old.width * old.height
                dirty[index] = joined
            }
            if gridPixels == 0 {
                let paints = dirty
                dirty = Array(repeating: .null, count: paints.count)
                for paint in paints { add(paint) }
            }
            add(rect)
            // Count overlaps too. At roughly a third of the surface, many
            // short row copies can already cost more than a full copy.
            if gridPixels * 3 >= CGFloat(width * height) {
                dirty = [bounds]
                gridPixels = 0
            }
        }
    }

    enum Frame {
        case ready(IOSurface)
        case busy
        case unavailable
    }

    /// Never write to the front buffer or one the compositor still reads.
    func frame(in buffers: inout [Buffer], replacing current: IOSurface?, limit: Int,
               scroll: ScrollMotion.Step? = nil) -> Frame {
        let index = buffers.firstIndex { $0.storage !== current && !$0.storage.isInUse } ?? buffers.count
        if index == buffers.count {
            guard index < limit else { return .busy }
            guard let storage = makeDisplayBuffer() else { return .unavailable }
            buffers.append(Buffer(storage: storage, dirty: [CGRect(x: 0, y: 0, width: width, height: height)]))
        }
        let image = buffers[index].storage
        guard copy(to: image, dirty: buffers[index].dirty, scroll: scroll, previous: current) else { return .unavailable }
        buffers[index].dirty.removeAll(keepingCapacity: true)
        buffers[index].gridPixels = 0
        // Intermediate scroll frames must return to the server bitmap before reuse.
        if let scroll { buffers[index].dirty.append(scroll.viewport) }
        return .ready(image)
    }

    /// Copy only the rows and columns changed since this buffer was last displayed.
    func copy(to destination: IOSurface, dirty: [CGRect],
              scroll: ScrollMotion.Step? = nil, previous: IOSurface? = nil) -> Bool {
        guard let storage, destination.width == width, destination.height == height,
              destination.bytesPerElement == 4 else { return false }
        guard !dirty.isEmpty || scroll != nil else { return true }
        guard storage.lock(options: .readOnly, seed: nil) == 0 else { return false }
        defer { _ = storage.unlock(options: .readOnly, seed: nil) }
        guard destination.lock(options: [], seed: nil) == 0 else { return false }
        defer { _ = destination.unlock(options: [], seed: nil) }
        let dst = destination.baseAddress
        let dstStride = destination.bytesPerRow
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        func copyRect(_ region: CGRect, from source: IOSurface, offset: Int = 0) {
            guard !region.isEmpty else { return }
            let left = Int(region.minX) * 4
            let top = Int(region.minY)
            Self.copyRows(from: source.baseAddress + (top + offset) * source.bytesPerRow + left,
                          stride: source.bytesPerRow,
                          to: dst + top * dstStride + left, stride: dstStride,
                          bytes: Int(region.width) * 4, rows: Int(region.height))
        }
        for rect in dirty {
            let region = rect.intersection(bounds).integral
            guard !region.isEmpty else { continue }
            guard let scroll, region.intersects(scroll.viewport) else {
                copyRect(region, from: storage)
                continue
            }
            // The moving interior is copied below. Only refresh the margins here.
            let inner = region.intersection(scroll.viewport)
            if inner == region { continue }
            copyRect(region.divided(atDistance: inner.minY - region.minY, from: .minYEdge).slice, from: storage)
            copyRect(region.divided(atDistance: region.maxY - inner.maxY, from: .maxYEdge).slice, from: storage)
            let band = CGRect(x: region.minX, y: inner.minY, width: region.width, height: inner.height)
            copyRect(band.divided(atDistance: inner.minX - band.minX, from: .minXEdge).slice, from: storage)
            copyRect(band.divided(atDistance: band.maxX - inner.maxX, from: .maxXEdge).slice, from: storage)
        }
        if let scroll {
            // Only the strip that's already scrolled off the server bitmap
            // needs the previous presentation. No third full-frame snapshot.
            let area = scroll.viewport
            guard let previous, previous !== destination, previous.width == width, previous.height == height,
                  previous.bytesPerElement == 4, bounds.contains(area), area == area.integral,
                  abs(scroll.advance) + abs(scroll.remaining) <= Int(area.height),
                  scroll.advance * scroll.remaining >= 0,
                  previous.lock(options: .readOnly, seed: nil) == 0 else { return false }
            defer { _ = previous.unlock(options: .readOnly, seed: nil) }
            let parts = area.divided(atDistance: CGFloat(abs(scroll.remaining)),
                                     from: scroll.remaining > 0 ? .minYEdge : .maxYEdge)
            copyRect(parts.slice, from: previous, offset: scroll.advance)
            copyRect(parts.remainder, from: storage, offset: -scroll.remaining)
        }
        return true
    }

    private static func copyRows(
        from source: UnsafeRawPointer, stride srcStride: Int,
        to target: UnsafeMutableRawPointer, stride dstStride: Int, bytes: Int, rows: Int
    ) {
        if srcStride == bytes, dstStride == bytes {
            memcpy(target, source, rows * bytes)
        } else {
            for row in 0..<rows {
                memcpy(target + row * dstStride, source + row * srcStride, bytes)
            }
        }
    }

    /// Copies `region.width * region.height` BGRA pixels into `region`. Returns false when
    /// the region does not fit the surface or the data is short.
    @discardableResult
    func write(region: KafesRect, bgra: Data) -> Bool {
        let (left, top) = (Int(region.x), Int(region.y))
        let (regionWidth, regionHeight) = (Int(region.width), Int(region.height))
        guard left >= 0, top >= 0, regionWidth > 0, regionHeight > 0,
              left + regionWidth <= width, top + regionHeight <= height,
              bgra.count >= regionWidth * regionHeight * 4,
              let base = context.data
        else {
            return false
        }
        if let storage, storage.lock(options: [], seed: nil) != 0 { return false }
        defer { _ = storage?.unlock(options: [], seed: nil) }
        let rowBytes = context.bytesPerRow
        bgra.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            Self.copyRows(from: sourceBase, stride: regionWidth * 4,
                          to: base + top * rowBytes + left * 4, stride: rowBytes,
                          bytes: regionWidth * 4, rows: regionHeight)
        }
        return true
    }

    /// Read the original rows in overlap-safe order. Fractional scaling can
    /// repeat a source row, so a single rectangular memmove is insufficient.
    @discardableResult
    func scroll(_ move: WindowScroll, rows: Data) -> Bool {
        let r = move.region
        let left = Int(r.x), top = Int(r.y), columns = Int(r.width), count = Int(r.height)
        guard width == move.contentWidth, height == move.contentHeight,
              left >= 0, top >= 0, columns > 0, count > 0, left + columns <= width, top + count <= height,
              rows.count == count * MemoryLayout<UInt16>.size, let base = context.data else { return false }
        return rows.withUnsafeBytes { bytes in
            func source(_ i: Int) -> Int {
                Int(bytes.loadUnaligned(fromByteOffset: i * MemoryLayout<UInt16>.size, as: UInt16.self))
            }
            let down = source(0) < top
            // Validate the whole move before changing a single pixel.
            for i in 0..<count {
                let row = source(i)
                guard row < height, down ? row < top + i : row > top + i else { return false }
            }
            if let storage, storage.lock(options: [], seed: nil) != 0 { return false }
            defer { _ = storage?.unlock(options: [], seed: nil) }
            let stride = context.bytesPerRow
            let start = base + left * 4
            for step in 0..<count {
                let i = down ? count - 1 - step : step
                memcpy(start + (top + i) * stride, start + source(i) * stride, columns * 4)
            }
            return true
        }
    }

    /// Tightly packed BGRA pixels, top row first, without any IOSurface padding.
    func bgra(rows: Range<Int>, columns: Range<Int>? = nil) -> Data {
        let rows = rows.clamped(to: 0..<height)
        let columns = (columns ?? 0..<width).clamped(to: 0..<width)
        guard let base = context.data, !rows.isEmpty, !columns.isEmpty else { return Data() }
        let rowBytes = context.bytesPerRow
        let packed = columns.count * 4
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return Data() }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        var data = Data(count: rows.count * packed)
        data.withUnsafeMutableBytes { target in
            guard let targetBase = target.baseAddress else { return }
            Self.copyRows(from: base + rows.lowerBound * rowBytes + columns.lowerBound * 4, stride: rowBytes,
                          to: targetBase, stride: packed, bytes: packed, rows: rows.count)
        }
        return data
    }

    /// Draw into an unflipped view. AppKit clips the destination, but taking a
    /// snapshot of the full bitmap would still copy every pixel for a caret.
    func draw(in target: CGContext, bounds: CGRect, dirtyRect: CGRect) {
        let dirty = bounds.intersection(dirtyRect)
        guard !dirty.isEmpty else { return }
        target.setBlendMode(.copy)
        target.interpolationQuality = .none
        let sx = CGFloat(width) / bounds.width
        let sy = CGFloat(height) / bounds.height
        // Round out in surface pixels, then map those exact edges back into
        // view coordinates. The bitmap's first row is at the top of the view.
        let left = Int(floor((dirty.minX - bounds.minX) * sx))
        let top = Int(floor((bounds.maxY - dirty.maxY) * sy))
        let columns = left..<min(width, Int(ceil((dirty.maxX - bounds.minX) * sx)))
        let rows = top..<min(height, Int(ceil((bounds.maxY - dirty.minY) * sy)))
        // For large repaints, use Core Graphics' full snapshot directly
        // instead of packing most of the bitmap into another buffer.
        if columns.count * rows.count < width * height / 2,
           let image = makeImage(rows: rows, columns: columns) {
            target.draw(image, in: CGRect(
                x: bounds.minX + CGFloat(columns.lowerBound) / sx,
                y: bounds.maxY - CGFloat(rows.upperBound) / sy,
                width: CGFloat(columns.count) / sx,
                height: CGFloat(rows.count) / sy
            ))
        } else if let image = makeImage() {
            target.draw(image, in: bounds)
        } else {
            target.clear(dirty)
        }
    }

    private func makeImage(rows: Range<Int>, columns: Range<Int>) -> CGImage? {
        guard let space = context.colorSpace else { return nil }
        return CGImage.bitmap(width: columns.count, height: rows.count, pixels: bgra(rows: rows, columns: columns),
                              space: space, format: context.bitmapInfo)
    }

    /// A snapshot of the pixels. Later writes do not change it.
    func makeImage() -> CGImage? {
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return nil }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        return context.makeImage()
    }

    /// The pixel at (`x`, `y`) as `0x00RRGGBB`.
    func pixel(x: Int, y: Int) -> UInt32? {
        guard (0..<width).contains(x), (0..<height).contains(y), let base = context.data else {
            return nil
        }
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return nil }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        return base.load(fromByteOffset: y * context.bytesPerRow + x * 4, as: UInt32.self) & 0x00FF_FFFF
    }
}

extension CGImage {
    /// Contiguous 32-bit rows. Window regions use the drawing context’s BGRA format,
    /// cursors and icons arrive from Windows as straight-alpha RGBA.
    static func bitmap(width: Int, height: Int, pixels: Data, space: CGColorSpace,
                       format: CGBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       interpolate: Bool = false) -> CGImage? {
        guard width > 0, height > 0, width <= pixels.count / 4 / height,
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space, bitmapInfo: format,
                       provider: provider, decode: nil, shouldInterpolate: interpolate, intent: .defaultIntent)
    }
}
