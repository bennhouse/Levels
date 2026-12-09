import AudioToolbox
import CoreAudio
import Foundation
import IOKit.ps

struct AudioDevice: Identifiable, Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let symbol: String
}

/// Output and input devices: the default of each, its volume, the output's mute and the
/// microphone's. Everything follows changes made elsewhere (volume keys, System Settings).
final class DeviceController: ObservableObject {
    @Published private(set) var outputs: [AudioDevice] = []
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var defaultOutput: AudioDevice?
    @Published private(set) var defaultInput: AudioDevice?
    @Published private(set) var outputVolume: Double = 0
    @Published private(set) var outputMuted = false
    @Published private(set) var outputVolumeSettable = false
    @Published private(set) var inputVolume: Double = 0
    @Published private(set) var inputVolumeSettable = false
    @Published private(set) var micMuted = false
    @Published private(set) var micMuteAvailable = false

    private let live: Bool
    private var systemListeners: [HAL.Listener] = []
    private var deviceListeners: [HAL.Listener] = []
    private var dragging = false
    private var refreshWork: DispatchWorkItem?

    /// Microphones without a mute switch are muted by setting their gain to 0; this is the gain
    /// to give back (remembered across restarts).
    private var savedInputVolume: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: "savedInputVolume") as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "savedInputVolume") }
    }

    init(live: Bool = true) {
        self.live = live
    }

    /// Sample data for snapshots.
    init(mockOutput: AudioDevice, outputs: [AudioDevice], input: AudioDevice, inputs: [AudioDevice], volume: Double, micVolume: Double, micMuted: Bool) {
        live = false
        defaultOutput = mockOutput
        self.outputs = outputs
        defaultInput = input
        self.inputs = inputs
        outputVolume = volume
        outputVolumeSettable = true
        inputVolume = micVolume
        inputVolumeSettable = true
        self.micMuted = micMuted
        micMuteAvailable = true
    }

    func start() {
        guard live else { return }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            if let l = HAL.listen(HAL.system, HAL.address(selector), { [weak self] in self?.scheduleRefresh() }) {
                systemListeners.append(l)
            }
        }
        refresh()
    }

    private func scheduleRefresh() {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func refresh() {
        guard live else { return }
        let all = HAL.array(HAL.system, HAL.address(kAudioHardwarePropertyDevices), of: AudioObjectID.self)
        var outs: [AudioDevice] = []
        var ins: [AudioDevice] = []
        for id in all {
            guard let uid = HAL.uid(of: id), !uid.hasPrefix("local.levels."),
                  let name = HAL.string(id, HAL.address(kAudioObjectPropertyName)),
                  !name.hasPrefix("CADefaultDeviceAggregate") else { continue }
            let hidden: UInt32 = HAL.get(id, HAL.address(kAudioDevicePropertyIsHidden), default: 0)
            guard hidden == 0 else { continue }
            if HAL.streamCount(of: id, input: false) > 0 {
                outs.append(AudioDevice(id: id, uid: uid, name: name, symbol: Self.symbol(for: id, name: name, input: false)))
            }
            if HAL.streamCount(of: id, input: true) > 0 {
                ins.append(AudioDevice(id: id, uid: uid, name: name, symbol: Self.symbol(for: id, name: name, input: true)))
            }
        }
        let out = HAL.defaultDevice(input: false)
        let inp = HAL.defaultDevice(input: true)
        if outs != outputs { outputs = outs }
        if ins != inputs { inputs = ins }
        let newOut = outs.first { $0.id == out }
        let newIn = ins.first { $0.id == inp }
        if newOut != defaultOutput || newIn != defaultInput || deviceListeners.isEmpty {
            defaultOutput = newOut
            defaultInput = newIn
            listenToDefaults()
        }
        readLevels()
    }

    private func listenToDefaults() {
        deviceListeners = []
        let update: () -> Void = { [weak self] in self?.readLevels() }
        if let out = defaultOutput?.id {
            for a in [HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput),
                      HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput),
                      HAL.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)] {
                if let l = HAL.listen(out, a, update) { deviceListeners.append(l) }
            }
        }
        if let inp = defaultInput?.id {
            for a in [HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput),
                      HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)] {
                if let l = HAL.listen(inp, a, update) { deviceListeners.append(l) }
            }
        }
    }

    private static let outputVolumeAddress = HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private static let outputMuteAddress = HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
    private static let inputVolumeAddress = HAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeInput)
    private static let inputMuteAddress = HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeInput)

    private func readLevels() {
        if let out = defaultOutput?.id {
            let settable = HAL.isSettable(out, Self.outputVolumeAddress)
            if settable != outputVolumeSettable { outputVolumeSettable = settable }
            if !dragging {
                let v = Double(HAL.get(out, Self.outputVolumeAddress, default: Float32(settable ? 0 : 1)))
                if abs(v - outputVolume) > 0.001 { outputVolume = v }
            }
            let muted = HAL.get(out, Self.outputMuteAddress, default: UInt32(0)) != 0
            if muted != outputMuted { outputMuted = muted }
        }
        if let inp = defaultInput {
            let settable = HAL.isSettable(inp.id, Self.inputVolumeAddress)
            if settable != inputVolumeSettable { inputVolumeSettable = settable }
            let v = Double(HAL.get(inp.id, Self.inputVolumeAddress, default: Float32(1)))
            if !dragging, abs(v - inputVolume) > 0.001 { inputVolume = v }
            let hasMute = HAL.isSettable(inp.id, Self.inputMuteAddress)
            let available = hasMute || settable
            if available != micMuteAvailable { micMuteAvailable = available }
            let muted = hasMute ? HAL.get(inp.id, Self.inputMuteAddress, default: UInt32(0)) != 0
                                : (savedInputVolume[inp.uid] != nil && v < 0.001)
            if muted != micMuted { micMuted = muted }
        }
    }

    // MARK: Actions

    func setDragging(_ value: Bool) {
        dragging = value
        if !value { readLevels() }
    }

    func setOutputVolume(_ value: Double) {
        guard live, let out = defaultOutput?.id else { outputVolume = value; return }
        outputVolume = value
        HAL.set(out, Self.outputVolumeAddress, Float32(value))
        // Like the system slider: moving it unmutes, and 0 is silence.
        if outputMuted && value > 0 { HAL.set(out, Self.outputMuteAddress, UInt32(0)) }
    }

    func setInputVolume(_ value: Double) {
        guard live, let inp = defaultInput else { inputVolume = value; return }
        inputVolume = value
        if micMuted { toggleMicMute() }
        HAL.set(inp.id, Self.inputVolumeAddress, Float32(value))
    }

    func toggleMicMute() {
        guard live else { micMuted.toggle(); return }
        guard let inp = defaultInput else { return }
        if HAL.isSettable(inp.id, Self.inputMuteAddress) {
            HAL.set(inp.id, Self.inputMuteAddress, UInt32(micMuted ? 0 : 1))
        } else if HAL.isSettable(inp.id, Self.inputVolumeAddress) {
            var saved = savedInputVolume
            if micMuted {
                HAL.set(inp.id, Self.inputVolumeAddress, Float32(saved[inp.uid] ?? 0.75))
                saved[inp.uid] = nil
            } else {
                saved[inp.uid] = max(inputVolume, 0.05)
                HAL.set(inp.id, Self.inputVolumeAddress, Float32(0))
            }
            savedInputVolume = saved
        }
        readLevels()
    }

    func setDefault(_ device: AudioDevice, input: Bool) {
        guard live else { return }
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        HAL.set(HAL.system, HAL.address(selector), device.id)
        if !input {
            // System sounds follow the output, as when it is picked in Control Center.
            HAL.set(HAL.system, HAL.address(kAudioHardwarePropertyDefaultSystemOutputDevice), device.id)
        }
        refresh()
    }

    // MARK: Symbols

    /// Built-in speakers show a laptop on a MacBook (it has an internal battery), a desktop otherwise.
    private static let isLaptop: Bool = {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return list.contains { source in
            let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            return d?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }()

    static func symbol(for id: AudioObjectID, name: String, input: Bool) -> String {
        let transport: UInt32 = HAL.get(id, HAL.address(kAudioDevicePropertyTransportType), default: 0)
        let lower = name.lowercased()
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn:
            if input { return "mic" }
            let source: UInt32 = HAL.get(id, HAL.address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), default: 0)
            if source == 0x6864_706E { return "headphones" } // 'hdpn'
            return isLaptop ? "laptopcomputer" : "desktopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            if lower.contains("airpods max") { return "airpodsmax" }
            if lower.contains("airpods pro") { return "airpodspro" }
            if lower.contains("airpods") { return "airpods" }
            if lower.contains("beats") { return "beats.headphones" }
            return "headphones"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "tv"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "iphone"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return "square.stack.3d.up"
        default:
            if lower.contains("headphone") || lower.contains("headset") { return "headphones" }
            return input ? "mic" : "hifispeaker"
        }
    }
}
