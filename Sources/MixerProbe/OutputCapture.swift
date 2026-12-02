import CoreAudio
import Foundation
import Synchronization

enum ProbeHAL {
    static func property(_ object: UInt32, _ selector: UInt32, scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
    }
    static func list(_ object: UInt32, _ selector: UInt32, scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
        var a = property(object, selector, scope: scope), bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &bytes) == 0, bytes > 0 else { return [] }
        var result = [UInt32](repeating: 0, count: Int(bytes / 4))
        let status = result.withUnsafeMutableBytes { AudioObjectGetPropertyData(object, &a, 0, nil, &bytes, $0.baseAddress!) }
        return status == 0 ? Array(result.prefix(Int(bytes / 4))) : []
    }
    static func name(_ id: UInt32, _ selector: UInt32) -> String? {
        var a = property(id, selector), value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    static func process(_ pid: pid_t) -> UInt32? {
        var pid = pid, id: UInt32 = 0, size: UInt32 = 4
        let system = UInt32(kAudioObjectSystemObject)
        var address = property(system, kAudioHardwarePropertyTranslatePIDToProcessObject)
        guard AudioObjectGetPropertyData(system, &address, 4, &pid, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }
    static func identity(_ id: UInt32) -> String? {
        name(id, kAudioDevicePropertyDeviceUID) ?? name(id, kAudioTapPropertyUID)
    }
    static func owned() -> Set<UInt32> {
        let system = UInt32(kAudioObjectSystemObject)
        return Set(list(system, kAudioHardwarePropertyDevices).filter { name($0, kAudioDevicePropertyDeviceUID)?.hasPrefix("local.VolumeMixer.") == true }
            + list(system, kAudioHardwarePropertyTapList).filter { name($0, kAudioObjectPropertyName)?.hasPrefix("Volume Mixer •") == true })
    }
    static func check(_ status: OSStatus, _ operation: String) throws {
        if status != noErr { throw ProbeError("\(operation) failed (\(status))") }
    }
}

private struct CaptureBuffer: ~Copyable {
    let samples: UnsafeMutablePointer<Float>
    let origins: UnsafeMutablePointer<UInt64> // immutable once the sample count publishes the block
    let capacity: Int
    let count = Atomic<Int>(0)
    let hostTicksPerFrame: Double
    let lastGap = Atomic<Int>(-1)
    var expectedSampleTime: Double?
}

private let captureOutput: AudioDeviceIOProc = { _, _, inputs, stamp, _, _, context in
    guard let buffer = context?.assumingMemoryBound(to: CaptureBuffer.self), inputs.pointee.mNumberBuffers > 0 else { return 0 }
    let input = inputs.pointee.mBuffers
    let channels = Int(input.mNumberChannels)
    guard channels > 0, let raw = input.mData else { return 0 }
    let frames = Int(input.mDataByteSize) / 4 / channels
    let start = buffer.pointee.count.load(ordering: .relaxed)
    let n = min(frames, buffer.pointee.capacity - start)
    guard n > 0 else { return 0 }
    if stamp.pointee.mFlags.contains(.hostTimeValid) {
        let offset = UInt64(Double(start) * buffer.pointee.hostTicksPerFrame)
        buffer.pointee.origins[start] = stamp.pointee.mHostTime &- offset
    }
    if stamp.pointee.mFlags.contains(.sampleTimeValid) {
        if let next = buffer.pointee.expectedSampleTime, abs(next - stamp.pointee.mSampleTime) > 1 {
            buffer.pointee.lastGap.store(start, ordering: .relaxed)
        }
        buffer.pointee.expectedSampleTime = stamp.pointee.mSampleTime + Double(frames)
    }
    let samples = raw.assumingMemoryBound(to: Float.self)
    for i in 0..<n { buffer.pointee.samples[start + i] = samples[i * channels] }
    buffer.pointee.count.store(start + n, ordering: .releasing)
    return 0
}

/// A process- and device-scoped reference. Samples and per-block timestamps live only
/// in this fixture, including when unrelated applications are playing on the same Mac.
final class OutputCapture {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var buffer: UnsafeMutablePointer<CaptureBuffer>?
    private(set) var rate: Double = 0
    var count: Int { buffer?.pointee.count.load(ordering: .acquiring) ?? 0 }
    var lastGap: Int { buffer?.pointee.lastGap.load(ordering: .relaxed) ?? -1 }

    convenience init(deviceUID: String, pid: pid_t) throws {
        try self.init(deviceUID: deviceUID, pids: [pid])
    }

    init(deviceUID: String, pids: [pid_t]) throws {
        let objects = pids.compactMap(ProbeHAL.process)
        guard !objects.isEmpty, objects.count == pids.count else { throw ProbeError("Missing reference process") }
        let description = CATapDescription(processes: objects, deviceUID: deviceUID, stream: 0)
        description.isPrivate = true
        description.muteBehavior = .unmuted
        description.name = "Volume Mixer • probe output reference"
        do {
            try ProbeHAL.check(AudioHardwareCreateProcessTap(description, &tap), "Create output observer")
            var fmt = AudioStreamBasicDescription()
            var addr = ProbeHAL.property(tap, kAudioTapPropertyFormat)
            var size = UInt32(MemoryLayout.size(ofValue: fmt))
            try ProbeHAL.check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &fmt), "Read output observer format")
            guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  fmt.mBitsPerChannel == 32, (8000...768000).contains(fmt.mSampleRate) else { throw ProbeError("Observer requires float PCM") }
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Volume Mixer probe reference",
                kAudioAggregateDeviceUIDKey: "local.VolumeMixer.probe." + UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
            ]
            try ProbeHAL.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "Create output observer device")
            addr = ProbeHAL.property(device, kAudioDevicePropertyNominalSampleRate)
            size = 8
            try ProbeHAL.check(AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate), "Read capture clock")
            guard (8000...768000).contains(rate) else { throw ProbeError("Invalid observer sample rate") }
            let capacity = Int(rate * 12)
            let ptr = UnsafeMutablePointer<CaptureBuffer>.allocate(capacity: 1)
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            let ticks = 1e9 / rate * Double(timebase.denom) / Double(timebase.numer)
            let origins = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
            origins.initialize(repeating: 0, count: capacity)
            ptr.initialize(to: CaptureBuffer(samples: .allocate(capacity: capacity), origins: origins, capacity: capacity, hostTicksPerFrame: ticks))
            buffer = ptr
            try ProbeHAL.check(AudioDeviceCreateIOProcID(device, captureOutput, ptr, &io), "Register output observer")
            try ProbeHAL.check(AudioDeviceStart(device, io), "Start output observer")
        } catch { close(); throw error }
    }

    func hostTime(at frame: Int) throws -> UInt64 {
        guard let buffer, frame >= 0, frame < count else { throw ProbeError("Missing observer timestamp") }
        for i in stride(from: frame, through: 0, by: -1) where buffer.pointee.origins[i] != 0 {
            return buffer.pointee.origins[i] + UInt64(Double(frame) * buffer.pointee.hostTicksPerFrame)
        }
        throw ProbeError("Observer has no valid host clock")
    }

    func samples(from start: Int, to end: Int) throws -> [Float] {
        guard let buffer, start >= 0, end <= count, start < end else { throw ProbeError("Incomplete observer samples") }
        guard !(start..<end).contains(lastGap) else { throw ProbeError("Observer timestamp discontinuity inside measurement window") }
        return Array(UnsafeBufferPointer(start: buffer.pointee.samples + start, count: end - start))
    }
    func close() {
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io); self.io = nil }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        if let buffer {
            buffer.pointee.samples.deallocate()
            buffer.pointee.origins.deallocate()
            buffer.deinitialize(count: 1); buffer.deallocate()
            self.buffer = nil
        }
    }
    deinit { close() }
}
