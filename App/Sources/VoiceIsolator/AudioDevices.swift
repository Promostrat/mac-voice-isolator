import CoreAudio
import Foundation

/// UID of the virtual microphone published by the Voice Isolator driver.
let virtualDeviceUID = "VoiceIsolatorDevice_UID"

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int

    var isVirtualMic: Bool { uid == virtualDeviceUID }
}

enum AudioDevices {
    static func all() -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }

        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }

        return ids.compactMap { id in
            guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let name = stringProperty(id, kAudioObjectPropertyName) ?? uid
            return AudioDevice(
                id: id, uid: uid, name: name,
                inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput))
        }
    }

    /// Real microphones the app can listen to (never its own virtual device).
    static func inputs() -> [AudioDevice] {
        all().filter { $0.inputChannels > 0 && !$0.isVirtualMic }
    }

    static func virtualMic() -> AudioDevice? {
        all().first { $0.isVirtualMic }
    }

    static func defaultInputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return err == noErr && id != 0 ? id : nil
    }

    /// The mic to capture from. `uid` empty means "follow the system default".
    /// When the system default is our own virtual mic, falls back to another
    /// input so the app never records its own output.
    static func resolveInput(uid: String) -> AudioDevice? {
        let inputs = inputs()
        if !uid.isEmpty, let match = inputs.first(where: { $0.uid == uid }) {
            return match
        }
        if let def = defaultInputID(), let match = inputs.first(where: { $0.id == def }) {
            return match
        }
        // Prefer the built-in microphone, then anything else.
        return inputs.first(where: { $0.name.localizedCaseInsensitiveContains("MacBook") })
            ?? inputs.first
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Calls `onChange` on the main queue when devices are added or removed or the
/// default input changes.
final class AudioDeviceWatcher {
    private let onChange: () -> Void
    private var addresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
    ]
    private var block: AudioObjectPropertyListenerBlock?

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onChange()
        }
        self.block = block
        for i in addresses.indices {
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addresses[i], DispatchQueue.main, block)
        }
    }

    deinit {
        guard let block else { return }
        for i in addresses.indices {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addresses[i], DispatchQueue.main, block)
        }
    }
}

// MARK: - Who is using the virtual mic

/// Custom property published by the driver: how many apps (other than this
/// one) are running I/O on the virtual mic right now.
private var activeUsersAddress = AudioObjectPropertyAddress(
    mSelector: AudioObjectPropertySelector(0x7669_5573), // 'viUs'
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)

extension AudioDevices {
    /// Number of call apps listening to the virtual mic, or nil when the
    /// installed driver is too old to report it.
    static func virtualMicUsers(_ device: AudioDeviceID) -> Int? {
        var address = activeUsersAddress
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let value else { return nil }
        let number = value.takeRetainedValue() as? NSNumber
        let driverCount = number?.intValue ?? 0
        // Fork: the driver's count can go stale (a client that started I/O but was
        // never seen to stop left a phantom listener, which kept processing running
        // for hours). macOS 14+ can say which processes really read the device, so
        // trust that and log any disagreement. The driver's change notification
        // still tells us when to re-check.
        if #available(macOS 14.0, *), let real = processesReading(device) {
            if real != driverCount {
                Diag.note("virtual mic: driver reports \(driverCount) listener(s), macOS reports \(real); using macOS")
            }
            return real
        }
        return driverCount
    }

    /// Number of other processes currently reading `device`'s input, or nil if
    /// macOS can't say.
    @available(macOS 14.0, *)
    static func processesReading(_ device: AudioDeviceID) -> Int? {
        func objects(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope) -> [AudioObjectID]? {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr else { return nil }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            guard ids.isEmpty || AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return nil }
            return ids
        }
        func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32 {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
            return v
        }
        guard let processes = objects(AudioObjectID(kAudioObjectSystemObject),
                                      kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)
        else { return nil }
        let me = getpid()
        var count = 0
        for p in processes where u32(p, kAudioProcessPropertyIsRunningInput) != 0 {
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var size = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(p, &a, 0, nil, &size, &pid)
            if pid == me { continue }
            if objects(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)?.contains(device) == true {
                count += 1
            }
        }
        return count
    }
}

/// Calls `onChange` on the main queue when the number of apps listening to the
/// virtual mic changes.
final class VirtualMicUsageWatcher {
    private let device: AudioDeviceID
    private var address = activeUsersAddress
    private var block: AudioObjectPropertyListenerBlock?

    init(device: AudioDeviceID, onChange: @escaping () -> Void) {
        self.device = device
        // Re-check shortly after each change too: macOS may update its list of
        // reading processes a moment after the driver announces a change.
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { onChange() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { onChange() }
        }
        self.block = block
        AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block)
    }

    deinit {
        if let block {
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
        }
    }
}
