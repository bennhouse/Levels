import AudioToolbox
import CoreAudio
import Foundation

/// Small typed wrappers around the Core Audio HAL property calls.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        return AudioObjectHasProperty(object, &a)
    }

    static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(object, &a),
              AudioObjectIsPropertySettable(object, &a, &settable) == noErr else { return false }
        return settable.boolValue
    }

    static func get<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, default value: T) -> T {
        var a = address
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(object, &a),
              withUnsafeMutableBytes(of: &result, { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0.baseAddress!) }) == noErr
        else { return value }
        return result
    }

    @discardableResult
    static func set<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var a = address
        var v = value
        return withUnsafeBytes(of: &v) { AudioObjectSetPropertyData(object, &a, 0, nil, UInt32($0.count), $0.baseAddress!) } == noErr
    }

    static func array<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, of type: T.Type,
                         qualifier: UnsafeRawPointer? = nil, qualifierSize: UInt32 = 0) -> [T] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectHasProperty(object, &a),
              AudioObjectGetPropertyDataSize(object, &a, qualifierSize, qualifier, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(object, &a, qualifierSize, qualifier, &size, buffer) == noErr else { return [] }
        let typed = buffer.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
        var a = address
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectHasProperty(object, &a),
              AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// Calls `block` on the main queue whenever the property changes. Returns a token for `stopListening`.
    static func listen(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress,
                       _ block: @escaping () -> Void) -> Listener? {
        var a = address
        let wrapped: AudioObjectPropertyListenerBlock = { _, _ in block() }
        guard AudioObjectAddPropertyListenerBlock(object, &a, .main, wrapped) == noErr else { return nil }
        return Listener(object: object, address: address, block: wrapped)
    }

    final class Listener {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock

        init(object: AudioObjectID, address: AudioObjectPropertyAddress, block: @escaping AudioObjectPropertyListenerBlock) {
            self.object = object
            self.address = address
            self.block = block
        }

        deinit {
            var a = address
            AudioObjectRemovePropertyListenerBlock(object, &a, .main, block)
        }
    }

    // MARK: Devices

    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var cfUID = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<CFString>.size), ptr, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static func uid(of device: AudioObjectID) -> String? {
        string(device, address(kAudioDevicePropertyDeviceUID))
    }

    static func defaultDevice(input: Bool) -> AudioObjectID {
        get(system, address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice),
            default: AudioObjectID(kAudioObjectUnknown))
    }

    static func streamCount(of device: AudioObjectID, input: Bool) -> Int {
        array(device, address(kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput),
              of: AudioStreamID.self).count
    }

    static func channelCount(of device: AudioObjectID, input: Bool) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
