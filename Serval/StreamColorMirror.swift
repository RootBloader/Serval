import AppKit
import ColorSync
import CoreGraphics
import MoonlightCore

/// Caracal Color's profile mirror, client half.
///
/// Once a stream reaches `SES-001`, this sends the streamed screen's display
/// profile to the host (`POST /color-profile/apply`) and, only after the host
/// answers that the SDR wire carries desktop sRGB (`mechanism` "srgb"), flips
/// the renderer's SDR tagging to match. Feature off, host too old, host
/// refused, or transport dead all leave the stream byte-identical to the
/// pre-feature client: the switch runs on the host's word, never ahead of it.
///
/// Re-fires on every connect, including resumes, the same way the white-level
/// pin re-arrives in the launch query: the host applies idempotently and
/// keeps one undo record for the session. Failure never touches the stream —
/// the POST rides its own task, and the reply is generation-guarded so a
/// stale answer cannot flip tagging for the wrong session.
@MainActor
final class StreamColorMirror {
    private let client: NvHTTPClient
    private let setSDRTagging: (Bool) -> Void
    private var task: Task<Void, Never>?
    private var generation = 0
    /// Whether the tagging switch is currently on, so teardown can say so.
    private(set) var taggingEngaged = false

    init(client: NvHTTPClient, setSDRTagging: @escaping (Bool) -> Void) {
        self.client = client
        self.setSDRTagging = setSDRTagging
    }

    /// Sends the profile for this connect. Safe to call again on reconnect.
    func start(requestsHDR: Bool, screen: NSScreen?) {
        task?.cancel()
        generation += 1
        let expected = generation

        let preferences = StreamPreferences.shared
        guard preferences.caracalColor else { return }

        guard let built = Self.buildRequest(requestsHDR: requestsHDR, screen: screen,
                                            preferences: preferences) else {
            ServalLog.failure(.colorMirrorRefused,
                              "No display profile could be read for the streamed screen; nothing sent")
            return
        }

        ServalLog.event(.colorMirrorSent,
                        "\(built.request.profileName.isEmpty ? "display profile" : built.request.profileName)"
                        + " (\(built.request.profileIsMatrixShaper ? "matrix-shaper" : "LUT profile"),"
                        + " \(built.request.iccBase64?.count ?? 0) base64 bytes, mode \(built.request.mode))")

        task = Task { [client] in
            do {
                let reply = try await client.applyColorProfile(built.request)
                guard !Task.isCancelled, self.generation == expected else { return }
                self.finish(reply: reply, requestsHDR: requestsHDR)
            } catch let error as ColorMirrorTransportError {
                guard !Task.isCancelled, self.generation == expected else { return }
                switch error {
                case .unsupportedOrUnreachable:
                    ServalLog.event(.colorMirrorRefused,
                                    "The host gave no answer; it is older than this feature or unreachable. Nothing changed")
                case .refused(let status, let token):
                    ServalLog.failure(.colorMirrorRefused,
                                      "The host refused the profile: status \(status)"
                                      + (token.isEmpty ? "" : " (\(token))"))
                case .malformedReply:
                    ServalLog.failure(.colorMirrorRefused, "The host's reply did not parse; nothing changed")
                }
            } catch {
                guard !Task.isCancelled, self.generation == expected else { return }
                ServalLog.failure(.colorMirrorRefused,
                                  "Sending the profile failed: \(type(of: error)) \(error.localizedDescription)")
            }
        }
    }

    /// Ends this session's mirroring and reverts the tagging switch. The
    /// host restores its profile slot on its own at session end; this is the
    /// client's half of the revert.
    func stop() {
        task?.cancel()
        task = nil
        generation += 1
        if taggingEngaged {
            taggingEngaged = false
            setSDRTagging(false)
            ServalLog.event(.colorMirrorReverted,
                            "SDR tagging back to the negotiated BT.709 pair")
        }
    }

    private func finish(reply: ColorMirrorReply, requestsHDR: Bool) {
        guard reply.applied else {
            ServalLog.failure(.colorMirrorRefused,
                              "The host did not apply the profile: \(reply.error ?? "unknown")"
                              + " (host display \(reply.hostDisplayMode))")
            return
        }
        ServalLog.event(.colorMirrorApplied,
                        "mechanism \(reply.mechanism), slot \(reply.slot), source \(reply.source),"
                        + " host display \(reply.hostDisplayMode), profile \(reply.profile)")
        if !requestsHDR, reply.hostDisplayMode == "HDR" {
            // Reachable only when the host streams a physical display whose
            // HDR mode stayed on under an SDR session. The standard slot the
            // host wrote is not consulted in that mode, so color mirroring is
            // inert until the display leaves HDR; the honest record is this
            // line.
            ServalLog.failure(.colorMirrorRefused,
                              "Mode mismatch: SDR session but the host display is in HDR mode;"
                              + " the applied standard-slot profile is not consulted while that holds")
        }
        if reply.mechanism == "srgb", !requestsHDR {
            taggingEngaged = true
            setSDRTagging(true)
        }
    }

    // MARK: - Building the request

    /// The negotiation-record summary for `HDR-R01`: the streamed screen's
    /// profile name and whether it parses as a matrix-shaper, which is the
    /// branch the host would take. Cheap enough for the negotiation path —
    /// a display profile is a few hundred bytes.
    static func negotiationSummary(for screen: NSScreen?) -> (name: String, matrixShaper: Bool) {
        guard let screen else { return ("none", false) }
        let displayID = screen.displayID
        let colorSpace = CGDisplayCopyColorSpace(displayID)
        let matrixShaper = (colorSpace.copyICCData() as Data?)
            .flatMap { DisplayProfileParser.summarize($0)?.isMatrixShaper } ?? false
        return (profileName(displayID: displayID, colorSpace: colorSpace), matrixShaper)
    }

    private struct Built {
        var request: ColorMirrorRequest
    }

    private static func buildRequest(requestsHDR: Bool, screen: NSScreen?,
                                     preferences: StreamPreferences) -> Built? {
        let resolved = screen ?? NSScreen.main
        guard let resolved else { return nil }
        let displayID = resolved.displayID

        let colorSpace = CGDisplayCopyColorSpace(displayID)
        guard let iccData = colorSpace.copyICCData() as Data?,
              !iccData.isEmpty, iccData.count <= ColorMirrorProtocol.maxICCBytes else {
            return nil
        }

        let parsed = DisplayProfileParser.summarize(iccData)
        let isMatrixShaper = parsed?.isMatrixShaper ?? false

        // The reference white macOS maps PQ to on a display it normalises,
        // and the same number the launch query pins the host's slider to.
        let referenceWhite = preferences.hdrReferenceWhiteNitsOverride
            ?? StreamPreferences.normalisedPQReferenceWhiteNits
        // What the panel can show right now: EDR headroom times reference
        // white. Read at send time; the acceptance loop is what validates
        // this formula against measured stream behavior.
        let headroom = max(1.0, resolved.maximumExtendedDynamicRangeColorComponentValue)
        let maxLuminance = Double(headroom) * Double(referenceWhite)

        var parametric: ColorMirrorParametric?
        if let parsed, let red = parsed.redXY, let green = parsed.greenXY,
           let blue = parsed.blueXY, let white = parsed.whiteXY {
            parametric = ColorMirrorParametric(redXY: red, greenXY: green, blueXY: blue, whiteXY: white,
                                               transfer: parsed.transfer, gamma: parsed.gamma,
                                               maxLuminanceNits: maxLuminance, minLuminanceNits: 0,
                                               sdrWhiteNits: referenceWhite)
        } else {
            parametric = sampledParametric(colorSpace: colorSpace,
                                           maxLuminanceNits: maxLuminance,
                                           sdrWhiteNits: referenceWhite)
        }

        let request = ColorMirrorRequest(mode: requestsHDR ? "hdr" : "sdr",
                                         iccData: iccData,
                                         profileIsMatrixShaper: isMatrixShaper,
                                         profileName: Self.profileName(displayID: displayID, colorSpace: colorSpace),
                                         parametric: parametric)
        return Built(request: request)
    }

    private static func profileName(displayID: CGDirectDisplayID, colorSpace: CGColorSpace) -> String {
        if let profile = ColorSyncProfileCreateWithDisplayID(displayID)?.takeRetainedValue(),
           let description = ColorSyncProfileCopyDescriptionString(profile)?.takeRetainedValue() {
            return description as String
        }
        if let name = colorSpace.name {
            return name as String
        }
        return "display profile"
    }

    /// The cLUT fallback: a profile whose matrix tags do not exist is
    /// characterized by converting its primaries and a mid-gray through the
    /// profile itself.
    ///
    /// The conversion lands in the D50-referenced XYZ space every ICC
    /// transform targets, so the colorants come back media-relative. They are
    /// un-adapted to a D65 native white with the same documented Bradford
    /// matrix the host uses for the reverse trip: displays are D65 devices in
    /// practice, the profiles this branch serves (calibrated LUT profiles)
    /// describe D65 panels, and the branch's acceptance tolerance is the
    /// loose one (0.02) precisely because this is a characterization, not a
    /// copy.
    private static func sampledParametric(colorSpace: CGColorSpace,
                                          maxLuminanceNits: Double,
                                          sdrWhiteNits: Int) -> ColorMirrorParametric? {
        guard let xyzSpace = CGColorSpace(name: CGColorSpace.genericXYZ) else { return nil }

        func convert(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> [Double]? {
            guard let color = CGColor(colorSpace: colorSpace, components: [r, g, b, 1]),
                  let converted = color.converted(to: xyzSpace, intent: .relativeColorimetric, options: nil),
                  let components = converted.components, components.count >= 3 else { return nil }
            return components.prefix(3).map(Double.init)
        }

        guard let red = convert(1, 0, 0), let green = convert(0, 1, 0),
              let blue = convert(0, 0, 1), let gray = convert(0.5, 0.5, 0.5),
              let white = convert(1, 1, 1) else { return nil }

        // Bradford, D50 -> D65: the inverse of the adaptation a display
        // profile bakes into its PCS values (ICC.1:2010 annex E constants).
        let bradford: [Double] = [0.8951, 0.2664, -0.1614,
                                  -0.7502, 1.7135, 0.0367,
                                  0.0389, -0.0685, 1.0296]
        let d50: [Double] = [0.96422, 1.0, 0.82521]
        let d65: [Double] = [0.95047, 1.0, 1.08883]
        func mul(_ m: [Double], _ v: [Double]) -> [Double] {
            [m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
             m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
             m[6] * v[0] + m[7] * v[1] + m[8] * v[2]]
        }
        let coneSource = mul(bradford, d50)
        let coneTarget = mul(bradford, d65)
        // bradford is orthonormal-ish but not orthogonal; its inverse is the
        // standard published one.
        let bradfordInverse: [Double] = [0.9869929, -0.1470543, 0.1599627,
                                         0.4323053, 0.5183603, 0.0492912,
                                         -0.0085287, 0.0400428, 0.9684867]
        func adapt(_ xyz: [Double]) -> [Double] {
            let cone = mul(bradford, xyz)
            let scaled = [cone[0] * coneTarget[0] / coneSource[0],
                          cone[1] * coneTarget[1] / coneSource[1],
                          cone[2] * coneTarget[2] / coneSource[2]]
            return mul(bradfordInverse, scaled)
        }
        func xy(_ xyz: [Double]) -> [Double]? {
            let sum = xyz[0] + xyz[1] + xyz[2]
            guard sum > 1e-9 else { return nil }
            return [xyz[0] / sum, xyz[1] / sum]
        }

        guard let redXY = xy(adapt(red)), let greenXY = xy(adapt(green)),
              let blueXY = xy(adapt(blue)), let whiteXY = xy(adapt(white)) else { return nil }

        // Transfer classification from the mid-gray's relative luminance.
        // Piecewise sRGB puts 0.5 at 0.2140; a pure exponent lands wherever
        // ln(Y)/ln(0.5) says. The 0.004 window is far inside the branch's
        // acceptance tolerance.
        let midLuminance = white[1] > 1e-9 ? gray[1] / white[1] : 0.214
        var transfer = "srgb"
        var gamma = 2.2
        if abs(midLuminance - 0.2140) > 0.004, midLuminance > 0.001, midLuminance < 1 {
            transfer = "gamma"
            gamma = ((log(midLuminance) / log(0.5)) * 100).rounded() / 100
        }

        return ColorMirrorParametric(redXY: redXY, greenXY: greenXY, blueXY: blueXY, whiteXY: whiteXY,
                                     transfer: transfer, gamma: gamma,
                                     maxLuminanceNits: maxLuminanceNits, minLuminanceNits: 0,
                                     sdrWhiteNits: sdrWhiteNits)
    }
}
