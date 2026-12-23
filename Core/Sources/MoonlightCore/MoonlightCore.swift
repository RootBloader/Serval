import CMoonlight

/// Swift face of the C protocol core.
public enum MoonlightCore {
    /// Stable name for a connection stage, from LiGetStageName() in the C core.
    public static func stageName(_ stage: Int32 = STAGE_NONE) -> String {
        String(cString: LiGetStageName(stage))
    }
}
