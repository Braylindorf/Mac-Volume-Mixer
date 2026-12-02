import CoreAudio

/// Prepared once from each HAL virtual stream. The native Float32 branch is the common
/// path. Packed/padded integer and Float64 streams need no converter or scratch buffers.
struct PCMFormat: Equatable {
    let bytes: Int
    let floating: Bool
    let bigEndian: Bool
    let bits: Int
    let shift: Int
    let scale: Double
    static let native = Self(bytes: 4, floating: true, bigEndian: false, bits: 32, shift: 0, scale: 1)

    var isNativeFloat32: Bool { floating && bytes == MemoryLayout<Float>.size && !bigEndian }

    private init(bytes: Int, floating: Bool, bigEndian: Bool, bits: Int, shift: Int, scale: Double) {
        self.bytes = bytes
        self.floating = floating
        self.bigEndian = bigEndian
        self.bits = bits
        self.shift = shift
        self.scale = scale
    }

    init?(_ fmt: AudioStreamBasicDescription) {
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mChannelsPerFrame > 0, fmt.mFramesPerPacket == 1 else { return nil }
        let planar = fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = planar ? 1 : fmt.mChannelsPerFrame
        guard fmt.mBytesPerFrame.isMultiple(of: channels) else { return nil }
        bytes = Int(fmt.mBytesPerFrame / channels)
        bits = Int(fmt.mBitsPerChannel)
        floating = fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0
        bigEndian = fmt.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        if floating {
            guard (bits == 32 || bits == 64), bits == bytes * 8 else { return nil }
        } else {
            guard fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                  (1...4).contains(bytes), (8...bytes * 8).contains(bits) else { return nil }
        }
        shift = fmt.mFormatFlags & kAudioFormatFlagIsAlignedHigh == 0 ? 0 : bytes * 8 - bits
        scale = floating ? 1 : Double(UInt64(1) << (bits - 1))
    }

    @inline(__always) func read(_ p: UnsafeMutableRawPointer) -> Float {
        if floating {
            if bytes == 4 {
                let word = p.loadUnaligned(as: UInt32.self)
                return Float(bitPattern: bigEndian ? word.byteSwapped : word)
            }
            let word = p.loadUnaligned(as: UInt64.self)
            return Float(Double(bitPattern: bigEndian ? word.byteSwapped : word))
        }
        var word: UInt32 = 0
        for n in 0..<bytes {
            let offset = bigEndian ? bytes - 1 - n : n
            word |= UInt32(p.load(fromByteOffset: offset, as: UInt8.self)) << (n * 8)
        }
        let signed = Int32(bitPattern: (word >> shift) << (32 - bits)) >> (32 - bits)
        return Float(Double(signed) / scale)
    }

    @inline(__always) func write(_ x: Float, _ p: UnsafeMutableRawPointer) {
        if floating {
            if bytes == 4 {
                p.storeBytes(of: bigEndian ? x.bitPattern.byteSwapped : x.bitPattern, as: UInt32.self)
            } else {
                let word = Double(x).bitPattern
                p.storeBytes(of: bigEndian ? word.byteSwapped : word, as: UInt64.self)
            }
            return
        }
        let bounded = x.isFinite ? max(-scale, min(scale - 1, (Double(x) * scale).rounded())) : 0
        let word = UInt32(bitPattern: Int32(bounded)) << shift
        for n in 0..<bytes {
            let offset = bigEndian ? bytes - 1 - n : n
            p.storeBytes(of: UInt8(truncatingIfNeeded: word >> (n * 8)), toByteOffset: offset, as: UInt8.self)
        }
    }
}

struct StreamLayout {
    let channels: [Int]
    let codecs: [PCMFormat]

    /// HAL's stream configuration describes actual IOProc buffers. A two-channel
    /// noninterleaved ASBD can therefore map to two one-channel buffers.
    init(formats: [AudioStreamBasicDescription], buffers: [Int]) throws {
        let codecs = try formats.map { format -> PCMFormat in
            guard let codec = PCMFormat(format) else { throw HardwareError(operation: "Unsupported PCM format") }
            return codec
        }
        var expected: [Int] = [], perBuffer: [PCMFormat] = []
        for (format, codec) in zip(formats, codecs) {
            let count = Int(format.mChannelsPerFrame)
            let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            expected += planar ? Array(repeating: 1, count: count) : [count]
            perBuffer += Array(repeating: codec, count: planar ? count : 1)
        }
        guard expected == buffers else { throw HardwareError(operation: "Audio buffer layout is changing") }
        self.channels = expected
        self.codecs = perBuffer
    }

    func channel(_ index: Int) -> Channel? {
        guard var address = Channel.locate(index, in: channels) else { return nil }
        address.format = codecs[address.buffer]
        return address
    }
}
