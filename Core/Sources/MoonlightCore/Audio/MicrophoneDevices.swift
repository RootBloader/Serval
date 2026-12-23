import CoreAudio
import Foundation

/// One microphone the user could pick.
///
/// The `uid` is what gets persisted, never the `id`. An `AudioDeviceID` is a
/// process-local handle that Core Audio reuses freely: unplug a USB interface
/// and plug in a different one and the number can come back attached to another
/// device. The UID is a stable string the driver owns, so a preference written
/// against it still means the same microphone next week.
public struct MicrophoneDevice: Sendable, Hashable, Identifiable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    /// How many input channels the device offers. Kept because a device with
    /// none is not a microphone, and because it is worth showing when a name
    /// alone is ambiguous.
    public let inputChannelCount: Int

    public init(id: AudioDeviceID, uid: String, name: String, inputChannelCount: Int) {
        self.id = id
        self.uid = uid
        self.name = name
        self.inputChannelCount = inputChannelCount
    }
}

/// Enumerating the microphones attached to this Mac, and noticing when the set
/// changes.
///
/// This is the input-side companion to ``AudioOutputWorkgroup``, and it uses the
/// same size-then-data `AudioObjectGetPropertyData` shape: ask for the byte
/// count, allocate, ask again. Nothing here runs on an audio thread.
public enum MicrophoneDevices {
    /// Every device with at least one input channel, in the order Core Audio
    /// reports them.
    ///
    /// Aggregate and virtual devices are included deliberately. A Loopback or
    /// BlackHole device is a legitimate thing to stream from, and filtering by
    /// transport type would remove them along with nothing worth removing.
    public static func available() -> [MicrophoneDevice] {
        allDeviceIDs().compactMap(device(for:))
    }

    /// Looks up one device by the UID a preference stored.
    ///
    /// Returns nil when that microphone is not attached right now, which the
    /// picker shows as the remembered-but-absent case rather than silently
    /// changing the user's choice.
    public static func device(uid: String) -> MicrophoneDevice? {
        available().first { $0.uid == uid }
    }

    /// The system default input device, used when no preference is set.
    public static func systemDefault() -> MicrophoneDevice? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                                &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return self.device(for: device)
    }

    /// Resolves what the capture path should actually open.
    ///
    /// Preference first, system default second, nothing third. Falling back
    /// rather than failing is deliberate: a microphone that was unplugged
    /// should not stop a stream from having a working mic, it should just stop
    /// being the one in use.
    public static func resolve(preferredUID: String?) -> MicrophoneDevice? {
        if let preferredUID, let device = device(uid: preferredUID) { return device }
        return systemDefault()
    }

    // MARK: - Reading the device list

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let status = devices.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                       &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return devices
    }

    /// Builds a device, or nil when it has no input channels or no UID.
    private static func device(for id: AudioDeviceID) -> MicrophoneDevice? {
        let channels = inputChannelCount(of: id)
        guard channels > 0 else { return nil }
        guard let uid = string(kAudioDevicePropertyDeviceUID, of: id) else { return nil }
        // kAudioObjectPropertyName is the friendly name. A device with an empty
        // one is rare but real, and showing the UID beats showing a blank row,
        // the same fallback the display picker makes with an unnamed screen.
        let name = string(kAudioObjectPropertyName, of: id).flatMap { $0.isEmpty ? nil : $0 } ?? uid
        return MicrophoneDevice(id: id, uid: uid, name: name, inputChannelCount: channels)
    }

    /// Sums the channels across every buffer in the device's input stream
    /// configuration. Zero means this is an output-only device.
    private static func inputChannelCount(of id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }

        // AudioBufferList is variable length, so it cannot be a Swift value of
        // known size. Raw bytes with the alignment the struct wants.
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }

        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ selector: AudioObjectPropertySelector,
                               of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value as String
    }
}

// MARK: - Hot plug

/// Calls back whenever the set of audio devices or the default input changes,
/// so a picker can refresh instead of showing a device that was unplugged a
/// minute ago, and an open microphone can follow the default.
///
/// The display picker solves the same problem with
/// `NSApplication.didChangeScreenParametersNotification` and a generation
/// counter. Core Audio has no notification-centre equivalent, so this wraps the
/// HAL listener block into the same shape: a counter the UI can watch.
public final class MicrophoneDeviceWatch: @unchecked Sendable {
    // @unchecked because the listener block is invoked by the HAL on its own
    // queue. The block is built once in init and only read afterwards, and
    // everything it captures is the caller's closure.

    /// The HAL finds a listener to remove by its block's address, and returns no
    /// error when nothing matches. Swift imports the block parameter as a
    /// closure and wraps it in a new block on every call, so the block is kept
    /// as one and passed through a C function type that takes it unchanged.
    private typealias Listener = @convention(block) (
        UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    private typealias ListenerCall = @convention(c) (
        AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>,
        DispatchQueue?, @escaping Listener) -> OSStatus
    private static let addListener: ListenerCall = AudioObjectAddPropertyListenerBlock
    private static let removeListener: ListenerCall = AudioObjectRemovePropertyListenerBlock

    private let addresses: [AudioObjectPropertyAddress]
    private let listener: Listener
    /// The queue the listener was registered with, kept so it can be handed
    /// back at removal. Core Audio documents that parameter as the queue the
    /// block was being dispatched to, and passing a different value than was
    /// used at Add leaves the listener installed against a freed object.
    private let queue: DispatchQueue

    /// Starts watching. `changed` runs on `queue`, never on an audio thread.
    public convenience init(queue: DispatchQueue = .main, changed: @escaping @Sendable () -> Void) {
        self.init(selectors: [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice],
                  queue: queue, changed: changed)
    }

    /// Watches any properties of the audio system, so a test can use one that
    /// it can change.
    init(selectors: [AudioObjectPropertySelector],
         queue: DispatchQueue,
         changed: @escaping @Sendable () -> Void) {
        self.addresses = selectors.map {
            AudioObjectPropertyAddress(mSelector: $0,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
        }
        self.queue = queue
        self.listener = { _, _ in changed() }
        for var address in addresses {
            _ = Self.addListener(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }

    deinit {
        for var address in addresses {
            _ = Self.removeListener(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }
}
