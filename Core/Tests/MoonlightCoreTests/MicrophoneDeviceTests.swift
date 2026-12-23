import CoreAudio
import Dispatch
import Testing
@testable import MoonlightCore

// Input device enumeration. This talks to the real Core Audio HAL, so what it
// can assert depends on the machine: a build machine with no microphone is a
// legitimate configuration and must not fail the suite. Everything here is
// therefore either a property that holds for any device list, including an
// empty one, or a fallback rule that can be checked without hardware.

@Suite struct MicrophoneDeviceTests {
    @Test func enumerationDoesNotCrashAndReportsInputsOnly() {
        let devices = MicrophoneDevices.available()
        // The list may legitimately be empty. What must hold is that anything
        // reported really is an input, because the picker offers these as
        // microphones and opening an output-only device would fail later with a
        // much less obvious error.
        for device in devices {
            #expect(device.inputChannelCount > 0,
                    "\(device.name) was listed with \(device.inputChannelCount) input channels")
            #expect(!device.uid.isEmpty, "\(device.name) has no UID to persist")
            #expect(!device.name.isEmpty, "device \(device.uid) has no display name")
        }
    }

    @Test func uidsAreUnique() {
        let devices = MicrophoneDevices.available()
        let uids = Set(devices.map(\.uid))
        // The UID is the persistence key, so a duplicate would make a stored
        // preference ambiguous.
        #expect(uids.count == devices.count,
                "\(devices.count) devices produced \(uids.count) distinct UIDs")
    }

    @Test func lookupByUIDFindsWhatEnumerationListed() throws {
        let devices = MicrophoneDevices.available()
        try withKnownIssue("no input device on this machine", isIntermittent: true) {
            let first = try #require(devices.first)
            let found = try #require(MicrophoneDevices.device(uid: first.uid))
            #expect(found.uid == first.uid)
            #expect(found.name == first.name)
        } when: {
            devices.isEmpty
        }
    }

    @Test func lookupByUnknownUIDReturnsNothing() {
        // The remembered-but-absent case: an unplugged interface. It must come
        // back nil rather than resolving to some other microphone.
        #expect(MicrophoneDevices.device(uid: "not-a-real-device-uid") == nil)
    }

    @Test func resolveFallsBackToTheSystemDefault() {
        // An unknown preference must not leave the mic with nothing when a
        // perfectly good default exists.
        let fallback = MicrophoneDevices.resolve(preferredUID: "not-a-real-device-uid")
        #expect(fallback?.uid == MicrophoneDevices.systemDefault()?.uid)
    }

    @Test func resolvePrefersTheStoredDeviceWhenItIsPresent() throws {
        let devices = MicrophoneDevices.available()
        try withKnownIssue("no input device on this machine", isIntermittent: true) {
            let last = try #require(devices.last)
            let resolved = try #require(MicrophoneDevices.resolve(preferredUID: last.uid))
            #expect(resolved.uid == last.uid)
        } when: {
            devices.isEmpty
        }
    }

    @Test func resolveWithNoPreferenceIsTheSystemDefault() {
        #expect(MicrophoneDevices.resolve(preferredUID: nil)?.uid
                == MicrophoneDevices.systemDefault()?.uid)
    }

    @Test func theSystemDefaultIsAlsoAnEnumeratedDevice() {
        // If the default is not in the list, the picker cannot show it as
        // selected and the UI would look like nothing is chosen.
        guard let fallback = MicrophoneDevices.systemDefault() else { return }
        #expect(MicrophoneDevices.available().contains { $0.uid == fallback.uid })
    }

    @Test func aDroppedWatchIsNotCalledAgain() throws {
        // The power hint is a HAL property that only applies to this process.
        // Changing it sends a real notification and touches no device.
        func setPowerHint(_ hint: AudioHardwarePowerHint) throws {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyPowerHint,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var value = hint.rawValue
            try #require(AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                                    UInt32(MemoryLayout<UInt32>.size), &value) == noErr)
        }
        try setPowerHint(.none)
        defer { try? setPowerHint(.none) }

        let queue = DispatchQueue(label: "MicrophoneDeviceTests.watch")
        let calls = DispatchSemaphore(value: 0)
        var watch: MicrophoneDeviceWatch? = MicrophoneDeviceWatch(
            selectors: [kAudioHardwarePropertyPowerHint], queue: queue) { calls.signal() }
        try setPowerHint(.favorSavingPower)
        #expect(calls.wait(timeout: .now() + 5) == .success)
        withExtendedLifetime(watch) {}
        watch = nil

        // A second watch shows when the next notification has arrived, so the
        // test doesn't have to guess how long to wait for a call that shouldn't
        // come.
        let control = DispatchSemaphore(value: 0)
        let second = MicrophoneDeviceWatch(
            selectors: [kAudioHardwarePropertyPowerHint], queue: queue) { control.signal() }
        try setPowerHint(.none)
        #expect(control.wait(timeout: .now() + 5) == .success)
        withExtendedLifetime(second) {}
        queue.sync {}
        #expect(calls.wait(timeout: .now()) == .timedOut, "the first watch's listener was never removed")
    }
}
