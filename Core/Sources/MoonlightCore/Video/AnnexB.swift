import Foundation

/// Annex B elementary stream to the length-prefixed form VideoToolbox decodes.
///
/// The C core hands over frames as Annex B: every NAL unit introduced by a
/// start code. VideoToolbox wants the AVCC/HVCC shape instead, where each unit
/// is introduced by its own length as a four-byte big-endian integer and the
/// parameter sets live in the format description rather than in the sample.
///
/// A frame arrives as a chain of packet-sized buffers and a NAL unit can
/// straddle two of them, so everything here reads the chain as one logical byte
/// stream rather than one buffer at a time. Finding the boundaries copies
/// nothing; the payloads are copied once, straight into their destination.
enum AnnexB {
    /// One NAL unit's payload, located by offset and length in the stream the
    /// chunks form when read end to end.
    struct NALUnit: Hashable {
        var offset: Int
        var count: Int
    }

    /// Finds the NAL units in `chunks`.
    ///
    /// A start code is `00 00 01` with any number of leading zero bytes, all of
    /// which belong to the delimiter rather than to the unit before it. That is
    /// what makes `00 00 00 01` and `00 00 01` the same thing here, and it is
    /// also why a unit's trailing zero bytes are dropped: Annex B gives no way
    /// to tell them from the delimiter's leading ones, and the spec calls both
    /// padding.
    ///
    /// Bytes before the first start code belong to no unit and are discarded.
    static func nalUnits<Chunks: Sequence>(in chunks: Chunks) -> [NALUnit]
    where Chunks.Element == UnsafeRawBufferPointer {
        var units: [NALUnit] = []
        // An IDR frame is a handful of units; a P-frame is usually one. This is
        // the only allocation the scan makes.
        units.reserveCapacity(8)

        var zeros = 0
        var offset = 0
        var payloadOffset = -1

        for chunk in chunks {
            for byte in chunk {
                if byte == 0 {
                    zeros += 1
                } else {
                    if byte == 1, zeros >= 2 {
                        if payloadOffset >= 0 {
                            append(NALUnit(offset: payloadOffset,
                                           count: offset - zeros - payloadOffset),
                                   to: &units)
                        }
                        payloadOffset = offset + 1
                    }
                    zeros = 0
                }
                offset += 1
            }
        }

        // The last unit has no following start code to absorb its trailing zero
        // bytes, so they are trimmed here the same way. They are real: for H.264
        // and HEVC the core leaves the FEC zero padding on a frame's last packet
        // in place (VideoDepacketizer.c), and an encoder can pad between
        // parameter sets. A NAL unit never ends in 0x00 (its last byte holds the
        // stop bit or is an emulation-prevention 0x03), which makes any zeros
        // after it padding that must not count toward the length prefix.
        if payloadOffset >= 0 {
            append(NALUnit(offset: payloadOffset, count: offset - zeros - payloadOffset), to: &units)
        }
        return units
    }

    /// Bytes the length-prefixed form of `units` occupies: each payload plus
    /// its four-byte length.
    static func lengthPrefixedByteCount(of units: [NALUnit]) -> Int {
        units.reduce(0) { $0 + 4 + $1.count }
    }

    /// Writes `units` into `destination` as four-byte big-endian lengths each
    /// followed by its payload, reading the payloads out of `chunks`.
    ///
    /// `destination` must hold at least ``lengthPrefixedByteCount(of:)`` bytes.
    static func writeLengthPrefixed<Chunks: Sequence>(_ units: [NALUnit],
                                                      from chunks: Chunks,
                                                      to destination: UnsafeMutableRawBufferPointer)
    where Chunks.Element == UnsafeRawBufferPointer {
        var written = 0
        for unit in units {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { length in
                UnsafeMutableRawBufferPointer(rebasing: destination[written..<written + 4])
                    .copyMemory(from: length)
            }
            written += 4
            written += copy(unit, from: chunks, to: destination, at: written)
        }
    }

    /// The first NAL unit's payload, copied out of `bytes`.
    ///
    /// Parameter sets arrive with their start code attached and the format
    /// description constructors want them without it. Returns nil when there is
    /// no start code to strip, which means the buffer is not what the core
    /// documented and nothing good comes of guessing.
    static func firstNALUnit(in bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        guard let unit = nalUnits(in: CollectionOfOne(bytes)).first else { return nil }
        return Array(UnsafeRawBufferPointer(rebasing: bytes[unit.offset..<unit.offset + unit.count]))
    }

    // MARK: - Private

    private static func append(_ unit: NALUnit, to units: inout [NALUnit]) {
        // Two start codes back to back describe nothing.
        guard unit.count > 0 else { return }
        units.append(unit)
    }

    /// Copies one unit's payload out of the chunk chain, which may hold it in
    /// pieces. Returns the number of bytes written.
    private static func copy<Chunks: Sequence>(_ unit: NALUnit,
                                               from chunks: Chunks,
                                               to destination: UnsafeMutableRawBufferPointer,
                                               at destinationOffset: Int) -> Int
    where Chunks.Element == UnsafeRawBufferPointer {
        let end = unit.offset + unit.count
        var chunkOffset = 0
        var copied = 0

        for chunk in chunks {
            let chunkEnd = chunkOffset + chunk.count
            let from = max(unit.offset, chunkOffset)
            let to = min(end, chunkEnd)
            if from < to {
                let target = destinationOffset + copied
                UnsafeMutableRawBufferPointer(rebasing: destination[target..<target + (to - from)])
                    .copyMemory(from: UnsafeRawBufferPointer(
                        rebasing: chunk[(from - chunkOffset)..<(to - chunkOffset)]))
                copied += to - from
            }
            chunkOffset = chunkEnd
            if chunkOffset >= end { break }
        }
        return copied
    }
}
