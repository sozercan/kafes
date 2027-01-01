import CKafes
import CoreVideo
import Metal
import os

/// A decoded picture to show in parts of a window. The GPU reads it where the decoder, or for a
/// Dock app Kafes, wrote it.
final class WindowPicture {
    /// 8-bit luma, and chroma with a U and a V sample in turn at half the resolution.
    enum Planes {
        case decoded(CVPixelBuffer)
        #if os(macOS)
        case shared(SharedPicture)
        #endif
    }

    let planes: Planes
    let width: Int
    let height: Int
    /// The part of the remote surface that fills the content of the window. The picture starts in the same
    /// corner, and can be smaller.
    let mappedWidth: Int
    let mappedHeight: Int
    /// Otherwise the window keeps its alpha where it shows the picture.
    let isOpaque: Bool

    init?(_ planes: Planes, mappedWidth: Int, mappedHeight: Int, isOpaque: Bool) {
        switch planes {
        case let .decoded(buffer):
            guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
            width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        #if os(macOS)
        case let .shared(picture):
            width = picture.layout.width
            height = picture.layout.height
        #endif
        }
        // The GPU multiplies these with coordinates in 32 bits.
        guard (1...Int(UInt16.max)).contains(mappedWidth), (1...Int(UInt16.max)).contains(mappedHeight) else { return nil }
        self.planes = planes
        self.mappedWidth = mappedWidth
        self.mappedHeight = mappedHeight
        self.isOpaque = isOpaque
        bytes = PictureLayout(width: width, height: height).bytes
        Self.retainedBytes.withLock { [bytes] in $0 += bytes }
    }

    deinit { Self.retainedBytes.withLock { [bytes] in $0 -= bytes } }

    /// Whether too much waits to be painted, by the memory of the decoder that it holds.
    static var isOverLimit: Bool { retainedBytes.withLock { $0 } > 256 << 20 }
    private static let retainedBytes = OSAllocatedUnfairLock(initialState: 0)
    private let bytes: Int

    /// Whether the picture has all samples for a part of a window with this content.
    func covers(_ region: CGRect, contentWidth: Int, contentHeight: Int) -> Bool {
        (Int(region.maxX) - 1) * mappedWidth / contentWidth < width
            && (Int(region.maxY) - 1) * mappedHeight / contentHeight < height
    }

    /// Converts a part of the picture on the CPU, for a GPU that failed.
    func convert(_ region: CGRect, contentWidth: Int, contentHeight: Int, into base: UnsafeMutableRawPointer, stride: Int) {
        func convert(_ luma: UnsafeRawPointer, _ lumaStride: Int, _ chroma: UnsafeRawPointer, _ chromaStride: Int) {
            var picture = KafesPlanes(
                luma: luma.assumingMemoryBound(to: UInt8.self), chroma: chroma.assumingMemoryBound(to: UInt8.self),
                luma_stride: lumaStride, chroma_stride: chromaStride,
                mapped_width: UInt32(mappedWidth), mapped_height: UInt32(mappedHeight),
                content_width: UInt32(contentWidth), content_height: UInt32(contentHeight), opaque: isOpaque
            )
            kafes_picture_convert(&picture, base.assumingMemoryBound(to: UInt8.self), stride,
                                  Int(region.minX), Int(region.minY), Int(region.width), Int(region.height))
        }
        switch planes {
        case let .decoded(buffer):
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return }
            convert(luma, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), chroma, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
        #if os(macOS)
        case let .shared(picture):
            convert(picture.base, picture.layout.stride, picture.base + picture.layout.chromaOffset, picture.layout.stride)
        #endif
        }
    }
}

/// How a picture lies in memory that a Dock app shares with Kafes.
struct PictureLayout: Codable, Equatable {
    let width: Int
    let height: Int
    /// The bytes in a row of either plane.
    let stride: Int
    var chromaOffset: Int { stride * height }
    var bytes: Int { chromaOffset + stride * ((height + 1) / 2) }

    /// Without the stride of a decoder, one that every GPU can read.
    init(width: Int, height: Int, stride: Int? = nil) {
        self.width = width
        self.height = height
        self.stride = stride ?? (width + 1 + 255) & ~255
    }

    func fits(_ capacity: Int) -> Bool {
        (1...16384).contains(width) && (1...16384).contains(height)
            && ((width + 1) / 2 * 2...32768).contains(stride) && stride % 16 == 0 && bytes <= capacity
    }
}

/// Converts pictures and composes them with the alpha of a window in one pass.
final class PictureRenderer {
    /// `nil` on a device without a usable GPU, which leaves the conversion to the CPU.
    static let shared = PictureRenderer()
    /// iOS refuses the GPU to an app in the background. Only for the main thread.
    static var isInBackground = false
    /// For work that starts now.
    static var current: PictureRenderer? { isInBackground ? nil : shared }

    private struct Region {
        var origin: SIMD2<UInt32>
        var steps: SIMD2<UInt32>
        var fractions: SIMD2<UInt32>
    }

    /// The rounded down `position * mapped / content` for each position within the content, without a division,
    /// which would take the GPU longer than the rest of a pixel.
    ///
    /// The fraction is rounded up by less than 2⁻³², and a position is less than `content`. The error is then
    /// less than `content / 2³²`, which is less than the `1 / content` that could reach the next integer.
    struct Scale: Equatable {
        let step: UInt32
        let fraction: UInt32

        init(mapped: Int, content: Int) {
            step = UInt32(mapped / content)
            fraction = UInt32((UInt64(mapped % content) << 32 + UInt64(content) - 1) / UInt64(content))
        }

        func callAsFunction(_ position: UInt32) -> UInt32 {
            position * step + position.multipliedFullWidth(by: fraction).high
        }
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let opaquePipeline: MTLComputePipelineState
    /// Reads the alpha of the window, which costs memory bandwidth.
    private let alphaPipeline: MTLComputePipelineState
    private let rowsPipeline: MTLComputePipelineState

    // The integer transform is the one of MS-RDPEGFX 3.3.8.3.1, exactly as IronRDP computes it, so
    // that a window looks the same whichever of them painted it.
    private static let code = """
    #include <metal_stdlib>
    using namespace metal;
    struct Region { uint2 origin, steps, fractions; };
    constant bool isOpaque [[function_constant(0)]];
    constant bool hasAlpha = !isOpaque;
    kernel void paint(texture2d<uint, access::read> luma [[texture(0)]],
                      texture2d<uint, access::read> chroma [[texture(1)]],
                      texture2d<uint, access::read> window [[texture(2), function_constant(hasAlpha)]],
                      texture2d<uint, access::write> out [[texture(3)]],
                      constant Region &region [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
        uint2 position = id + region.origin;
        uint2 source = position * region.steps + mulhi(position, region.fractions);
        int y = luma.read(source).r;
        int2 c = int2(chroma.read(source / 2).rg) - 128;
        int3 rgb = y + int3(2 * c.y + ((-109 * c.y) >> 8), (-48 * c.x - 120 * c.y) >> 8, 2 * c.x + ((-37 * c.x) >> 8));
        uint3 color = uint3(clamp(rgb, 0, 255)).bgr;
        if (isOpaque) {
            out.write(uint4(color, 255), position);
            return;
        }
        uint alpha = window.read(position).a;
        uint3 product = color * alpha + 128;
        out.write(uint4((product + (product >> 8)) >> 8, alpha), position);
    }
    kernel void copyRows(texture2d<uint, access::read> source [[texture(0)]],
                         texture2d<uint, access::write> out [[texture(1)]],
                         constant uint2 &origin [[buffer(0)]], const device ushort *rows [[buffer(1)]],
                         uint2 id [[thread_position_in_grid]]) {
        out.write(source.read(uint2(origin.x + id.x, rows[id.y])), origin + id);
    }
    """

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              Self.isUsable(device),
              let library = try? device.makeLibrary(source: Self.code, options: nil),
              let opaquePipeline = Self.pipeline(library, isOpaque: true),
              let alphaPipeline = Self.pipeline(library, isOpaque: false),
              let rows = library.makeFunction(name: "copyRows"),
              let rowsPipeline = try? device.makeComputePipelineState(function: rows) else { return nil }
        self.device = device
        self.queue = queue
        self.opaquePipeline = opaquePipeline
        self.alphaPipeline = alphaPipeline
        self.rowsPipeline = rowsPipeline
    }

    /// Regions of any size need dispatches that do not round up to whole groups.
    private static func isUsable(_ device: MTLDevice) -> Bool {
        #if targetEnvironment(simulator)
        true // It says that it is an older one, but is the GPU of the Mac.
        #else
        device.supportsFamily(.mac2) || device.supportsFamily(.apple4)
        #endif
    }

    private static func pipeline(_ library: MTLLibrary, isOpaque: Bool) -> MTLComputePipelineState? {
        let constants = MTLFunctionConstantValues()
        withUnsafePointer(to: isOpaque) { constants.setConstantValue($0, type: .bool, index: 0) }
        guard let function = try? library.makeFunction(name: "paint", constantValues: constants) else { return nil }
        return try? library.device.makeComputePipelineState(function: function)
    }

    private let lock = NSLock()
    /// Decoders and windows use the same few surfaces in turn. The GPU maps the memory of a surface again
    /// if no resource of it is left, which costs more than the rest of a frame.
    private var resources: [ResourceKey: (surface: IOSurfaceRef, resource: MTLResource, lastUse: ContinuousClock.Instant)] = [:]
    private var isExpiring = false
    private enum ResourceKey: Hashable {
        case plane(IOSurfaceID, Int), memory(IOSurfaceID)
    }

    /// Resources keep the memory of windows and decoders that are gone, so they go soon after their last use.
    private func expireResources() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
            lock.lock()
            defer { lock.unlock() }
            let now = ContinuousClock.now
            resources = resources.filter { now - $0.value.lastUse < .seconds(1) }
            isExpiring = !resources.isEmpty
            if isExpiring { expireResources() }
        }
    }

    private func resource<Resource>(_ key: ResourceKey, of surface: IOSurfaceRef, make: () -> Resource?) -> Resource? {
        lock.lock()
        defer { lock.unlock() }
        // A new surface can get the ID of one that is gone.
        if let known = resources[key], known.surface === surface, let resource = known.resource as? Resource {
            resources[key]?.lastUse = .now
            return resource
        }
        guard let made = make(), let resource = made as? MTLResource else { return nil }
        resources[key] = (surface, resource, .now)
        while resources.count > 1, resources.values.reduce(0, { $0 + IOSurfaceGetAllocSize($1.surface) }) > 512 << 20,
              let oldest = resources.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            resources[oldest] = nil
        }
        if !isExpiring {
            isExpiring = true
            expireResources()
        }
        return made
    }

    private func texture(_ surface: IOSurfaceRef, plane: Int, _ format: MTLPixelFormat, _ width: Int, _ height: Int,
                         _ usage: MTLTextureUsage) -> MTLTexture? {
        resource(.plane(IOSurfaceGetID(surface), plane), of: surface) {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = usage
            return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane)
        }
    }

    #if os(macOS)
    /// Where a decoder wrote a picture, for a copy that takes half the energy of one between textures.
    private struct PictureSource {
        let memory: MTLBuffer
        let luma: Int
        let chroma: Int
        let layout: PictureLayout
    }

    /// Returns `nil` for a surface that does not have plain rows of the same size in both planes.
    private func source(_ picture: WindowPicture) -> PictureSource? {
        guard case let .decoded(buffer) = picture.planes,
              [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                  .contains(CVPixelBufferGetPixelFormatType(buffer)),
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        // Memory comes in whole pages.
        let page = Int(getpagesize()), size = (IOSurfaceGetAllocSize(surface) + page - 1) / page * page
        let base = IOSurfaceGetBaseAddress(surface)
        let luma = IOSurfaceGetBaseAddressOfPlane(surface, 0) - base, chroma = IOSurfaceGetBaseAddressOfPlane(surface, 1) - base
        let layout = PictureLayout(width: picture.width, height: picture.height, stride: IOSurfaceGetBytesPerRowOfPlane(surface, 0))
        guard Int(bitPattern: base) % page == 0, layout.fits(PictureMemory.capacity),
              layout.stride % device.minimumLinearTextureAlignment(for: .r8Uint) == 0,
              layout.stride % device.minimumLinearTextureAlignment(for: .rg8Uint) == 0,
              IOSurfaceGetBytesPerRowOfPlane(surface, 1) == layout.stride,
              luma >= 0, luma % 4 == 0, luma + layout.chromaOffset <= size,
              chroma >= 0, chroma % 4 == 0, chroma + layout.bytes - layout.chromaOffset <= size,
              let memory = resource(.memory(IOSurfaceGetID(surface)), of: surface, make: {
                  // The surface has to stay for as long as the GPU can use the buffer.
                  device.makeBuffer(bytesNoCopy: base, length: size, options: .storageModeShared) { _, _ in
                      withExtendedLifetime(surface) {}
                  }
              }) else { return nil }
        return PictureSource(memory: memory, luma: luma, chroma: chroma, layout: layout)
    }
    #endif

    /// The bitmap of a window or a display buffer. The BGRA bytes are read and written as they are.
    private func bitmap(_ surface: IOSurface) -> MTLTexture? {
        texture(unsafeBitCast(surface, to: IOSurfaceRef.self), plane: 0, .rgba8Uint, surface.width, surface.height,
                [.shaderRead, .shaderWrite])
    }

    private func planes(of picture: WindowPicture) -> (luma: MTLTexture, chroma: MTLTexture)? {
        let (chromaWidth, chromaHeight) = ((picture.width + 1) / 2, (picture.height + 1) / 2)
        switch picture.planes {
        case let .decoded(buffer):
            guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
                  let luma = texture(surface, plane: 0, .r8Uint, picture.width, picture.height, .shaderRead),
                  let chroma = texture(surface, plane: 1, .rg8Uint, chromaWidth, chromaHeight, .shaderRead) else { return nil }
            return (luma, chroma)
        #if os(macOS)
        case let .shared(shared):
            func plane(_ format: MTLPixelFormat, _ width: Int, _ height: Int, _ offset: Int) -> MTLTexture? {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                descriptor.usage = .shaderRead
                descriptor.storageMode = .shared
                return shared.buffer?.makeTexture(descriptor: descriptor, offset: offset, bytesPerRow: shared.layout.stride)
            }
            guard let luma = plane(.r8Uint, picture.width, picture.height, 0),
                  let chroma = plane(.rg8Uint, chromaWidth, chromaHeight, shared.layout.chromaOffset) else { return nil }
            return (luma, chroma)
        #endif
        }
    }

    /// Paints parts of pictures over the alpha of `window` into `target`, which is another surface, and
    /// returns once they are there. The CPU sleeps meanwhile.
    func paint(_ parts: [(picture: WindowPicture, regions: [CGRect])], over window: IOSurface, into target: IOSurface) -> Bool {
        guard let out = bitmap(target), let commands = queue.makeCommandBuffer() else { return false }
        return encode(parts, over: window, out, commands) && finish(commands)
    }

    /// Paints parts of pictures into the bitmap of a window itself.
    func settle(_ parts: [(picture: WindowPicture, regions: [CGRect])], into window: IOSurface) -> Bool {
        // A pass cannot read the texture it writes.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Uint, width: window.width, height: window.height,
                                                                  mipmapped: false)
        descriptor.usage = .shaderWrite
        descriptor.storageMode = .private
        guard let bitmap = bitmap(window), let painted = device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(), encode(parts, over: window, painted, commands),
              let copy = commands.makeBlitCommandEncoder() else { return false }
        for region in parts.flatMap(\.regions) {
            let origin = MTLOrigin(x: Int(region.minX), y: Int(region.minY), z: 0)
            copy.copy(from: painted, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
                      sourceSize: MTLSize(width: Int(region.width), height: Int(region.height), depth: 1),
                      to: bitmap, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
        }
        copy.endEncoding()
        return finish(commands)
    }

    /// Columns of a surface, with the row that each row of the target gets.
    struct Rows {
        let source: IOSurface
        let left: Int
        let top: Int
        let width: Int
        let rows: [UInt16]
    }

    /// Copies rows into `target`, which is another surface, and returns once they are there.
    func copy(_ parts: [Rows], into target: IOSurface) -> Bool {
        let parts = parts.filter { $0.width > 0 && !$0.rows.isEmpty }
        let all = parts.flatMap(\.rows)
        guard !all.isEmpty else { return true }
        guard let out = bitmap(target), let commands = queue.makeCommandBuffer(),
              let rows = all.withUnsafeBytes({ bytes in
                  bytes.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: bytes.count, options: .storageModeShared) }
              }),
              let encoder = commands.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(rowsPipeline)
        encoder.setTexture(out, index: 1)
        var first = 0
        for part in parts {
            guard let source = bitmap(part.source) else {
                encoder.endEncoding()
                return false
            }
            var origin = SIMD2(UInt32(part.left), UInt32(part.top))
            encoder.setTexture(source, index: 0)
            encoder.setBytes(&origin, length: MemoryLayout.stride(ofValue: origin), index: 0)
            encoder.setBuffer(rows, offset: first * MemoryLayout<UInt16>.stride, index: 1)
            encoder.dispatchThreads(MTLSize(width: part.width, height: part.rows.count, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: rowsPipeline.threadExecutionWidth, height: 8, depth: 1))
            first += part.rows.count
        }
        encoder.endEncoding()
        return finish(commands)
    }

    private func encode(_ parts: [(picture: WindowPicture, regions: [CGRect])], over window: IOSurface, _ out: MTLTexture,
                        _ commands: MTLCommandBuffer) -> Bool {
        // `Scale` is exact up to here.
        guard window.width <= Int(UInt16.max), window.height <= Int(UInt16.max),
              let encoder = commands.makeComputeCommandEncoder() else { return false }
        defer { encoder.endEncoding() }
        encoder.setTexture(out, index: 3)
        for (picture, regions) in parts {
            guard let (luma, chroma) = planes(of: picture) else { return false }
            let pipeline = picture.isOpaque ? opaquePipeline : alphaPipeline
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(luma, index: 0)
            encoder.setTexture(chroma, index: 1)
            if !picture.isOpaque {
                guard let alpha = bitmap(window) else { return false }
                encoder.setTexture(alpha, index: 2)
            }
            let columns = Scale(mapped: picture.mappedWidth, content: window.width)
            let rows = Scale(mapped: picture.mappedHeight, content: window.height)
            let group = MTLSize(width: pipeline.threadExecutionWidth, height: 8, depth: 1)
            for rect in regions {
                var region = Region(origin: SIMD2(UInt32(rect.minX), UInt32(rect.minY)),
                                    steps: SIMD2(columns.step, rows.step), fractions: SIMD2(columns.fraction, rows.fraction))
                encoder.setBytes(&region, length: MemoryLayout<Region>.stride, index: 0)
                encoder.dispatchThreads(MTLSize(width: Int(rect.width), height: Int(rect.height), depth: 1),
                                        threadsPerThreadgroup: group)
            }
        }
        return true
    }

    private func finish(_ commands: MTLCommandBuffer) -> Bool {
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { NSLog("Kafes: the GPU could not paint a picture: %@", error.localizedDescription) }
        return commands.status == .completed
    }

    #if os(macOS)
    /// Starts to copy the planes of a decoded picture into `buffer`, and returns how they lie there.
    func copy(_ picture: WindowPicture, into buffer: MTLBuffer) -> (commands: MTLCommandBuffer, layout: PictureLayout)? {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeBlitCommandEncoder() else { return nil }
        let layout: PictureLayout
        if let source = source(picture) {
            layout = source.layout
            encoder.copy(from: source.memory, sourceOffset: source.luma, to: buffer, destinationOffset: 0, size: layout.chromaOffset)
            encoder.copy(from: source.memory, sourceOffset: source.chroma, to: buffer, destinationOffset: layout.chromaOffset,
                         size: layout.bytes - layout.chromaOffset)
        } else {
            layout = PictureLayout(width: picture.width, height: picture.height)
            guard layout.fits(buffer.length), let (luma, chroma) = planes(of: picture) else {
                encoder.endEncoding()
                return nil
            }
            for (texture, offset) in [(luma, 0), (chroma, layout.chromaOffset)] {
                encoder.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                             sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                             to: buffer, destinationOffset: offset, destinationBytesPerRow: layout.stride,
                             destinationBytesPerImage: layout.stride * texture.height)
            }
        }
        encoder.endEncoding()
        // The decoder must not reuse the picture before the copy is there.
        commands.addCompletedHandler { _ in withExtendedLifetime(picture) {} }
        commands.commit()
        return (commands, layout)
    }
    #endif
}
