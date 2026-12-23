import Metal
import QuartzCore
import simd

/// Draws the connecting-stream backdrop: one lensed light field, one fragment
/// pass, straight into the drawable.
///
/// The shader is `StreamStartingBackdrop.metal`, compiled with the app rather
/// than from a source string at runtime. Every stream draws its own set of
/// parameters in ``Variation`` and then never changes them, so a frame is a
/// pure function of its uniforms and the elapsed time. That is what lets a
/// resize redraw the same picture at a new size instead of jumping.
final class StreamStartingBackdropRenderer {
    // MARK: Uniform layouts
    //
    // These mirror the structs in StreamStartingBackdrop.metal field for field.
    // Every member is a float or a two-float vector, so both languages align to
    // 8 bytes with nothing to disagree about. Keep the vectors ahead of the
    // scalars and keep the scalar count even, and the two layouts stay in step.

    fileprivate struct Lobe {
        var centerUV: SIMD2<Float>
        var driftUV: SIMD2<Float>
        var driftRate: SIMD2<Float>
        var driftPhase: SIMD2<Float>
        var radius: SIMD2<Float>
        var ab: SIMD2<Float>
        var labL: Float
        var chroma: Float
        var angle: Float
        var spin: Float
        var bend: Float
        var bendRate: Float
        var intensity: Float
        var sharp: Float
        var halo: Float
        var mass: Float
        var pulse: Float
        var pulseRate: Float
    }

    fileprivate struct Uniforms {
        var viewportSize = SIMD2<Float>(1, 1)
        var frame = SIMD2<Float>(1, 1)
        var ambientAB = SIMD2<Float>(0, 0)
        var time: Float = 0
        var lens: Float = 0.2
        var lensRate: Float = 0.05
        var hueSharp: Float = 1.75
        var chromaGain: Float = 1
        var chromaRestore: Float = 0.6
        var exposure: Float = 0.265
        var contrast: Float = 1.15
        var ambientWeight: Float = 0.05
        var ambientL: Float = 0.24
        var lobeCount: UInt32 = 0
        var pad: Float = 0
    }

    // MARK: Stored state

    private let commandQueue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    /// The lobes never change after init, so they live in one buffer written
    /// once rather than in the per-frame uniform bytes.
    private let lobeBuffer: any MTLBuffer
    private let variation: Variation
    private let startedAt = CACurrentMediaTime()

    init?(device: any MTLDevice, drawableFormat: MTLPixelFormat) {
        guard let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "servalBackdropVertex"),
              let fragment = library.makeFunction(name: "servalBackdropFragment") else {
            return nil
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Starting Stream Backdrop"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0]!.pixelFormat = drawableFormat
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }

        // A fresh roll for every stream attempt, so no two connections in a
        // session show the same palette or the same arrangement.
        var system = SystemRandomNumberGenerator()
        let variation = Variation(seed: system.next())

        let length = MemoryLayout<Lobe>.stride * variation.lobes.count
        guard length > 0, let lobeBuffer = variation.lobes.withUnsafeBytes({ bytes in
            bytes.baseAddress.flatMap {
                device.makeBuffer(bytes: $0, length: length, options: .storageModeShared)
            }
        }) else {
            return nil
        }
        lobeBuffer.label = "Backdrop Lobes"

        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.lobeBuffer = lobeBuffer
        self.variation = variation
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
        let pixels = SIMD2(Float(size.width), Float(size.height))
        guard pixels.x >= 1, pixels.y >= 1,
              let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        commandBuffer.label = "Starting Stream Backdrop"

        // Reduce Motion holds the field at its opening arrangement. Elapsed time
        // rather than a paused clock, so a resize redraws the same picture at
        // the new size instead of jumping to a later phase.
        let time = frozen ? 0 : Self.fieldTime(elapsed: Float(CACurrentMediaTime() - startedAt))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        // One triangle covers the whole target, so there is nothing to load.
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }
        encoder.label = "Backdrop Field"

        var uniforms = variation.uniforms(pixelSize: pixels, aspect: aspect, time: time)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBuffer(lobeBuffer, offset: 0, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.commit()
        // `presentsWithTransaction` moves the present off the command buffer:
        // wait for the GPU work to be scheduled, about a tenth of a
        // millisecond, then hand the drawable to the open transaction.
        commandBuffer.waitUntilScheduled()
        drawable.present()
    }

    // MARK: Pace

    /// The field's clock. It starts slow and speeds up for as long as the
    /// connect takes, so the picture builds toward the stream instead of
    /// idling at one pace.
    ///
    /// The rate starts at 1.56 times real time and eases toward 4.0 with a
    /// 2.2 second time constant: 3.0 times by 2 s, 3.6 by 4 s, 3.9 by 7 s,
    /// never above 4. The clock is the closed-form integral of that rate. Rate
    /// times elapsed would make every phase in the shader jump forward as the
    /// rate climbed. It is still a pure function of elapsed time, so a resize
    /// redraws the same picture.
    private static func fieldTime(elapsed: Float) -> Float {
        let openingRate: Float = 1.56
        let settledRate: Float = 4.0
        let rampSeconds: Float = 2.2
        return settledRate * elapsed
            - (settledRate - openingRate) * rampSeconds * (1 - exp(-elapsed / rampSeconds))
    }
}

// MARK: - Colour

private enum ServalOklab {
    /// Oklab to linear sRGB, Bjorn Ottosson's matrices. Matches the shader.
    static func toLinear(_ lab: SIMD3<Float>) -> SIMD3<Float> {
        var l = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
        var m = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
        var s = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
        l = l * l * l
        m = m * m * m
        s = s * s * s
        return SIMD3(
             4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    /// The largest chroma at this lightness and hue that still lands inside
    /// sRGB, found by bisection.
    ///
    /// Picking chroma as a fraction of this rather than as an absolute number
    /// is what makes "deep and saturated" mean the same thing for a red at
    /// L 0.45 and a yellow at L 0.88. An absolute chroma would leave the red
    /// short of the gamut edge and push the yellow well outside it.
    static func maximumChroma(lightness: Float, hue: Float) -> Float {
        let direction = SIMD2(cos(hue), sin(hue))
        var low: Float = 0
        var high: Float = 0.42
        for _ in 0 ..< 24 {
            let mid = 0.5 * (low + high)
            let rgb = toLinear(SIMD3(lightness, direction.x * mid, direction.y * mid))
            let inside = rgb.min() >= -0.0005 && rgb.max() <= 1.0005
            if inside { low = mid } else { high = mid }
        }
        return low
    }

    static func ab(lightness: Float, hue: Float, saturation: Float) -> SIMD2<Float> {
        SIMD2(cos(hue), sin(hue)) * (maximumChroma(lightness: lightness, hue: hue) * saturation)
    }
}

// MARK: - Per-stream variation

private extension StreamStartingBackdropRenderer {
    /// SplitMix64. A seed is all the state, which makes a reported picture
    /// reproducible from its seed during debugging.
    struct Seeded {
        private var state: UInt64

        init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// Uniform in [0, 1).
        mutating func unit() -> Float {
            Float(next() >> 40) * (1.0 / 16_777_216.0)
        }

        mutating func float(_ range: ClosedRange<Float>) -> Float {
            range.lowerBound + unit() * (range.upperBound - range.lowerBound)
        }

        mutating func signed(_ range: ClosedRange<Float>) -> Float {
            let magnitude = float(range)
            return next() & 1 == 0 ? magnitude : -magnitude
        }

        /// Uniform in [0, 2*pi).
        mutating func angle() -> Float { unit() * 2 * Float.pi }

        mutating func int(_ range: ClosedRange<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    /// One stream's colours. Hue angles are Oklab hue in radians.
    ///
    /// The warm family lives between roughly 25 and 112 degrees of Oklab hue:
    /// 29 is pure sRGB red, 55 is orange, 85 is gold, 110 is pure yellow. Every
    /// draw picks a start inside that band and a span that stays inside it, so
    /// no roll can produce a green or a blue. The purple accent is drawn
    /// separately near 300 degrees and is the only hue outside the band.
    struct Palette {
        struct Note {
            var lightness: Float
            var hue: Float
            var ab: SIMD2<Float>
            var isPurple: Bool
        }

        var notes: [Note]
        var ambientL: Float
        var ambientAB: SIMD2<Float>

        static func make(count: Int, rng: inout Seeded) -> Palette {
            let degree = Float.pi / 180

            // Anchor the low end between deep red and red-orange, then span far
            // enough up to reach yellow. Clamped so the top note cannot pass
            // 108 degrees, which is where yellow starts turning chartreuse.
            let startDegrees = rng.float(24...40)
            let spanDegrees = min(rng.float(58...76), 108 - startDegrees)
            let start = startDegrees * degree
            let span = spanDegrees * degree

            // A slight ease so the notes bunch a little toward the red end,
            // which is where the eye separates warm hues best. Pure even
            // spacing reads as a printed swatch strip.
            let ease = rng.float(0.78...1.22)

            let warmCount = max(count - 1, 2)
            var notes: [Note] = []
            for index in 0 ..< warmCount {
                let t = warmCount == 1 ? 0.5 : Float(index) / Float(warmCount - 1)
                let hue = start + span * pow(t, ease) + rng.signed(0.0...0.035)

                // Lightness climbs with hue the way heat does: the red note is
                // the dark one, the yellow note is the bright one. Without this
                // the reds read as pink and the picture loses its bottom end.
                let lightness = 0.44 + 0.42 * t + rng.signed(0.0...0.04)
                let saturation = rng.float(0.90...1.0)
                notes.append(Note(
                    lightness: lightness,
                    hue: hue,
                    ab: ServalOklab.ab(lightness: lightness, hue: hue, saturation: saturation),
                    isPurple: false))
            }

            // One purple, kept dim and low in lightness. It is a shadow note, so
            // it is drawn from the violet end rather than the magenta end, where
            // it would read as a second warm colour.
            let purpleHue = rng.float(286...322) * degree
            let purpleLightness = rng.float(0.34...0.45)
            notes.append(Note(
                lightness: purpleLightness,
                hue: purpleHue,
                ab: ServalOklab.ab(lightness: purpleLightness,
                                   hue: purpleHue,
                                   saturation: rng.float(0.72...0.92)),
                isPurple: true))

            // The ambient sits between the purple and the darkest red, so the
            // parts of the frame no lobe reaches go plum rather than neutral
            // black.
            let ambientHue = purpleHue + rng.float(0.10...0.34)
            let ambientLightness = rng.float(0.20...0.28)

            return Palette(
                notes: notes,
                ambientL: ambientLightness,
                ambientAB: ServalOklab.ab(lightness: ambientLightness,
                                          hue: ambientHue,
                                          saturation: rng.float(0.55...0.80)))
        }
    }

    /// Everything about this stream's picture that is drawn rather than fixed.
    ///
    /// Randomising in Swift, once, rather than hashing a seed per pixel keeps
    /// the fragment shader branch-free and puts the ranges somewhere they can
    /// be read and adjusted.
    struct Variation {
        var lobes: [Lobe]
        var lens: Float
        var lensRate: Float
        var hueSharp: Float
        var chromaGain: Float
        var chromaRestore: Float
        var exposure: Float
        var contrast: Float
        var ambientWeight: Float
        var ambientL: Float
        var ambientAB: SIMD2<Float>
        var timeOffset: Float

        init(seed: UInt64) {
            var rng = Seeded(seed: seed)

            // Four or five warm notes plus the purple.
            let count = rng.int(4...5) + 1
            let palette = Palette.make(count: count, rng: &rng)

            // The composition is a band of lobes along one axis. A band rather
            // than a ring or a scatter because a band gives the frame a
            // direction, and because lobes strung along a line overlap their
            // neighbours on both sides, which is where the mixed hues come from.
            let axis = rng.angle()
            let along = SIMD2<Float>(cos(axis), sin(axis))
            let across = SIMD2<Float>(-along.y, along.x)

            // Which note gets to be the brightest. Never the purple, which is
            // always last in the palette.
            let heroIndex = rng.int(0...max(palette.notes.count - 2, 0))

            var placed: [SIMD2<Float>] = []
            var lobes: [Lobe] = []

            for (index, note) in palette.notes.enumerated() {
                let isHero = index == heroIndex
                let t = palette.notes.count == 1
                    ? 0
                    : Float(index) / Float(palette.notes.count - 1) - 0.5

                // Spread along the band, wide enough that the outer lobes have
                // their centres off the edge of the frame. A lobe centred
                // outside the frame still lights most of it, and it means the
                // picture never resolves into a countable set of discs.
                let spread = rng.float(1.05...1.35)
                var uv = SIMD2<Float>(0.5, 0.5)
                uv += along * (t * spread + rng.signed(0.0...0.06))
                uv += across * rng.signed(0.02...0.20)

                // The purple is pushed out so it pools at one edge rather than
                // mixing into the warm centre of the band. Not so far that its
                // centre leaves the frame, which is what made it invisible.
                if note.isPurple {
                    uv += across * rng.signed(0.12...0.22)
                    uv += along * rng.signed(0.04...0.16)
                }
                placed.append(uv)

                let major = isHero ? rng.float(0.62...0.82) : rng.float(0.46...0.74)
                let minor = major * rng.float(0.52...0.88)

                let intensity: Float
                if note.isPurple {
                    intensity = rng.float(0.42...0.60)
                } else if isHero {
                    intensity = rng.float(0.95...1.15)
                } else {
                    intensity = rng.float(0.44...0.78)
                }

                // Every rate here is set against the two to five seconds this
                // picture is on screen, not against how it looks left running.
                // At the rates this shipped with, a lobe crossed half a percent
                // of the frame per second and turned two degrees, which measures
                // 1.3 code steps of change a second and reads as a still image.
                // These are about four times faster, which puts the field back
                // near the eight a second the shader before it managed.
                // `fieldTime` then scales all of them together, from 1.56 times
                // these at the start of a connect to 4 times after a few
                // seconds. The drift reaches 6 to 17% of the frame, so a lobe
                // crosses a visible part of it inside one connect.
                lobes.append(Lobe(
                    centerUV: uv,
                    driftUV: SIMD2(rng.float(0.06...0.17), rng.float(0.06...0.15)),
                    driftRate: SIMD2(rng.signed(0.20...0.52), rng.signed(0.20...0.52)),
                    driftPhase: SIMD2(rng.angle(), rng.angle()),
                    radius: SIMD2(major, minor),
                    ab: note.ab,
                    labL: note.lightness,
                    chroma: simd_length(note.ab),
                    angle: rng.angle(),
                    spin: rng.signed(0.07...0.20),
                    bend: rng.signed(0.18...0.62),
                    bendRate: rng.signed(0.22...0.55),
                    intensity: intensity,
                    sharp: isHero ? rng.float(2.0...2.6) : rng.float(1.7...2.4),
                    halo: rng.float(0.05...0.13),
                    // Signed, so some lobes circle the flow one way and some the
                    // other. All one sign gives a single global swirl and the
                    // whole frame turns together, which reads as a rotating
                    // texture rather than as light folding around light.
                    mass: rng.signed(0.55...1.30) * (note.isPurple ? 0.45 : 1.0),
                    // Periods of 7 to 14 seconds, so a connect shows part of a
                    // swell rather than a cycle. The hero is the brightest thing
                    // in the frame and its veil reaches the middle, so a full
                    // swell on it is what puts light behind the card; it breathes
                    // least. The purple breathes little too, because a pulsing
                    // shadow reads as a flicker rather than as light.
                    pulse: isHero
                        ? rng.float(0.07...0.14)
                        : (note.isPurple ? rng.float(0.08...0.16) : rng.float(0.16...0.32)),
                    pulseRate: rng.float(0.45...0.85)))
            }

            // Slide the whole band so its intensity-weighted centre of light
            // lands off centre by a fixed amount. This is the guarantee against
            // a bright middle behind the connecting text and the spinner:
            // wherever the random placement put the mass, it ends up here.
            var weightSum: Float = 0
            var centroid = SIMD2<Float>.zero
            for (index, lobe) in lobes.enumerated() {
                let weight = lobe.intensity * lobe.radius.x
                weightSum += weight
                centroid += placed[index] * weight
            }
            centroid /= max(weightSum, 1e-4)

            let targetAngle = rng.angle()
            // Measured against the connecting card's own box, the middle 44% by
            // 26% of the frame. At 0.20 to 0.30 a still picture put more than 90
            // of 255 behind that card on 30% of draws, and a moving one reaches
            // more of its own range inside the seconds it is up, so it did worse.
            // Pushing the band out fixes both at once.
            let targetRadius = rng.float(0.28...0.40)
            let target = SIMD2<Float>(0.5, 0.5)
                + SIMD2(cos(targetAngle), sin(targetAngle)) * targetRadius
            let shift = target - centroid
            for index in lobes.indices {
                lobes[index].centerUV += shift
            }

            self.lobes = lobes
            // How far the lobes curl around each other.
            self.lens = rng.float(0.20...0.30)
            self.lensRate = rng.signed(0.13...0.30)
            self.hueSharp = rng.float(1.55...1.95)
            self.chromaGain = rng.float(0.92...1.05)
            self.chromaRestore = rng.float(0.50...0.70)
            self.exposure = rng.float(0.245...0.285)
            self.contrast = rng.float(1.05...1.25)
            // The ambient carries the purple into every part of the frame no
            // lobe reaches, so it is the difference between plum shadows and
            // dead black. Below about 0.03 it is not visible at all.
            self.ambientWeight = rng.float(0.035...0.065)
            self.ambientL = palette.ambientL
            self.ambientAB = palette.ambientAB
            self.timeOffset = rng.float(0...240)
        }

        func uniforms(pixelSize: SIMD2<Float>,
                      aspect: Float,
                      time: Float) -> Uniforms {
            // The two components multiply to 1 at every aspect, so the field
            // covers a constant area of the window. A feature is the same
            // fraction of sqrt(width * height) whether the window is
            // browser-shaped or stream-shaped, and nothing stretches while it
            // animates between the two.
            let root = sqrt(max(aspect, 0.05))

            var u = Uniforms()
            u.viewportSize = pixelSize
            u.frame = SIMD2(root, 1 / root)
            u.ambientAB = ambientAB
            u.time = timeOffset + time
            u.lens = lens
            u.lensRate = lensRate
            u.hueSharp = hueSharp
            u.chromaGain = chromaGain
            u.chromaRestore = chromaRestore
            u.exposure = exposure
            u.contrast = contrast
            u.ambientWeight = ambientWeight
            u.ambientL = ambientL
            u.lobeCount = UInt32(lobes.count)
            return u
        }
    }
}
