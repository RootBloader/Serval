import AudioToolbox
import CoreAudioTypes

/// Opus decoding through Core Audio's own `AudioConverter`, with no third-party
/// codec in the build.
///
/// macOS ships an Opus decoder: `kAudioFormatOpus` appears in
/// `kAudioFormatProperty_DecodeFormatIDs`, and an `AudioConverterRef` built from
/// an Opus source format to 32-bit float LPCM accepts raw Opus packets, TOC byte
/// and all, which is exactly the shape the C core hands over.
///
/// ### What it will not do
///
/// Core Audio's decoder is a plain Opus decoder, not an Opus *multistream*
/// decoder, so it handles one stream of one or two channels. Surround from a
/// host arrives as four or five coupled streams and needs
/// `opus_multistream_decode`, which is why ``OpusDecoding`` is a protocol and
/// why this initializer throws rather than guesses when it is handed a
/// multistream configuration.
public final class CoreAudioOpusDecoder: OpusDecoding, @unchecked Sendable {
    // @unchecked because AudioConverterRef is an opaque C pointer with no
    // Sendable conformance. The object is built on the setup path and then used
    // from one thread only, the C core's audio thread, one packet at a time;
    // AudioConverter is not thread-safe and nothing here makes it concurrent.

    private let converter: AudioConverterRef
    private let channelCount: Int
    private let maximumFrames: Int

    public init(configuration: OpusStreamConfiguration) throws {
        guard configuration.streams == 1 else {
            throw OpusDecoderError.unsupportedConfiguration(
                "Core Audio decodes a single Opus stream; this one has \(configuration.streams).")
        }
        guard configuration.channelCount == 1 || configuration.channelCount == 2 else {
            throw OpusDecoderError.unsupportedConfiguration(
                "Core Audio decodes mono or stereo Opus; this one has \(configuration.channelCount) channels.")
        }
        guard configuration.sampleRate > 0, configuration.samplesPerFrame > 0 else {
            throw OpusDecoderError.unsupportedConfiguration(
                "The stream reports \(configuration.sampleRate) Hz and \(configuration.samplesPerFrame) samples per packet.")
        }

        let channels = UInt32(configuration.channelCount)
        let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size)

        // The compressed side carries no flags and no byte counts; the packet
        // length arrives with each packet. samplesPerFrame comes from the core
        // rather than a constant because the host chooses the packet duration.
        var source = AudioStreamBasicDescription()
        source.mSampleRate = Double(configuration.sampleRate)
        source.mFormatID = kAudioFormatOpus
        source.mChannelsPerFrame = channels
        source.mFramesPerPacket = UInt32(configuration.samplesPerFrame)

        // Interleaved float is what the ring buffer and AVAudioEngine both want,
        // so the converter does the deinterleave-free thing and nothing copies
        // the samples again after this.
        var destination = AudioStreamBasicDescription(
            mSampleRate: Double(configuration.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0)

        var converter: AudioConverterRef?
        let status = AudioConverterNew(&source, &destination, &converter)
        guard status == noErr, let converter else {
            throw OpusDecoderError.converterUnavailable(status: status)
        }

        self.converter = converter
        self.channelCount = configuration.channelCount
        self.maximumFrames = configuration.samplesPerFrame
    }

    deinit {
        AudioConverterDispose(converter)
    }

    /// Decodes one packet. Runs on the core's audio thread: no locks, no
    /// allocation, everything it needs on the stack or built in `init`.
    public func decode(_ packet: UnsafeRawBufferPointer,
                       into output: UnsafeMutableBufferPointer<Float>) throws -> Int {
        guard let packetBase = packet.baseAddress, !packet.isEmpty,
              let outputBase = output.baseAddress else { return 0 }

        let requestedFrames = min(maximumFrames, output.count / channelCount)
        guard requestedFrames > 0 else { return 0 }

        var packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(packet.count))

        var frames = UInt32(requestedFrames)
        var bufferList = AudioBufferList()
        bufferList.mNumberBuffers = 1
        bufferList.mBuffers.mNumberChannels = UInt32(channelCount)
        bufferList.mBuffers.mDataByteSize =
            UInt32(requestedFrames * channelCount * MemoryLayout<Float>.size)
        bufferList.mBuffers.mData = UnsafeMutableRawPointer(outputBase)

        let status = withUnsafeMutablePointer(to: &packetDescription) { description in
            var source = OpusPacketSource(
                // Core Audio only reads the compressed bytes; the cast is the
                // API asking for a mutable pointer it has no reason to use.
                data: UnsafeMutableRawPointer(mutating: packetBase),
                byteCount: UInt32(packet.count),
                channelCount: UInt32(channelCount),
                description: description,
                consumed: false)
            return withUnsafeMutablePointer(to: &source) { source in
                AudioConverterFillComplexBuffer(converter,
                                                supplyOnePacket,
                                                UnsafeMutableRawPointer(source),
                                                &frames,
                                                &bufferList,
                                                nil)
            }
        }

        if frames > 0 { return Int(frames) }
        // No samples and no explanation: the packet is the problem. A converter
        // that simply wanted more input reports that with the sentinel below,
        // and a decoder priming its first packet reports noErr with no frames.
        guard status == noErr || status == kNoMoreOpusPackets else {
            throw OpusDecoderError.packetRejected(status: status)
        }
        return 0
    }
}

// MARK: - Feeding the converter

/// The one packet a `decode` call has, as the input callback sees it. A struct
/// on `decode`'s stack, so supplying a packet costs no allocation.
private struct OpusPacketSource {
    var data: UnsafeMutableRawPointer
    var byteCount: UInt32
    var channelCount: UInt32
    var description: UnsafeMutablePointer<AudioStreamPacketDescription>
    var consumed: Bool
}

/// Returned by the input callback once the call's single packet has been handed
/// over.
///
/// It has to be a non-zero status. `noErr` with zero packets means end of
/// stream to `AudioConverter`, and a converter told that stays ended: feeding it
/// further packets afterwards produces nothing at all. The value is arbitrary
/// and never escapes ``CoreAudioOpusDecoder/decode(_:into:)``.
private let kNoMoreOpusPackets: OSStatus = 0x6E6D6F72 // 'nmor'

/// Hands the converter the one packet and then reports that there is no more.
///
/// Captures nothing, which is what makes it a C function pointer; the packet
/// arrives through the user-data pointer instead.
private let supplyOnePacket: AudioConverterComplexInputDataProc = {
    _, packetCount, bufferList, packetDescriptions, userData in
    guard let userData else {
        packetCount.pointee = 0
        return kNoMoreOpusPackets
    }
    let source = userData.assumingMemoryBound(to: OpusPacketSource.self)
    if source.pointee.consumed {
        packetCount.pointee = 0
        return kNoMoreOpusPackets
    }
    source.pointee.consumed = true

    packetCount.pointee = 1
    bufferList.pointee.mNumberBuffers = 1
    bufferList.pointee.mBuffers.mNumberChannels = source.pointee.channelCount
    bufferList.pointee.mBuffers.mDataByteSize = source.pointee.byteCount
    bufferList.pointee.mBuffers.mData = source.pointee.data
    packetDescriptions?.pointee = source.pointee.description
    return noErr
}
