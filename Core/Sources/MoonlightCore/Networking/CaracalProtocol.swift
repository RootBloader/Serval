/// Fixed network contract shared by Serval and Caracal.
///
/// These are separate listeners, not offsets from a configurable base port.
/// Keeping input, video, and audio on separate UDP sockets prevents a
/// 500 Mbps video stream from filling a queue used by input or audio.
///
/// Version 3 adds Universal Clipboard, version 4 adds Caracal Crate, version 5
/// adds the paired restart route, and version 6 moves images and styled text
/// onto the clipboard's own blob routes and drops `/crate/digest`. They all use
/// the existing TLS API on 9411; no listener or firewall port was added.
public enum CaracalProtocol {
    public static let version = 6
    public static let bonjourServiceType = "_caracal._tcp"

    public static let apiPort: UInt16 = 9411
    public static let rtspPort: UInt16 = 9412
    public static let controlPort: UInt16 = 9413
    public static let videoPort: UInt16 = 9414
    public static let audioPort: UInt16 = 9415
}
