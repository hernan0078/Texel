import Accelerate
import SwiftUI
import UIKit

extension GameSystem {
    /// Consoles whose picture leaves bars on a phone and whose cores have time to spare for the glow.
    var supportsAmbientGlow: Bool {
        switch self {
        case .nes, .snes, .gb, .gbc, .gba, .n64, .psp: true
        default: false
        }
    }
}

/// Ambient mode, as on YouTube: the game's own colours, blurred and dimmed, fill the bars around the picture and
/// follow the action slowly. The picture is drawn on top, so the glow shows only where the game doesn't.
struct AmbientGlowView: UIViewRepresentable {
    let session: EmulatorSession

    func makeUIView(context: Context) -> AmbientGlowSurface {
        let view = AmbientGlowSurface()
        view.session = session
        return view
    }

    func updateUIView(_ view: AmbientGlowSurface, context: Context) { view.session = session }
}

final class AmbientGlowSurface: UIView {
    weak var session: EmulatorSession?
    private let glow = CALayer()
    private let vignette = CAGradientLayer()
    private var timer: Timer?
    private var shown = false
    /// Ten samples a second with a short crossfade keep the light in step with the game; the GPU copy is 64x36.
    private static let interval: TimeInterval = 0.1
    private static let fade: CFTimeInterval = 0.25

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .black
        // The small picture is stretched over the whole screen; linear filtering turns its pixels into soft light.
        glow.contentsGravity = .resize
        glow.magnificationFilter = .linear
        glow.minificationFilter = .linear
        glow.opacity = 0
        layer.addSublayer(glow)
        // Darker towards the screen's edges, so the light reads as coming from the picture.
        vignette.type = .radial
        vignette.colors = [UIColor.black.withAlphaComponent(0.1).cgColor, UIColor.black.withAlphaComponent(0.75).cgColor]
        vignette.startPoint = CGPoint(x: 0.5, y: 0.5)
        vignette.endPoint = CGPoint(x: 1.15, y: 1.15)
        layer.addSublayer(vignette)
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A little larger than the screen, like YouTube's glow, so the edges of the sample never show.
        glow.frame = bounds.insetBy(dx: -bounds.width * 0.06, dy: -bounds.height * 0.06)
        vignette.frame = bounds
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh() {
        guard let session, let sample = session.ambientSample(),
              let image = Self.glowImage(sample.pixels, width: sample.width, height: sample.height) else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = Self.fade
        glow.add(fade, forKey: "contents")
        glow.contents = image
        if !shown {
            shown = true
            let appear = CABasicAnimation(keyPath: "opacity")
            appear.fromValue = 0
            appear.duration = 1.2
            glow.add(appear, forKey: "appear")
            glow.opacity = 0.7
        }
    }

    /// Blurs the small BGRA picture with vImage, mixes each point with its mirror on the other side and with the whole
    /// picture's average (so a dark edge still glows: both bars carry the scene's colour, each leaning towards its own
    /// side), and lifts the colour a little so dark scenes give some light and bright ones don't wash out the bars.
    /// About 2,300 pixels: the blur is one vImage tent pass, the rest one integer loop.
    static func glowImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        let count = width * height
        guard width > 0, height > 0, pixels.count >= count * 4 else { return nil }
        var source = pixels
        var blurred = [UInt8](repeating: 0, count: count * 4)
        var mirrored = [UInt8](repeating: 0, count: count * 4)
        let rowBytes = width * 4
        let ok = source.withUnsafeMutableBytes { sourceBytes in
            blurred.withUnsafeMutableBytes { blurredBytes in
                mirrored.withUnsafeMutableBytes { mirroredBytes -> Bool in
                    var input = vImage_Buffer(data: sourceBytes.baseAddress, height: vImagePixelCount(height),
                                              width: vImagePixelCount(width), rowBytes: rowBytes)
                    var blur = vImage_Buffer(data: blurredBytes.baseAddress, height: vImagePixelCount(height),
                                             width: vImagePixelCount(width), rowBytes: rowBytes)
                    var mirror = vImage_Buffer(data: mirroredBytes.baseAddress, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: rowBytes)
                    // A tent filter is two box passes: close to a Gaussian.
                    guard vImageTentConvolve_ARGB8888(&input, &blur, nil, 0, 0, 11, 11, nil,
                                                      vImage_Flags(kvImageEdgeExtend)) == kvImageNoError else { return false }
                    return vImageHorizontalReflect_ARGB8888(&blur, &mirror, vImage_Flags(kvImageNoFlags)) == kvImageNoError
                }
            }
        }
        guard ok else { return nil }
        // Memory order is blue, green, red, unused.
        var sum = (0, 0, 0)
        for i in 0..<count {
            sum.0 += Int(blurred[i * 4]); sum.1 += Int(blurred[i * 4 + 1]); sum.2 += Int(blurred[i * 4 + 2])
        }
        let mean = (sum.0 / count, sum.1 / count, sum.2 / count)
        var output = [UInt8](repeating: 255, count: count * 4)
        output.withUnsafeMutableBufferPointer { out in
            blurred.withUnsafeBufferPointer { own in
                mirrored.withUnsafeBufferPointer { other in
                    for i in 0..<count {
                        let k = i * 4
                        // Weights in tenths: 5 own, 2 mirrored, 3 average.
                        let b = (5 * Int(own[k]) + 2 * Int(other[k]) + 3 * mean.0) / 10
                        let g = (5 * Int(own[k + 1]) + 2 * Int(other[k + 1]) + 3 * mean.1) / 10
                        let r = (5 * Int(own[k + 2]) + 2 * Int(other[k + 2]) + 3 * mean.2) / 10
                        let gray = (299 * r + 587 * g + 114 * b) / 1000
                        // 1.35x saturation, then 90% brightness.
                        func lift(_ value: Int) -> UInt8 { UInt8(clamping: (gray + (value - gray) * 135 / 100) * 9 / 10) }
                        out[k] = lift(b)
                        out[k + 1] = lift(g)
                        out[k + 2] = lift(r)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(output) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
