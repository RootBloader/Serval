import Darwin
import Testing
@testable import MoonlightCore

// The Xbox 360 microphone effect. Every stage is arithmetic over a float
// buffer, so all of this runs with no audio device and no codec.
//
// The assertions are about what the effect does to a signal, not about whether
// it ran. An effect that quietly returned its input, or one that muted the
// channel, would both satisfy "the function was called"; measuring energy
// inside and outside the telephone band is what tells those apart.

@Suite struct XboxThreeSixtyVoiceTests {
    private static let sampleRate: Double = 48_000

    /// A sine at `hertz`, half amplitude.
    private static func tone(hertz: Double, frames: Int) -> [Float] {
        let step = 2 * Double.pi * hertz / sampleRate
        return (0..<frames).map { Float(sin(Double($0) * step) * 0.5) }
    }

    private static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
    }

    /// Energy at one frequency, by projecting onto a complex exponential at
    /// that frequency. A full FFT would tell us more than this needs to know.
    private static func magnitude(of samples: [Float], at hertz: Double) -> Double {
        let step = 2 * Double.pi * hertz / sampleRate
        var real = 0.0, imaginary = 0.0
        for (index, sample) in samples.enumerated() {
            let angle = Double(index) * step
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return (real * real + imaginary * imaginary).squareRoot() / Double(samples.count)
    }

    private static func process(_ input: [Float]) -> [Float] {
        var effect = XboxThreeSixtyVoice(sampleRate: sampleRate)
        var samples = input
        samples.withUnsafeMutableBufferPointer { effect.process($0) }
        return samples
    }

    @Test func passesSpeechFrequenciesThrough() {
        // 1 kHz sits in the middle of the telephone band and should survive.
        let output = Self.process(Self.tone(hertz: 1_000, frames: 4_800))
        #expect(Self.rms(output) > 0.05,
                "a 1 kHz tone should come through, got rms \(Self.rms(output))")
    }

    @Test func removesEnergyAboveTheTelephoneBand() {
        // 8 kHz is well above the 3.4 kHz low pass. What matters is that the
        // tone's own frequency is gone from the output; the decimation adds
        // images elsewhere, which is intended and measured separately below.
        let input = Self.tone(hertz: 8_000, frames: 4_800)
        let output = Self.process(input)

        let before = Self.magnitude(of: input, at: 8_000)
        let after = Self.magnitude(of: output, at: 8_000)
        #expect(after < before * 0.2,
                "8 kHz should be attenuated hard: \(before) -> \(after)")
    }

    @Test func removesEnergyBelowTheTelephoneBand() {
        // 60 Hz is below the 300 Hz high pass: rumble and mains hum.
        let input = Self.tone(hertz: 60, frames: 4_800)
        let output = Self.process(input)

        let before = Self.magnitude(of: input, at: 60)
        let after = Self.magnitude(of: output, at: 60)
        #expect(after < before * 0.3,
                "60 Hz should be attenuated: \(before) -> \(after)")
    }

    @Test func doesNotSimplyMuteTheChannel() {
        // The failure this guards against is a chain that attenuates everything
        // and passes the two rejection tests above for the wrong reason.
        let output = Self.process(Self.tone(hertz: 1_000, frames: 4_800))
        let peak = output.map(abs).max() ?? 0
        #expect(peak > 0.1, "output peaked at \(peak), which is effectively silence")
    }

    @Test func actuallyChangesTheSignal() {
        // An effect that returned its input unchanged would pass "not muted".
        let input = Self.tone(hertz: 1_000, frames: 960)
        let output = Self.process(input)
        let difference = zip(input, output).map { abs($0 - $1) }.max() ?? 0
        #expect(difference > 0.01, "output was indistinguishable from input")
    }

    @Test func decimationHoldsSamplesInBlocksOfFive() {
        // 48 kHz decimated to 9.6 kHz is a 5:1 hold. Feeding a ramp makes the
        // staircase directly visible: within a block every value repeats.
        var effect = XboxThreeSixtyVoice(sampleRate: Self.sampleRate)
        var ramp = (0..<48).map { Float($0) / 48 }
        ramp.withUnsafeMutableBufferPointer { effect.process($0) }

        // Compare each sample against the first of its 5-sample block, skipping
        // the first block while the biquads are still settling from zero state.
        for block in 1..<9 {
            let start = block * 5
            for offset in 1..<5 {
                #expect(ramp[start + offset] == ramp[start],
                        "sample \(start + offset) broke the hold in block \(block)")
            }
        }
    }

    @Test func holdSurvivesABufferBoundary() {
        // The counter is instance state so a block spanning two process() calls
        // holds the same value across the seam. Restarting per buffer would
        // click once every packet, which is 50 times a second.
        var effect = XboxThreeSixtyVoice(sampleRate: Self.sampleRate)
        var first = [Float](repeating: 0.5, count: 4)
        var second = [Float](repeating: 0.5, count: 4)
        first.withUnsafeMutableBufferPointer { effect.process($0) }
        second.withUnsafeMutableBufferPointer { effect.process($0) }

        // A 5-sample hold starting at index 0 covers all four of the first
        // buffer and the first sample of the second, so the seam carries the
        // held value across. A fresh block then begins at second[1].
        #expect(second[0] == first[3])
        #expect(second[1] == second[2])
        #expect(second[2] == second[3])
    }

    @Test func softClipNeverExceedsUnity() {
        for input in stride(from: Float(-4), through: 4, by: 0.05) {
            let clipped = XboxThreeSixtyVoice.softClip(input)
            #expect(abs(clipped) <= 1.0, "\(input) folded to \(clipped)")
        }
    }

    @Test func softClipLeavesQuietSignalsAlone() {
        // Below the threshold the transfer curve is the identity, so ordinary
        // speech is shaped by the band-pass and the quantizer, not by clipping.
        for input in stride(from: Float(-0.69), through: 0.69, by: 0.01) {
            #expect(XboxThreeSixtyVoice.softClip(input) == input)
        }
    }

    @Test func muLawQuantizesToDiscreteLevels() {
        // Sweeping a fine ramp through the quantizer must produce far fewer
        // distinct outputs than inputs. That is the whole point of the stage.
        let inputs = stride(from: Float(0), through: 1, by: 0.0005).map { $0 }
        let outputs = Set(inputs.map { XboxThreeSixtyVoice.muLawRoundTrip($0).bitPattern })
        #expect(outputs.count < inputs.count / 4,
                "\(inputs.count) inputs produced \(outputs.count) levels, which is barely quantized")
        #expect(outputs.count > 16, "only \(outputs.count) levels survived, which is not 8-bit")
    }

    @Test func muLawPreservesSignAndRoughMagnitude() {
        #expect(XboxThreeSixtyVoice.muLawRoundTrip(0) == 0)
        #expect(XboxThreeSixtyVoice.muLawRoundTrip(-0.5) < 0)
        #expect(XboxThreeSixtyVoice.muLawRoundTrip(0.5) > 0)
        // Companding is lossy but not wildly wrong: a half-scale sample should
        // come back somewhere near half scale.
        #expect(abs(XboxThreeSixtyVoice.muLawRoundTrip(0.5) - 0.5) < 0.05)
    }
}
