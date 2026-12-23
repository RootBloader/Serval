import CoreAudio
import os

/// The workgroup of the output device's I/O thread, and joining a thread to it.
///
/// A thread that decodes audio for the current I/O cycle shares the output
/// device's deadline, and the way to tell the scheduler that is
/// `os_workgroup_join`, not a hand-picked QoS class. The system then accounts
/// for the whole group's CPU use together when it decides how hard to run the
/// cores.
///
/// ### Getting at it from Swift
///
/// The route the AudioToolbox headers recommend, `AUAudioUnit.osWorkgroup` or
/// `kAudioOutputUnitProperty_OSWorkgroup`, is marked
/// `__SWIFT_UNAVAILABLE_MSG("Swift is not supported for use with audio realtime
/// threads")` and will not compile from Swift at all. Core Audio's
/// device-level spelling of the same object,
/// `kAudioDevicePropertyIOThreadOSWorkgroup`, carries no such annotation and is
/// an ordinary `AudioObjectGetPropertyData` read, so that is the route taken
/// here. `AudioWorkInterval.h` says both properties name the same device-owned
/// workgroup.
///
/// The `os_workgroup_join` family is `swift_private` rather than unavailable,
/// which is why the calls below wear a double underscore. Both are documented
/// real-time safe.
///
/// ### Which device
///
/// This reads the system's default output device. ``AudioEngineRenderer`` never
/// assigns a device to its `AVAudioEngine`, so the engine plays through the
/// default one too. If the user changes the default mid-stream the engine
/// follows and this handle goes stale; joining a stale workgroup is a wasted
/// hint, not a fault, and the next stream picks up the new one.
enum AudioOutputWorkgroup {
    /// The default output device's I/O workgroup, or nil when there is no
    /// output device, which is the normal state on a build machine.
    static func current() -> os_workgroup_t? {
        guard let device = defaultOutputDevice() else { return nil }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOThreadOSWorkgroup,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UnsafeMutableRawPointer?
        var size = UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }

        // The header says this property returns a +1 reference the caller owns,
        // so the reference is taken rather than retained again.
        return Unmanaged<os_workgroup_t>.fromOpaque(value).takeRetainedValue()
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                                &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }
}
