import AudioToolbox
import Foundation

struct HardwareError: LocalizedError {
    let operation: String
    var status: OSStatus = 0
    var errorDescription: String? { status == 0 ? operation : "\(operation) (\(status))" }
}

func checked(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw HardwareError(operation: operation, status: status) }
}

struct Property: Hashable {
    let object: AudioObjectID
    let selector: AudioObjectPropertySelector
    var scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    var element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain

    init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ element: UInt32 = 0) {
        self.object = object
        self.selector = selector
        self.scope = scope
        self.element = element
    }

    var address: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    func value<T: BitwiseCopyable>(_ type: T.Type = T.self) -> T? {
        var addr = address
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { storage in
            guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, storage.baseAddress!) == noErr,
                  size == MemoryLayout<T>.size else { return nil }
            return storage.baseAddress!.pointee
        }
    }

    func string() -> String? {
        value(Unmanaged<CFString>.self)?.takeRetainedValue() as String?
    }

    func ids() -> [UInt32] {
        var addr = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0, size.isMultiple(of: 4) else { return [] }
        var result = [UInt32](repeating: 0, count: Int(size) / 4)
        let status = result.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, bytes.baseAddress!)
        }
        return status == noErr ? Array(result.prefix(Int(size) / 4)) : []
    }

    func channelCounts() throws -> [Int] {
        var addr = address
        var bytes: UInt32 = 0
        try checked(AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &bytes), "Read channel layout size")
        let offset = MemoryLayout<AudioBufferList>.stride - MemoryLayout<AudioBuffer>.stride
        guard bytes >= MemoryLayout<UInt32>.size else { throw HardwareError(operation: "Invalid channel layout") }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try checked(AudioObjectGetPropertyData(object, &addr, 0, nil, &bytes, storage), "Read channel layout")
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        let count = Int(storage.load(as: UInt32.self))
        if count == 0 { return [] }
        guard bytes >= offset, count <= (Int(bytes) - offset) / MemoryLayout<AudioBuffer>.stride else { throw HardwareError(operation: "Incomplete channel layout") }
        return UnsafeMutableAudioBufferListPointer(list).map { Int($0.mNumberChannels) }
    }

    var writable: Bool {
        var addr = address
        var writable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(object, &addr, &writable) == noErr && writable.boolValue
    }

    @discardableResult
    func set<T: BitwiseCopyable>(_ newValue: T) -> OSStatus {
        var addr = address
        return withUnsafePointer(to: newValue) {
            AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
    }
}

let systemObject = AudioObjectID(kAudioObjectSystemObject)
let outputScope = kAudioObjectPropertyScopeOutput
let inputScope = kAudioObjectPropertyScopeInput
let privateDevicePrefix = "local.VolumeMixer.aggregate."

/// The hardware queue owns the dictionary and adds/removes the exact same block and queue.
final class HardwareListeners {
    let queue: DispatchQueue
    private var listeners: [Property: AudioObjectPropertyListenerBlock] = [:]

    init(queue: DispatchQueue) { self.queue = queue }

    func replace(with wanted: Set<Property>, changed: @escaping @Sendable (Property) -> Void) {
        for (property, block) in listeners where !wanted.contains(property) {
            var address = property.address
            AudioObjectRemovePropertyListenerBlock(property.object, &address, queue, block)
            listeners.removeValue(forKey: property)
        }
        for property in wanted where listeners[property] == nil {
            var address = property.address
            let block: AudioObjectPropertyListenerBlock = { _, _ in changed(property) }
            if AudioObjectAddPropertyListenerBlock(property.object, &address, queue, block) == noErr {
                listeners[property] = block
            }
        }
    }
}
