/// The bounds every layer agrees on.
///
/// `StreamSettings.validate()` rejects outside them at session start, and the
/// app's preferences UI and intents validate against the same numbers instead
/// of carrying copies that could drift. An intent that refuses 8193 while the
/// session validator refuses 8200 is two answers to one question.
public enum StreamLimits {
    /// No host protocol carries a dimension above 8K; the same bound
    /// ``StreamSettings`` enforces before `LiStartConnection`.
    public static let maximumDimension = 8192

    /// What the frame-rate field and slider accept.
    public static let frameRateRange = 20...480

    /// 500 Mbps ceiling, matching moonlight-qt; the SdpGenerator reasoning
    /// lives with the app's bitrate preference, which forwards this range.
    public static let bitrateRangeKbps = 500...500_000
}
