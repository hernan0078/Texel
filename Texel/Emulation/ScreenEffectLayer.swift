import Metal
import os
import QuartzCore
import UIKit

/// Must match `ScreenEffectUniforms` in ScreenEffects.metal.
struct ScreenEffectUniforms {
    var sourceOrigin: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var textureSize: SIMD2<Float>
    var outputSize: SIMD2<Float>
    var gridSize: SIMD2<Float>
    var flags: SIMD2<Float> = .zero
    var parameters: SIMD4<Float>
}

extension ScreenEffect {
    /// The fragment function in ScreenEffects.metal.
    var functionName: String? {
        switch self {
        case .none: nil
        case .lcd: "screenEffectLCD"
        case .crt: "screenEffectCRT"
        case .scanlines: "screenEffectScanlines"
        }
    }

    /// CRT works in linear light: its frame and drawable use sRGB pixel formats so the GPU converts for free.
    /// The other two work on the gamma-encoded values, as their originals do.
    var usesLinearLight: Bool { self == .crt }

    /// How many frame lines make one of the console's lines: 2 for 480-line frames (N64 and PlayStation
    /// interlaced modes, or a raised internal resolution), so scanlines and the LCD grid keep the console's size.
    static func gridDivisor(forHeight height: Int) -> Int {
        max(1, Int((Double(height) / 240).rounded(.toNearestOrAwayFromZero)))
    }
}

/// Draws frames through a screen effect. One per app: the shaders are compiled once and the frame is uploaded
/// once even when two surfaces (a DS skin's two screens, or a TV) show it. Main thread only.
final class ScreenEffectRenderer {
    static let shared = ScreenEffectRenderer()

    let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private lazy var library = device?.makeDefaultLibrary()
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    /// A few textures in turn, so the CPU never writes one the GPU may still be reading.
    private var ring: [MTLTexture] = []
    private var ringIndex = 0
    private var uploaded: (image: CGImage, linear: Bool, texture: MTLTexture)?
    /// GPU time summed over recent frames; written from Metal's completion threads.
    private static let timing = OSAllocatedUnfairLock(initialState: (total: 0.0, count: 0))

    func pipeline(for effect: ScreenEffect, format: MTLPixelFormat) -> MTLRenderPipelineState? {
        guard let name = effect.functionName, let device, let library else { return nil }
        let key = "\(name).\(format.rawValue)"
        if let cached = pipelines[key] { return cached }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Texel screen effect " + name
        descriptor.vertexFunction = library.makeFunction(name: "screenEffectVertex")
        descriptor.fragmentFunction = library.makeFunction(name: name)
        descriptor.colorAttachments[0].pixelFormat = format
        guard descriptor.vertexFunction != nil, descriptor.fragmentFunction != nil,
              let state = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            NSLog("texel-effect: no pipeline for %@", name)
            return nil
        }
        pipelines[key] = state
        return state
    }

    /// The frame as a texture. Frames are 32-bit BGRA (software cores) or RGBA (OpenGL read-back); anything
    /// else is redrawn as BGRA first.
    func texture(for image: CGImage, linear: Bool) -> MTLTexture? {
        if let uploaded, uploaded.image === image, uploaded.linear == linear { return uploaded.texture }
        guard let device else { return nil }
        var layout = Self.layout(of: image)
        var bytes: CFData? = layout == nil ? nil : image.dataProvider?.data
        var bytesPerRow = image.bytesPerRow
        if bytes == nil {
            guard let converted = Self.bgraCopy(of: image) else { return nil }
            bytes = converted as CFData
            bytesPerRow = image.width * 4
            layout = .bgra
        }
        guard let bytes, let layout, CFDataGetLength(bytes) >= bytesPerRow * image.height else { return nil }
        let format: MTLPixelFormat = switch layout {
        case .bgra: linear ? .bgra8Unorm_srgb : .bgra8Unorm
        case .rgba: linear ? .rgba8Unorm_srgb : .rgba8Unorm
        }
        ringIndex = (ringIndex + 1) % 3
        if ring.count < 3 || ring[ringIndex].width != image.width || ring[ringIndex].height != image.height
            || ring[ringIndex].pixelFormat != format {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: image.width,
                                                                      height: image.height, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            if ring.count < 3 { ring.append(texture); ringIndex = ring.count - 1 } else { ring[ringIndex] = texture }
        }
        let texture = ring[ringIndex]
        texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                        withBytes: CFDataGetBytePtr(bytes), bytesPerRow: bytesPerRow)
        uploaded = (image, linear, texture)
        return texture
    }

    /// Draws `texture` (the part `crop` covers, in unit coordinates) into a drawable of `layer` and presents it.
    func draw(_ texture: MTLTexture, crop: CGRect, effect: ScreenEffect, parameters: SIMD4<Float>, on layer: CAMetalLayer) {
        let output = layer.drawableSize
        guard output.width >= 1, output.height >= 1, let queue,
              let pipeline = pipeline(for: effect, format: layer.pixelFormat),
              let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer() else { return }
        let size = SIMD2(Float(texture.width), Float(texture.height))
        let origin = (SIMD2(Float(crop.minX), Float(crop.minY)) * size).rounded(.toNearestOrAwayFromZero)
        let source = pointwiseMax((SIMD2(Float(crop.width), Float(crop.height)) * size).rounded(.toNearestOrAwayFromZero), SIMD2(1, 1))
        let divisor = Float(ScreenEffect.gridDivisor(forHeight: Int(source.y)))
        var uniforms = ScreenEffectUniforms(sourceOrigin: origin, sourceSize: source, textureSize: size,
                                            outputSize: SIMD2(Float(output.width), Float(output.height)),
                                            gridSize: pointwiseMax((source / divisor).rounded(.toNearestOrAwayFromZero), SIMD2(1, 1)),
                                            parameters: parameters)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.label = "Texel screen effect"
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ScreenEffectUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commands.present(drawable)
        // Logs the pass's average GPU time every 600 frames, for measuring its cost on a phone.
        let name = effect.rawValue
        commands.addCompletedHandler { done in
            let seconds = done.gpuEndTime - done.gpuStartTime
            guard done.status == .completed, seconds > 0 else { return }
            ScreenEffectRenderer.timing.withLock { timing in
                timing.total += seconds
                timing.count += 1
                guard timing.count == 600 else { return }
                NSLog("texel-effect: %@ GPU time %.3f ms per frame (%dx%d -> %dx%d)", name, timing.total / 600 * 1000,
                      Int(source.x), Int(source.y), Int(output.width), Int(output.height))
                timing = (0, 0)
            }
        }
        commands.commit()
    }

    /// Lets the frame textures go when no game is showing an effect.
    func releaseFrames() {
        ring = []
        uploaded = nil
    }

    private enum Layout { case bgra, rgba }

    private static func layout(of image: CGImage) -> Layout? {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8 else { return nil }
        let alpha = image.alphaInfo
        switch image.byteOrderInfo {
        case .order32Little where [.noneSkipFirst, .premultipliedFirst, .first].contains(alpha): return .bgra
        case .orderDefault, .order32Big:
            return [.noneSkipLast, .premultipliedLast, .last].contains(alpha) ? .rgba : nil
        default: return nil
        }
    }

    private static func bgraCopy(of image: CGImage) -> Data? {
        var data = Data(count: image.width * image.height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? data : nil
    }
}

/// The Metal layer a game surface shows its frames on while a screen effect is chosen. It covers the surface,
/// whose own layer then holds no image (`GameSurfaceView.show`).
final class ScreenEffectLayer: CAMetalLayer {
    private(set) var effect: ScreenEffect = .none
    private(set) var parameters: SIMD4<Float> = .zero

    override init() {
        super.init()
        device = ScreenEffectRenderer.shared.device
        isOpaque = true
        framebufferOnly = true
        // The frames are sRGB images; tag the drawable the same so wide-colour screens show the same colours.
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        maximumDrawableCount = 3
        allowsNextDrawableTimeout = true
    }

    override init(layer: Any) { super.init(layer: layer) }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(_ effect: ScreenEffect, parameters: SIMD4<Float>) {
        self.effect = effect
        self.parameters = parameters
        pixelFormat = effect.usesLinearLight ? .bgra8Unorm_srgb : .bgra8Unorm
    }

    /// Draws one frame. False when Metal can't (no device, no pipeline), so the caller can show it plainly.
    @discardableResult
    func draw(_ image: CGImage, crop: CGRect) -> Bool {
        let renderer = ScreenEffectRenderer.shared
        guard effect != .none, let texture = renderer.texture(for: image, linear: effect.usesLinearLight),
              renderer.pipeline(for: effect, format: pixelFormat) != nil else { return false }
        renderer.draw(texture, crop: crop, effect: effect, parameters: parameters, on: self)
        return true
    }
}
