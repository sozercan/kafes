import CKafes
import CoreGraphics
import Foundation
import IOSurface

/// The pixels of one remote window: premultiplied BGRA, top row first.
final class WindowSurface {
    let width: Int
    let height: Int
    private let context: CGContext
    let storage: IOSurface?
    var allocationSize: Int { storage?.allocationSize ?? context.bytesPerRow * height }

    init?(width: Int, height: Int) {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else {
            return nil
        }
        // Use the actual IOSurface stride, including any driver padding. Core
        // Graphics allocates its own bitmap if the driver declines this size.
        let storage = IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: UInt32(0x42475241),
        ])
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
            for row in 0..<regionHeight {
                memcpy(
                    base + (top + row) * rowBytes + left * 4,
                    sourceBase + row * regionWidth * 4,
                    regionWidth * 4
                )
            }
        }
        return true
    }

    /// The pixels of `rows` as BGRA rows, top row first.
    func bgra(rows: Range<Int>) -> Data {
        let rows = rows.clamped(to: 0..<height)
        guard let base = context.data, !rows.isEmpty else { return Data() }
        let rowBytes = context.bytesPerRow
        if let storage, storage.lock(options: .readOnly, seed: nil) != 0 { return Data() }
        defer { _ = storage?.unlock(options: .readOnly, seed: nil) }
        var data = Data(count: rows.count * width * 4)
        data.withUnsafeMutableBytes { target in
            guard let targetBase = target.baseAddress else { return }
            for (index, row) in rows.enumerated() {
                memcpy(targetBase + index * width * 4, base + row * rowBytes, width * 4)
            }
        }
        return data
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
