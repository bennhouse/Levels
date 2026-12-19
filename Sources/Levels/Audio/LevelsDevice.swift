import CoreAudio
import Foundation

/// Talks to Levels' audio driver (see Driver/LevelsDriver.c): it publishes the "Levels" device while
/// Levels runs, takes each app's volume, and reports diagnostics.
///
/// The device exists only while published: the driver removes it as soon as the process that
/// published it is gone, so a crash never leaves the system playing into a device nobody reads.
enum LevelsDevice {
    static let bundleID = "local.levels.driver"
    static let uid = "local.levels.driver.device"
    static let publishSelector: AudioObjectPropertySelector = 0x6C76_6F6E   // 'lvon'
    static let gainSelector: AudioObjectPropertySelector = 0x6C76_676E      // 'lvgn'
    static let diagSelector: AudioObjectPropertySelector = 0x6C76_6467      // 'lvdg'

    /// The driver's plug-in object, if the driver is installed.
    static var plugIn: AudioObjectID? {
        var address = HAL.address(kAudioHardwarePropertyTranslateBundleIDToPlugIn)
        var bundle = bundleID as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &bundle) {
            AudioObjectGetPropertyData(HAL.system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static var isInstalled: Bool { plugIn != nil }

    /// The device, while published.
    static var device: AudioObjectID? { HAL.deviceID(forUID: uid) }

    /// Publishes the device for this process, or removes it.
    @discardableResult
    static func publish(_ on: Bool) -> Bool {
        guard let plugIn else { return false }
        return setPropertyList(plugIn, publishSelector, NSNumber(value: on ? getpid() : 0))
    }

    /// Waits up to `timeout` for the device to appear after publishing.
    static func waitForDevice(timeout: TimeInterval = 2) -> AudioObjectID? {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            if let device { return device }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return device
    }

    /// Each app's volume by process id (1 = unchanged). Processes not listed play unchanged.
    static func setGains(_ gains: [pid_t: Float]) {
        guard let device else { return }
        var dict: [String: NSNumber] = [:]
        for (pid, gain) in gains where gain != 1 { dict[String(pid)] = NSNumber(value: gain) }
        setPropertyList(device, gainSelector, dict as NSDictionary)
    }

    static func diagnostics() -> [String: Double] {
        guard let device else { return [:] }
        var address = HAL.address(diagSelector)
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<CFPropertyList>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return [:] }
        return (value.takeRetainedValue() as? [String: Double]) ?? [:]
    }

    @discardableResult
    private static func setPropertyList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: AnyObject) -> Bool {
        var address = HAL.address(selector)
        var plist: CFPropertyList = value
        return withUnsafeMutablePointer(to: &plist) {
            AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), $0)
        } == noErr
    }
}
