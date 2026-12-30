import Metal
import MoonlightCore
import QuartzCore
import simd

/// Draws the connecting backdrop: three layers of soft spots that turn at
/// steady speeds, with long waves passing through the whole picture.
///
/// ``BackdropClock`` drives all of it. Each connection step speeds that clock up
/// for a moment, so the picture stirs when something happens. Every stream lays
/// its spots out differently; the colors come from ``ServalPalette``.
final class StreamStartingBackdropRenderer {
    // MARK: Uniform layouts
    //
    // These mirror the structs in StreamStartingBackdrop.metal field for field.

    fileprivate struct Spot {
        var center: SIMD2<Float>
        var axis: SIMD2<Float>
        var inverseSize: SIMD2<Float>
        var ab: SIMD2<Float>
        var labL: Float
        var strength: Float
    }

    private struct CoatUniforms {
        var groundAB: SIMD2<Float>
        var groundL: Float
        var extent: Float
        var back: UInt32
        var middle: UInt32
        var front: UInt32
        var pad: Float = 0
    }

    fileprivate struct Wave {
        var wave: SIMD2<Float>
        var shift: SIMD2<Float>
        var phase: Float
        var pad: Float = 0
    }

    private struct BendUniforms {
        var viewportSize: SIMD2<Float>
        var frame: SIMD2<Float>
        var extent: Float
        var shade: Float
        var waveCount: UInt32
        var pad: Float = 0
    }

    // MARK: Stored state

    /// Half the width of the painted square, in field units. The widest window
    /// reaches 0.9 from the centre, & the waves move the picture by 0.15.
    private static let extent: Float = 1.1
    private static let coatSize = 256

    private let commandQueue: any MTLCommandQueue
    private let coatPipeline: any MTLRenderPipelineState
    private let bendPipeline: any MTLRenderPipelineState
    private let coat: any MTLTexture
    private let ground: SIMD3<Float>
    private let layers: [Layer]
    private let waves: [MovingWave]
    private var clock = BackdropClock()
    private let startedAt = CACurrentMediaTime()

    init?(device: any MTLDevice, drawableFormat: MTLPixelFormat) {
        let coatDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: Self.coatSize, height: Self.coatSize,
            mipmapped: false)
        coatDescriptor.usage = [.renderTarget, .shaderRead]
        coatDescriptor.storageMode = .private
        guard let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let coat = device.makeTexture(descriptor: coatDescriptor),
              let coatPipeline = Self.pipeline(library, "servalCoatFragment", .rgba16Float),
              let bendPipeline = Self.pipeline(library, "servalBackdropFragment", drawableFormat)
        else { return nil }
        coat.label = "Backdrop Coat"

        self.commandQueue = commandQueue
        self.coatPipeline = coatPipeline
        self.bendPipeline = bendPipeline
        self.coat = coat
        self.ground = ServalOklab.lab(ServalPalette.ground)
        self.layers = Layer.coat()
        self.waves = (0 ..< 3).map { _ in MovingWave() }
    }

    private static func pipeline(_ library: any MTLLibrary, _ fragment: String,
                                 _ format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = fragment
        descriptor.vertexFunction = library.makeFunction(name: "servalBackdropVertex")
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        descriptor.colorAttachments[0]!.pixelFormat = format
        return try? library.device.makeRenderPipelineState(descriptor: descriptor)
    }

    private var elapsed: Float { Float(CACurrentMediaTime() - startedAt) }

    /// Stirs the picture, for a connection step that has just changed.
    func step() {
        clock.step(at: elapsed)
    }

    // MARK: Drawing

    /// Draws one frame and hands it to Core Animation inside the caller's
    /// transaction. Called on the main thread, from a layout pass or from the
    /// display link.
    ///
    /// `aspect` is the window's shape, not the drawable's. The drawable is a
    /// fixed size for the life of the view and the compositor scales it into
    /// whatever bounds the window animation has reached, so the shader has to
    /// be told the proportions to draw for.
    func render(into layer: CAMetalLayer, aspect: Float, frozen: Bool) {
        let size = layer.drawableSize
        guard size.width >= 1, size.height >= 1,
              let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        commandBuffer.label = "Starting Stream Backdrop"

        draw(into: drawable.texture, commandBuffer: commandBuffer, aspect: aspect,
             elapsed: elapsed, frozen: frozen)

        commandBuffer.commit()
        // `presentsWithTransaction` moves the present off the command buffer:
        // wait for the GPU work to be scheduled, about a tenth of a
        // millisecond, then hand the drawable to the open transaction.
        commandBuffer.waitUntilScheduled()
        drawable.present()
    }

    /// Draws the picture for one moment. Reduce Motion holds the first one.
    func draw(into texture: any MTLTexture, commandBuffer: any MTLCommandBuffer,
              aspect: Float, elapsed: Float, frozen: Bool) {
        let time = frozen ? 0 : clock.time(at: elapsed)

        let spots = layers.flatMap { $0.spots(at: time) }
        var coatUniforms = CoatUniforms(
            groundAB: SIMD2(ground.y, ground.z), groundL: ground.x, extent: Self.extent,
            back: UInt32(layers[0].count), middle: UInt32(layers[1].count),
            front: UInt32(layers[2].count))
        Self.encode(coatPipeline, into: coat, commandBuffer) { encoder in
            encoder.setFragmentBytes(&coatUniforms, length: MemoryLayout<CoatUniforms>.stride, index: 0)
            Self.setBytes(spots, encoder)
        }

        // The two components multiply to 1, so a spot covers the same fraction
        // of the window whatever its shape.
        let root = sqrt(max(aspect, 0.05))
        let moved = waves.map { $0.drawn(at: time) }
        var bendUniforms = BendUniforms(
            viewportSize: SIMD2(Float(texture.width), Float(texture.height)),
            frame: SIMD2(root, 1 / root), extent: Self.extent, shade: 0.22,
            waveCount: UInt32(moved.count))
        Self.encode(bendPipeline, into: texture, commandBuffer) { encoder in
            encoder.setFragmentBytes(&bendUniforms, length: MemoryLayout<BendUniforms>.stride, index: 0)
            Self.setBytes(moved, encoder)
            encoder.setFragmentTexture(coat, index: 0)
        }
    }

    private static func encode(_ pipeline: any MTLRenderPipelineState, into target: any MTLTexture,
                               _ commandBuffer: any MTLCommandBuffer,
                               _ bind: (any MTLRenderCommandEncoder) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        // One triangle covers the whole target, so there is nothing to load.
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        bind(encoder)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// 14 spots at 40 bytes, well under the 4 KB `setFragmentBytes` allows.
    private static func setBytes<T>(_ values: [T], _ encoder: any MTLRenderCommandEncoder) {
        values.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress {
                encoder.setFragmentBytes(base, length: bytes.count, index: 1)
            }
        }
    }
}

// MARK: - Layout

private extension StreamStartingBackdropRenderer {
    /// A sheet of spots that turns as one piece.
    struct Layer {
        private var spots: [Spot]
        private var pivot: SIMD2<Float>
        /// Radians per second. Neighboring layers turn opposite ways.
        private var speed: Float

        var count: Int { spots.count }

        func spots(at time: Float) -> [Spot] {
            let angle = (speed * time).truncatingRemainder(dividingBy: 2 * .pi)
            let c = cos(angle), s = sin(angle)
            func turned(_ v: SIMD2<Float>) -> SIMD2<Float> {
                SIMD2(c * v.x - s * v.y, s * v.x + c * v.y)
            }
            return spots.map { spot in
                var spot = spot
                spot.center = pivot + turned(spot.center)
                spot.axis = turned(spot.axis)
                return spot
            }
        }

        /// Big graphite spots at the back, smoke in the middle, & a few small
        /// gold ones in front with a bronze one among them.
        static func coat() -> [Layer] {
            let way: Float = Bool.random() ? 1 : -1
            // The spots lie along one direction, give or take 30 degrees, the
            // way a coat's markings do.
            let grain = Float.random(in: 0...(2 * .pi))
            return [
                Layer(colors: [ServalPalette.graphite, ServalPalette.smoke, ServalPalette.graphite,
                               ServalPalette.graphite],
                      length: 0.50...0.68, strength: 0.75...1.1, orbit: 0.30...0.62,
                      period: 46 * way, grain: grain),
                Layer(colors: [ServalPalette.smoke, ServalPalette.graphite, ServalPalette.smoke,
                               ServalPalette.smoke, ServalPalette.ground],
                      length: 0.34...0.50, strength: 0.7...1.2, orbit: 0.28...0.70,
                      period: -34 * way, grain: grain),
                Layer(colors: [ServalPalette.gold, ServalPalette.ground, ServalPalette.gold,
                               ServalPalette.bronze, ServalPalette.ground],
                      length: 0.24...0.38, strength: 0.7...1.15, orbit: 0.34...0.72,
                      period: 26 * way, grain: grain),
            ]
        }

        private init(colors: [UInt32], length: ClosedRange<Float>, strength: ClosedRange<Float>,
                     orbit: ClosedRange<Float>, period: Float, grain: Float) {
            speed = 2 * .pi / period * Float.random(in: 0.9...1.1)
            pivot = SIMD2(Float.random(in: -0.10...0.10), Float.random(in: -0.08...0.08))
            let first = Float.random(in: 0...(2 * .pi))
            var spots: [Spot] = []
            for (index, color) in colors.enumerated() {
                // Even spacing around the pivot with a third of a gap of play,
                // so no layout leaves half the window empty.
                let gap = 2 * .pi / Float(colors.count)
                let angle = first + gap * (Float(index) + Float.random(in: -0.33...0.33))
                let lean = grain + Float.random(in: -0.52...0.52)
                let half = Float.random(in: length)
                let lab = ServalOklab.lab(color)
                spots.append(Spot(
                    center: SIMD2(cos(angle), sin(angle)) * Float.random(in: orbit),
                    axis: SIMD2(cos(lean), sin(lean)),
                    inverseSize: 1 / SIMD2(half, half * Float.random(in: 0.50...0.72)),
                    ab: SIMD2(lab.y, lab.z), labL: lab.x,
                    strength: Float.random(in: strength)))
            }
            self.spots = spots
        }
    }

    /// A wave 2 to 4 field units long that crosses the picture at a steady speed.
    struct MovingWave {
        private var wave: SIMD2<Float>
        private var shift: SIMD2<Float>
        private var phase: Float
        private var speed: Float

        init() {
            let along = Float.random(in: 0...(2 * .pi))
            let push = along + .pi / 2 + Float.random(in: -0.5...0.5)
            wave = SIMD2(cos(along), sin(along)) * Float.random(in: 1.8...3.2)
            shift = SIMD2(cos(push), sin(push)) * Float.random(in: 0.06...0.10)
            phase = Float.random(in: 0...(2 * .pi))
            speed = Float.random(in: 0.45...0.75) * (Bool.random() ? 1 : -1)
        }

        func drawn(at time: Float) -> Wave {
            Wave(wave: wave, shift: shift,
                 phase: phase + (speed * time).truncatingRemainder(dividingBy: 2 * .pi))
        }
    }
}

// MARK: - Color

private enum ServalOklab {
    /// An sRGB hex value as Oklab, Bjorn Ottosson's matrices.
    static func lab(_ hex: UInt32) -> SIMD3<Float> {
        func linear(_ c: Float) -> Float {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let rgb = ServalPalette.rgb(hex)
        let r = linear(rgb.x), g = linear(rgb.y), b = linear(rgb.z)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }
}
