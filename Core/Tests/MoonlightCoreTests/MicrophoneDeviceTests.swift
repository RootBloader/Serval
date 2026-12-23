import CoreAudio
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

    @Test func theWatchInstallsAndRemovesCleanly() async {
        // The listener is removed in deinit. What this checks is that adding
        // and dropping one does not trip the HAL, which is the failure that
        // would otherwise only show up as a crash on the next device change.
        do {
            let watch = MicrophoneDeviceWatch(queue: .main) {}
            _ = watch
        }
        #expect(Bool(true))
    }
}
