// Darwin rather than Foundation: this file is arithmetic on a real-time thread
// and the only thing it needs from a library is libm.
import Darwin

/// The Xbox 360 party chat effect, applied to the outgoing microphone.
///
/// Xbox Live voice in 2007 sounded the way it did for reasons that are all
/// reproducible. It was narrowband, so everything above about 3.4 kHz was
/// simply not there. It was sampled low and reconstructed without much of a
/// filter, which added the aliasing that gives it the metallic edge. It was
/// quantized hard, which is the grain. And it was driven loud into a headset
/// boom that clipped, which is the rest.
///
/// So this is four stages in that order, plus a bitrate drop applied by the
/// caller: band-pass, decimate and hold, mu-law quantize, soft clip. Nothing
/// here is random and nothing models a specific codec; it is the channel, not
/// the encoder.
///
/// ### Threading
///
/// One instance is owned by the encode thread and used only there. ``process``
/// mutates the filter state, so it is not reentrant and not `Sendable`. The
/// on/off decision does not live here: the caller reads an atomic and either
/// calls this or does not, which keeps the branch off this type entirely.
struct XboxThreeSixtyVoice {
    /// Sample rate the coefficients were computed for. Constructing at another
    /// rate recomputes them, so this is a default rather than an assumption.
    let sampleRate: Double

    /// The rate the signal is decimated to before being held back up.
    ///
    /// 9.6 kHz, a 5:1 hold. Holding rather than interpolating is what makes it
    /// sound cheap, and that is the point.
    ///
    /// This has been both ways. 8 kHz, a 6:1 hold, was the authentic telephony
    /// rate and put so much aliasing above the speech band that words stopped
    /// being words. 12 kHz was recognisable but too polite to be funny. 5:1
    /// sits most of the way back toward the original: audibly wrecked, still
    /// decodable if the listener concentrates.
    static let narrowbandRate: Double = 9_600

    /// The bitrate the Opus encoder is dropped to while the effect is on.
    ///
    /// Applied by the caller through ``OpusEncoding/setBitrate(_:)`` rather
    /// than here, because it is a property of the encoder and not of the
    /// signal. 9 kbps, near the 8 this started at rather than the 14 it was
    /// briefly softened to. Opus contributing its own warble is part of the
    /// effect; the earlier problem was three stages compounding, and the
    /// band-pass below now leaves a sliver above 3.4 kHz so the codec has
    /// enough to chew on without the result collapsing.
    static let bitrate = 9_000

    /// Peak the soft clipper starts folding at.
    private static let clipThreshold: Float = 0.72

    private var highPass: Biquad
    private var lowPass: Biquad
    /// Position within the current decimation block, so a block that straddles
    /// two buffers holds the same sample across the boundary instead of
    /// restarting and clicking once per packet.
    private var holdCounter = 0
    private var heldSample: Float = 0

    init(sampleRate: Double = 48_000) {
        self.sampleRate = sampleRate
        // 290 Hz to 3.5 kHz, essentially the ITU narrowband channel. The high
        // pass removes the chest tone that makes speech sound close and
        // present; without it the result is muffled rather than cheap. The low
        // pass keeps a sliver above 3.4 kHz because consonants live just above
        // it, and taking all of them is what made the first version
        // unintelligible rather than merely bad.
        self.highPass = Biquad.highPass(frequency: 290, sampleRate: sampleRate)
        self.lowPass = Biquad.lowPass(frequency: 3_500, sampleRate: sampleRate)
    }

    /// How many input samples are held per output step. At 48 kHz that is 5.
    private var holdLength: Int {
        max(1, Int((sampleRate / Self.narrowbandRate).rounded()))
    }

    /// Applies the effect in place over one buffer of mono float samples.
    ///
    /// Allocation-free and branch-light: it runs on the encode thread beside
    /// `opus_encode_float`, which costs far more than this does.
    mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        let hold = holdLength
        for index in samples.indices {
            var sample = samples[index]

            // 1. Band-limit to the telephone channel.
            sample = lowPass.process(highPass.process(sample))

            // 2. Decimate to 9.6 kHz and hold. Deliberately no reconstruction
            //    filter on the way back up: the images this leaves above the
            //    speech band are a large part of the character.
            if holdCounter == 0 { heldSample = sample }
            holdCounter = (holdCounter + 1) % hold
            sample = heldSample

            // 3. Quantize to 8 bits through mu-law, which is what narrowband
            //    telephony actually used. Companding puts the quantization
            //    noise where the signal is loud, so quiet speech keeps its
            //    detail and loud speech gets the grain.
            sample = Self.muLawRoundTrip(sample)

            // 4. Soft clip. A headset boom driven too hard does not switch
            //    from clean to square, it folds, so this is tanh-shaped rather
            //    than a hard limit.
            samples[index] = Self.softClip(sample)
        }
    }

    /// Encodes to 8-bit mu-law and straight back, keeping only the loss.
    ///
    /// mu=255 is the North American standard, and the 8-bit step is what makes
    /// the noise audible rather than merely present.
    static func muLawRoundTrip(_ sample: Float) -> Float {
        let mu: Float = 255
        let magnitude = min(abs(sample), 1)
        let sign: Float = sample < 0 ? -1 : 1

        // Compress, quantize to one of 256 levels, expand.
        let compressed = log1pf(mu * magnitude) / log1pf(mu)
        let quantized = (compressed * 128).rounded() / 128
        let expanded = (powf(1 + mu, quantized) - 1) / mu

        return sign * expanded
    }

    /// Folds peaks instead of squaring them off.
    static func softClip(_ sample: Float) -> Float {
        let threshold = clipThreshold
        let magnitude = abs(sample)
        guard magnitude > threshold else { return sample }
        let sign: Float = sample < 0 ? -1 : 1
        // Beyond the threshold, the remaining headroom is compressed into
        // whatever is left below 1.0 along a quadratic, so the transfer curve
        // stays continuous at the threshold and never exceeds unity.
        let excess = magnitude - threshold
        let headroom = 1 - threshold
        let folded = threshold + headroom * (excess / (excess + headroom))
        return sign * folded
    }
}

/// A direct-form-II transposed biquad, which is the ordinary choice for a
/// per-sample filter: two state variables, no history buffer to index, and
/// numerically better behaved in float than direct form I.
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0
    private var a1: Float = 0, a2: Float = 0
    private var z1: Float = 0, z2: Float = 0

    /// Butterworth-Q (0.7071) shelves, from the standard RBJ cookbook
    /// formulas. Q is not exposed because nothing here wants a resonant filter.
    private static let q: Float = 0.70710678

    static func lowPass(frequency: Double, sampleRate: Double) -> Biquad {
        var filter = Biquad()
        let omega = 2 * Float.pi * Float(frequency / sampleRate)
        let sinOmega = sinf(omega), cosOmega = cosf(omega)
        let alpha = sinOmega / (2 * q)
        let a0 = 1 + alpha
        filter.b0 = ((1 - cosOmega) / 2) / a0
        filter.b1 = (1 - cosOmega) / a0
        filter.b2 = filter.b0
        filter.a1 = (-2 * cosOmega) / a0
        filter.a2 = (1 - alpha) / a0
        return filter
    }

    static func highPass(frequency: Double, sampleRate: Double) -> Biquad {
        var filter = Biquad()
        let omega = 2 * Float.pi * Float(frequency / sampleRate)
        let sinOmega = sinf(omega), cosOmega = cosf(omega)
        let alpha = sinOmega / (2 * q)
        let a0 = 1 + alpha
        filter.b0 = ((1 + cosOmega) / 2) / a0
        filter.b1 = -(1 + cosOmega) / a0
        filter.b2 = filter.b0
        filter.a1 = (-2 * cosOmega) / a0
        filter.a2 = (1 - alpha) / a0
        return filter
    }

    mutating func process(_ input: Float) -> Float {
        let output = b0 * input + z1
        z1 = b1 * input - a1 * output + z2
        z2 = b2 * input - a2 * output
        return output
    }
}
