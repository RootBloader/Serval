import AVFAudio
import AudioToolbox
import CoreAudio

/// What an input device gives: its rate and how many channels.
struct MicrophoneFormat: Equatable, Sendable {
    let sampleRate: Double
    let channelCount: Int
}

/// One input device, opened on its own HAL audio unit.
///
/// The unit calls back once per I/O cycle with what the device just recorded,
/// usually 512 frames. Every call here returns a status, so nothing can raise
/// an Objective-C exception that Swift can't catch.
///
/// The callback runs on the device's real-time thread. Rendering into
/// ``buffer`` and handing it to `receive` is all it does.
final class MicrophoneInput: @unchecked Sendable {
    // @unchecked because AudioUnit is a pointer and AVAudioPCMBuffer is not
    // Sendable. `buffer` and `receive` are set before the unit starts, and only
    // the I/O thread touches them until ``close()`` has disposed of the unit.

    let device: MicrophoneDevice
    /// What the device gave when it was opened. ``currentFormat`` is what it
    /// gives now.
    private(set) var format = MicrophoneFormat(sampleRate: 0, channelCount: 0)

    private let unit: AudioUnit
    private let formatChanged: @Sendable () -> Void
    private var buffer: AVAudioPCMBuffer?
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var closed = false

    /// The unit's element for input. Element 0 is output, which stays off.
    private static let inputElement: AudioUnitElement = 1

    /// Selects the device and reads what it gives, without starting it.
    ///
    /// `formatChanged` runs on whichever thread noticed the change, sometimes
    /// before this returns, so it must hand the work on.
    init(device: MicrophoneDevice, formatChanged: @escaping @Sendable () -> Void) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw MicrophoneCaptureError.wouldNotStart(status: kAudioUnitErr_NoConnection)
        }
        let status = AudioComponentInstanceNew(component, &instance)
        guard status == noErr, let instance else {
            throw MicrophoneCaptureError.wouldNotStart(status: status)
        }
        self.unit = instance
        self.device = device
        self.formatChanged = formatChanged

        // Input on and output off come before the device: a unit with output
        // on can't select a device that only records.
        try check(set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, Self.inputElement, UInt32(1)))
        try check(set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0)))
        let selected = set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device.id)
        guard selected == noErr else {
            throw MicrophoneCaptureError.deviceUnavailable(name: device.name, status: selected)
        }

        // Listening starts before the format is read, so a change after the
        // read is always reported.
        try check(AudioUnitAddPropertyListener(unit, kAudioUnitProperty_StreamFormat, { context, _, _, scope, element in
            // The device's side only. The other side is what this class sets.
            guard scope == kAudioUnitScope_Input, element == MicrophoneInput.inputElement else { return }
            Unmanaged<MicrophoneInput>.fromOpaque(context).takeUnretainedValue().formatChanged()
        }, context))

        // A device that went away between enumeration and open has no format.
        guard let format = currentFormat else {
            throw MicrophoneCaptureError.noInputFormat(name: device.name)
        }
        self.format = format
    }

    deinit {
        close()
    }

    /// What the device gives now, or nil when it gives nothing.
    var currentFormat: MicrophoneFormat? {
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                   Self.inputElement, &description, &size) == noErr,
              description.mSampleRate > 0, description.mChannelsPerFrame > 0 else { return nil }
        return MicrophoneFormat(sampleRate: description.mSampleRate,
                                channelCount: Int(description.mChannelsPerFrame))
    }

    /// Whether the unit is still running.
    var isRunning: Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
                                    kAudioUnitScope_Global, 0, &running, &size) == noErr && running != 0
    }

    /// Starts the device. `receive` gets each buffer on the I/O thread, as
    /// `channels` channels of 32-bit float at the device's own rate.
    func start(channels: Int, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        // The unit converts sample types and drops channels past the ones asked
        // for. It can't resample an input, so the rate stays the device's.
        guard let client = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: format.sampleRate,
                                         channels: AVAudioChannelCount(channels),
                                         interleaved: false) else {
            throw MicrophoneCaptureError.noInputFormat(name: device.name)
        }
        try check(set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, Self.inputElement,
                      client.streamDescription.pointee))
        try check(set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                      AURenderCallbackStruct(inputProc: { context, flags, time, _, frames, _ in
                          Unmanaged<MicrophoneInput>.fromOpaque(context).takeUnretainedValue()
                              .render(flags: flags, time: time, frames: frames)
                      }, inputProcRefCon: context)))
        try check(AudioUnitInitialize(unit))

        // The largest callback the unit will make, which follows the device's
        // buffer size. Built-in and USB microphones allow up to 4096 frames, so
        // a buffer that grows later still fits.
        var maximum: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                                       kAudioUnitScope_Global, 0, &maximum, &size))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: max(maximum, 4_096)) else {
            throw MicrophoneCaptureError.noInputFormat(name: device.name)
        }
        self.buffer = buffer
        self.receive = receive
        try check(AudioOutputUnitStart(unit))
    }

    /// Stops the device and disposes of the unit. Safe to call twice.
    ///
    /// Stopping waits for a callback in flight, and there are none after the
    /// unit is gone, so `receive` is never called once this returns. Never
    /// call it from `receive`.
    func close() {
        guard !closed else { return }
        closed = true
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    // MARK: - The I/O thread

    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        time: UnsafePointer<AudioTimeStamp>,
                        frames: UInt32) -> OSStatus {
        guard let buffer, let receive, frames <= buffer.frameCapacity else { return noErr }
        // Sets the byte counts the unit reads as the space it has.
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, time, Self.inputElement, frames,
                                     buffer.mutableAudioBufferList)
        // -10863 when the device has changed rate since the unit was set up, so
        // no audio gets through at the wrong pitch while it is being reopened.
        guard status == noErr else { return status }
        receive(buffer)
        return noErr
    }

    // MARK: - Properties

    /// What the unit's callbacks are handed. Unretained: the unit is disposed
    /// of before this object goes.
    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    private func set<Value: BitwiseCopyable>(_ property: AudioUnitPropertyID,
                                             _ scope: AudioUnitScope,
                                             _ element: AudioUnitElement,
                                             _ value: Value) -> OSStatus {
        withUnsafeBytes(of: value) { bytes in
            AudioUnitSetProperty(unit, property, scope, element, bytes.baseAddress, UInt32(bytes.count))
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw MicrophoneCaptureError.wouldNotStart(status: status) }
    }
}
