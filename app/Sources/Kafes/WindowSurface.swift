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
    /// Columns with their rows in other places in memory, from left to right. Scrolling changes
    /// `rows`, the place of each row, and copies only the rows that are now there twice.
    private struct Strip {
        var columns: Range<Int>
        var rows: [Int]
    }
    private var strips: [Strip] = []
    /// A program can scroll with and without its margins and scroll bar in turn, which needs a few.
    private static let maxStrips = 16
    var allocationSize: Int { storage?.allocationSize ?? context.bytesPerRow * height }

    /// Pictures that the bitmap lacks, from the oldest to the newest. Their regions do not overlap. The
    /// bitmap gets them when something needs their pixels, and what is painted over them cuts them.
    private var pictures: [(picture: WindowPicture, regions: [CGRect])] = []
    private static let maxPictures = 4
    private static let maxRegions = 128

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

    /// Shows parts of a picture from here on. Returns `false` if they do not fit the surface.
    func show(_ picture: WindowPicture, in regions: [CGRect]) -> Bool {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard !regions.isEmpty, regions.count <= Self.maxRegions,
              regions.allSatisfy({
                  !$0.isEmpty && bounds.contains($0) && $0 == $0.integral
                      && picture.covers($0, contentWidth: width, contentHeight: height)
              }) else { return false }
        // The bitmap does not have the alpha of an opaque picture yet, which this one is to keep.
        if !picture.isOpaque, pictures.contains(where: { old in
            old.picture.isOpaque && old.regions.contains { region in regions.contains { $0.intersects(region) } }
        }) { settlePictures() }
        regions.forEach(cutPictures)
        pictures.append((picture, regions))
        // The GPU finds the alpha of a row where the row is in memory.
        settleRows()
        // In the background, the next one usually hides this before anything needs its pixels.
        if storage == nil || PictureRenderer.shared == nil || WindowPicture.isOverLimit || pictures.count > Self.maxPictures
            || pictures.reduce(0, { $0 + $1.regions.count }) > Self.maxRegions {
            settlePictures()
        }
        return true
    }

    /// Forgets what pictures show within `rect`, which other pixels replace.
    private func cutPictures(_ rect: CGRect) {
        guard !pictures.isEmpty else { return }
        for index in pictures.indices where pictures[index].regions.contains(where: { $0.intersects(rect) }) {
            pictures[index].regions = pictures[index].regions.flatMap { $0.subtracting(rect) }
        }
        pictures.removeAll { $0.regions.isEmpty }
        if pictures.reduce(0, { $0 + $1.regions.count }) > Self.maxRegions { settlePictures() }
    }

    /// Puts the pictures into the bitmap, for whoever reads it.
    func settlePictures() {
        guard !pictures.isEmpty else { return }
        let parts = pictures
        pictures.removeAll()
        settleRows()
        if let storage, PictureRenderer.current?.settle(parts, into: storage) == true { return }
        guard let base = context.data else { return }
        if let storage, storage.lock(options: [], seed: nil) != 0 { return }
        defer { _ = storage?.unlock(options: [], seed: nil) }
        for (picture, regions) in parts {
            for region in regions {
                picture.convert(region, contentWidth: width, contentHeight: height, into: base, stride: context.bytesPerRow)
            }
        }
    }

    /// Completes a display buffer on the GPU. Only what pictures leave uncovered comes from the bitmap.
    private func paintPictures(into image: IOSurface, dirty: [CGRect]) -> Bool {
        guard let storage, let renderer = PictureRenderer.current else { return false }
        var rest = dirty.filter { !$0.isEmpty }
        for region in pictures.flatMap(\.regions) { rest = rest.flatMap { $0.subtracting(region) } }
        let parts = pictures.compactMap { part -> (picture: WindowPicture, regions: [CGRect])? in
            let regions = part.regions.filter { region in dirty.contains { $0.intersects(region) } }
            return regions.isEmpty ? nil : (part.picture, regions)
        }
        return copy(to: image, dirty: rest) && (parts.isEmpty || renderer.paint(parts, over: storage, into: image))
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
        if !pictures.isEmpty {
            if scroll == nil, paintPictures(into: image, dirty: buffers[index].dirty) {
                buffers[index].dirty.removeAll(keepingCapacity: true)
                buffers[index].gridPixels = 0
                return .ready(image)
            }
            settlePictures()
        }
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
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // None of them overlap, apart from those that copy the same pixels to the same place.
        var copies: [Copy] = []
        func copyRect(_ region: CGRect, from source: IOSurface, offset: Int = 0) {
            if !region.isEmpty { copies.append(Copy(region: region, source: source, offset: offset)) }
        }
        var unknown: (regions: [CGRect], row: Int) = ([], 0)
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
            // Only the strip that the bitmap lacks needs the previous presentation, if that has it.
            // No third full-frame snapshot.
            let area = scroll.viewport
            guard let previous, previous !== destination, previous.width == width, previous.height == height,
                  previous.bytesPerElement == 4, bounds.contains(area), area == area.integral,
                  abs(scroll.remaining) <= Int(area.height) else { return false }
            let parts = area.divided(atDistance: CGFloat(abs(scroll.remaining)),
                                     from: scroll.remaining > 0 ? .minYEdge : .maxYEdge)
            let known = parts.slice.intersection(area.intersection(scroll.shown ?? area).offsetBy(dx: 0, dy: CGFloat(-scroll.advance)))
            unknown = (parts.slice.subtracting(known), Int(scroll.remaining > 0 ? area.minY : area.maxY - 1))
            copyRect(known, from: previous, offset: scroll.advance)
            copyRect(parts.remainder, from: storage, offset: -scroll.remaining)
        }
        // The processor of an iPhone needs most of a refresh at 120 Hz for a page.
        let pixels = copies.reduce(0) { $0 + $1.region.width * $1.region.height }
        let isCopied = pixels >= Self.leastForGPU && PictureRenderer.current?.copy(copies.flatMap(rows), into: destination) == true
        if isCopied && unknown.regions.isEmpty { return true }

        guard storage.lock(options: .readOnly, seed: nil) == 0 else { return false }
        defer { _ = storage.unlock(options: .readOnly, seed: nil) }
        guard destination.lock(options: [], seed: nil) == 0 else { return false }
        defer { _ = destination.unlock(options: [], seed: nil) }
        let dst = destination.baseAddress, dstStride = destination.bytesPerRow
        for region in unknown.regions { fill(region, like: unknown.row, at: dst, stride: dstStride) }
        guard !isCopied else { return true }
        for copy in copies {
            let (left, top) = (Int(copy.region.minX), Int(copy.region.minY)), source = copy.source
            let first = top + copy.offset, target = dst + top * dstStride + left * 4
            if source === storage {
                read(rows: first..<(first + Int(copy.region.height)), columns: left..<Int(copy.region.maxX),
                     from: storage.baseAddress, to: target, stride: dstStride)
                continue
            }
            guard source.lock(options: .readOnly, seed: nil) == 0 else { return false }
            defer { _ = source.unlock(options: .readOnly, seed: nil) }
            Self.copyRows(from: source.baseAddress + first * source.bytesPerRow + left * 4, stride: source.bytesPerRow,
                          to: target, stride: dstStride, bytes: Int(copy.region.width) * 4, rows: Int(copy.region.height))
        }
        return true
    }

    private struct Copy {
        let region: CGRect
        let source: IOSurface
        /// How much further down the rows are in the source.
        let offset: Int
    }

    /// In pixels. The GPU takes a while to start.
    private static let leastForGPU = 1_000_000.0

    /// Where the rows of a copy are in memory.
    private func rows(of copy: Copy) -> [PictureRenderer.Rows] {
        let top = Int(copy.region.minY), first = top + copy.offset, sources = first..<(first + Int(copy.region.height))
        func part(_ columns: Range<Int>, _ rows: [UInt16]) -> PictureRenderer.Rows {
            PictureRenderer.Rows(source: copy.source, left: columns.lowerBound, top: top, width: columns.count, rows: rows)
        }
        let columns = Int(copy.region.minX)..<Int(copy.region.maxX)
        guard copy.source === storage else { return [part(columns, sources.map { UInt16($0) })] }
        var result: [PictureRenderer.Rows] = []
        forEachPart(of: columns) { columns, places in
            result.append(part(columns, places.map { places in sources.map { UInt16(places[$0]) } } ?? sources.map { UInt16($0) }))
        }
        return result
    }

    /// Gives `region` the color that most of a row of the bitmap has, which usually is that of the page.
    private func fill(_ region: CGRect, like row: Int, at base: UnsafeMutableRawPointer, stride: Int) {
        guard let storage, !region.isEmpty else { return }
        let width = Int(region.width), left = Int(region.minX)
        var line = [UInt32](repeating: 0, count: width)
        line.withUnsafeMutableBytes {
            guard let target = $0.baseAddress else { return }
            read(rows: row..<(row + 1), columns: left..<(left + width), from: storage.baseAddress, to: target, stride: width * 4)
        }
        var counts: [UInt32: Int] = [:]
        for x in Swift.stride(from: 0, to: width, by: 8) { counts[line[x], default: 0] += 1 }
        // Always the same of several, or it would flicker.
        guard var color = counts.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key else { return }
        for y in Int(region.minY)..<Int(region.maxY) {
            memset_pattern4(base + y * stride + left * 4, &color, width * 4)
        }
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

    /// Splits columns where the places of their rows differ. `rows` is `nil` if nothing moved.
    private func forEachPart(of columns: Range<Int>, _ body: (_ columns: Range<Int>, _ rows: [Int]?) -> Void) {
        var left = columns.lowerBound
        for strip in strips {
            let part = strip.columns.clamped(to: left..<columns.upperBound)
            guard !part.isEmpty else { continue }
            if left < part.lowerBound { body(left..<part.lowerBound, nil) }
            body(part, strip.rows)
            left = part.upperBound
        }
        if left < columns.upperBound { body(left..<columns.upperBound, nil) }
    }

    private func read(rows: Range<Int>, columns: Range<Int>, from base: UnsafeRawPointer,
                      to target: UnsafeMutableRawPointer, stride: Int) {
        let rowBytes = context.bytesPerRow
        forEachPart(of: columns) { part, places in
            let source = base + part.lowerBound * 4
            let target = target + (part.lowerBound - columns.lowerBound) * 4
            if let places {
                for (index, row) in rows.enumerated() {
                    memcpy(target + index * stride, source + places[row] * rowBytes, part.count * 4)
                }
            } else {
                Self.copyRows(from: source + rows.lowerBound * rowBytes, stride: rowBytes,
                              to: target, stride: stride, bytes: part.count * 4, rows: rows.count)
            }
        }
    }

    /// Moves all rows to their own places, as Core Graphics expects them.
    private func settleRows() {
        guard !strips.isEmpty, let base = context.data else { return }
        if let storage, storage.lock(options: [], seed: nil) != 0 { return }
        defer { _ = storage?.unlock(options: [], seed: nil) }
        let rowBytes = context.bytesPerRow
        withUnsafeTemporaryAllocation(byteCount: rowBytes, alignment: 16) { saved in
            guard let saved = saved.baseAddress else { return }
            for var strip in strips {
                let start = base + strip.columns.lowerBound * 4
                let bytes = strip.columns.count * 4
                for first in 0..<height where strip.rows[first] != first {
                    memcpy(saved, start + first * rowBytes, bytes)
                    var row = first
                    while strip.rows[row] != first {
                        let next = strip.rows[row]
                        memcpy(start + row * rowBytes, start + next * rowBytes, bytes)
                        strip.rows[row] = row
                        row = next
                    }
                    memcpy(start + row * rowBytes, saved, bytes)
                    strip.rows[row] = row
                }
            }
            strips.removeAll()
        }
    }

    /// Makes strips of exactly `columns`, so that they can scroll without the others.
    private func splitStrips(for columns: Range<Int>) {
        var result: [Strip] = []
        forEachPart(of: 0..<width) { part, rows in
            let inside = part.clamped(to: columns)
            if inside.isEmpty {
                if let rows { result.append(Strip(columns: part, rows: rows)) }
                return
            }
            if let rows, part.lowerBound < inside.lowerBound {
                result.append(Strip(columns: part.lowerBound..<inside.lowerBound, rows: rows))
            }
            result.append(Strip(columns: inside, rows: rows ?? Array(0..<height)))
            if let rows, inside.upperBound < part.upperBound {
                result.append(Strip(columns: inside.upperBound..<part.upperBound, rows: rows))
            }
        }
        strips = result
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
        cutPictures(region.cgRect)
        if let storage, storage.lock(options: [], seed: nil) != 0 { return false }
        defer { _ = storage?.unlock(options: [], seed: nil) }
        let rowBytes = context.bytesPerRow
        bgra.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            forEachPart(of: left..<(left + regionWidth)) { part, places in
                let source = sourceBase + (part.lowerBound - left) * 4
                let target = base + part.lowerBound * 4
                if let places {
                    for row in 0..<regionHeight {
                        memcpy(target + places[top + row] * rowBytes, source + row * regionWidth * 4, part.count * 4)
                    }
                } else {
                    Self.copyRows(from: source, stride: regionWidth * 4, to: target + top * rowBytes, stride: rowBytes,
                                  bytes: part.count * 4, rows: regionHeight)
                }
            }
        }
        return true
    }

    /// Fractional scaling can repeat a source row, so this takes a list of them.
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
            // The rows that move, and those that they come from.
            let sources = (0..<count).map(source)
            let first = min(top, sources.min() ?? top), last = max(top + count - 1, sources.max() ?? top)
            let band = CGRect(x: left, y: first, width: columns, height: last - first + 1)
            if pictures.contains(where: { $0.regions.contains { $0.intersects(band) } }) { settlePictures() }
            if strips.count > Self.maxStrips {
                settleRows()
                guard strips.isEmpty else { return false }
            }
            if let storage, storage.lock(options: [], seed: nil) != 0 { return false }
            defer { _ = storage?.unlock(options: [], seed: nil) }
            let moved = left..<(left + columns)
            splitStrips(for: moved)
            let stride = context.bytesPerRow
            var isShown = [Bool](repeating: false, count: height)
            for index in strips.indices where moved.contains(strips[index].columns.lowerBound) {
                let old = strips[index].rows
                var places = old
                for i in 0..<count { places[top + i] = old[source(i)] }
                // Rows that now have the same place get copies, in the places that no row has.
                for row in 0..<height { isShown[row] = false }
                var repeated: [Int] = []
                for row in 0..<height {
                    if isShown[places[row]] { repeated.append(row) } else { isShown[places[row]] = true }
                }
                let start = base + strips[index].columns.lowerBound * 4
                let bytes = strips[index].columns.count * 4
                var free = 0
                for row in repeated {
                    while isShown[free] { free += 1 }
                    memcpy(start + free * stride, start + places[row] * stride, bytes)
                    places[row] = free
                    free += 1
                }
                strips[index].rows = places
            }
            return true
        }
    }

    /// Tightly packed BGRA pixels, top row first, without any IOSurface padding.
    func bgra(rows: Range<Int>, columns: Range<Int>? = nil) -> Data {
        let rows = rows.clamped(to: 0..<height)
        let columns = (columns ?? 0..<width).clamped(to: 0..<width)
        guard let base = context.data, !rows.isEmpty, !columns.isEmpty else { return Data() }
        settlePictures()
        let packed = columns.count * 4
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return Data() }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        var data = Data(count: rows.count * packed)
        data.withUnsafeMutableBytes { target in
            guard let targetBase = target.baseAddress else { return }
            read(rows: rows, columns: columns, from: base, to: targetBase, stride: packed)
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
        settlePictures()
        settleRows()
        guard strips.isEmpty else { return nil }
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return nil }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        return context.makeImage()
    }

    /// The pixel at (`x`, `y`) as `0x00RRGGBB`.
    func pixel(x: Int, y: Int) -> UInt32? {
        guard (0..<width).contains(x), (0..<height).contains(y), let base = context.data else {
            return nil
        }
        settlePictures()
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return nil }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        let row = strips.first { $0.columns.contains(x) }?.rows[y] ?? y
        return base.load(fromByteOffset: row * context.bytesPerRow + x * 4, as: UInt32.self) & 0x00FF_FFFF
    }
}

private extension CGRect {
    /// Up to four parts of the rectangle that are not in `hole`.
    func subtracting(_ hole: CGRect) -> [CGRect] {
        let common = intersection(hole)
        guard !common.isEmpty else { return [self] }
        return [
            CGRect(x: minX, y: minY, width: width, height: common.minY - minY),
            CGRect(x: minX, y: common.minY, width: common.minX - minX, height: common.height),
            CGRect(x: common.maxX, y: common.minY, width: maxX - common.maxX, height: common.height),
            CGRect(x: minX, y: common.maxY, width: width, height: maxY - common.maxY),
        ].filter { !$0.isEmpty }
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
