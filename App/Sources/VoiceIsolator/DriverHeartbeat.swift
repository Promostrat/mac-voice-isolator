import AppKit
import CoreAudio
import Foundation

/// Keeps the virtual mic visible only while this app runs (Promostrat fork,
/// Caleb, 10 Dec 2026: "if the app's not open, nothing can be listening to it").
///
/// The driver publishes Voice Isolator Microphone only while it hears from the
/// app: a ping (custom property 'viHb' on the driver's plugin object) about once
/// a second. With no ping for 5 s, because the app quit, crashed or was killed,
/// the driver removes the device and other apps fall back to their next mic. A
/// clean quit also sends 'viBy', so the device goes 1.5 s later (not 5 s) unless
/// another running instance keeps pinging.
///
/// The pings run on their own queue, so a busy main thread never makes the mic
/// disappear. Problems are logged once per change, never every second.
final class DriverHeartbeat {
    static let shared = DriverHeartbeat()

    /// Bundle ID of the HAL driver (scripts/build-driver.sh).
    static let driverBundleID = "agency.prompt-digital.VoiceIsolator.Driver"
    static let pingSelector = AudioObjectPropertySelector(0x7669_4862) // 'viHb'
    static let goodbyeSelector = AudioObjectPropertySelector(0x7669_4279) // 'viBy'
    /// The driver drops the device after 5 s without a ping.
    static let pingInterval: TimeInterval = 1.0

    enum State: Equatable {
        case notStarted
        case pinging
        case driverNotInstalled
        case driverTooOld
        case pingFailed(OSStatus)
    }

    private let queue = DispatchQueue(label: "VoiceIsolator.DriverHeartbeat", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var pluginID = AudioObjectID(kAudioObjectUnknown)
    private var state = State.notStarted // only touched on `queue`
    private var terminateObserver: NSObjectProtocol?
    private var napActivity: NSObjectProtocol?

    /// Starts pinging (first ping right away), then waits up to `waitForDevice`
    /// seconds for the virtual mic to appear, so whoever looks for it next finds
    /// it. Call on the main thread before anything looks for the virtual mic.
    func start(waitForDevice: TimeInterval = 1.5) {
        guard timer == nil else { return }

        // App Nap throttles a napping app's timers and lowers its priority by
        // undocumented amounts (a strict timer's leeway isn't promised to survive
        // it), which could exceed the driver's 5 s timeout and make the mic flicker
        // away. So App Nap stays off while the app runs. Sleep and quitting stay
        // allowed.
        napActivity = ProcessInfo.processInfo.beginActivity(
            options: ProcessInfo.ActivityOptions.userInitiatedAllowingIdleSystemSleep
                .subtracting([.suddenTerminationDisabled, .automaticTerminationDisabled]),
            reason: "Keeps Voice Isolator Microphone visible while the app runs")
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.stop()
        }

        // Bounded, so a hung coreaudiod can't freeze the app's launch.
        let reachable = onQueue(waitingAtMost: 2.0) { [self] in
            ping()
            return state == .pinging
        } ?? false

        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval,
                   leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.ping() }
        timer = t
        t.resume()

        if reachable { waitForVirtualMic(timeout: waitForDevice) }
    }

    /// Stops pinging and tells the driver to remove the device now. Also runs
    /// on NSApplication.willTerminateNotification.
    func stop() {
        guard let t = timer else { return }
        timer = nil
        t.cancel()
        // Bounded, so a hung coreaudiod can't stop the app from quitting. If the
        // goodbye doesn't land, the driver's 5 s timeout removes the device anyway.
        _ = onQueue(waitingAtMost: 0.5) { [self] in
            if state == .pinging { _ = send(Self.goodbyeSelector) }
            state = .notStarted
        }
        if let napActivity { ProcessInfo.processInfo.endActivity(napActivity) }
        napActivity = nil
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
    }

    /// Runs `work` on `queue` and waits for it at most `seconds`; nil on timeout
    /// (the work still finishes later on the queue).
    private func onQueue<T>(waitingAtMost seconds: TimeInterval, _ work: @escaping () -> T) -> T? {
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: T?
        queue.async {
            let value = work()
            lock.lock(); result = value; lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return result
    }

    // MARK: - On `queue`

    private func ping() {
        dispatchPrecondition(condition: .onQueue(queue))
        // A cached plugin ID goes stale when coreaudiod restarts (driver
        // reinstall), so on any doubt look the plugin up afresh and try once more
        // before concluding anything about the driver.
        if pingOnce() == .pinging { return setState(.pinging) }
        pluginID = kAudioObjectUnknown
        setState(pingOnce())
    }

    /// One attempt with the cached (or a freshly found) plugin ID.
    private func pingOnce() -> State {
        if pluginID == kAudioObjectUnknown {
            pluginID = Self.findPlugin()
        }
        guard pluginID != kAudioObjectUnknown else { return .driverNotInstalled }
        var address = Self.address(Self.pingSelector)
        guard AudioObjectHasProperty(pluginID, &address) else {
            pluginID = kAudioObjectUnknown
            return .driverTooOld
        }
        let status = send(Self.pingSelector)
        guard status == noErr else {
            pluginID = kAudioObjectUnknown
            return .pingFailed(status)
        }
        return .pinging
    }

    private func send(_ selector: AudioObjectPropertySelector) -> OSStatus {
        var address = Self.address(selector)
        // The driver ignores the value; any property list will do.
        var value: CFPropertyList = kCFBooleanTrue
        return withUnsafePointer(to: &value) { ptr in
            AudioObjectSetPropertyData(pluginID, &address, 0, nil,
                                       UInt32(MemoryLayout<CFPropertyList>.size), ptr)
        }
    }

    private func setState(_ new: State) {
        guard new != state else { return }
        state = new
        switch new {
        case .pinging:
            Diag.note("heartbeat: driver reached; virtual mic shown while the app runs")
        case .driverNotInstalled:
            Diag.error("heartbeat: virtual mic driver not installed")
        case .driverTooOld:
            Diag.error("heartbeat: the installed driver is an older version without the hide-when-closed feature; reinstall it (scripts/install.sh). Until then the virtual mic stays visible after the app quits")
        case .pingFailed(let status):
            Diag.error("heartbeat: driver refused the ping (error \(status)); will keep trying")
        case .notStarted:
            break
        }
    }

    // MARK: - Lookups

    /// The driver's plugin object, or kAudioObjectUnknown if it isn't loaded.
    static func findPlugin() -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateBundleIDToPlugIn,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var bundleID = driverBundleID as CFString
        var plugin = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &bundleID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &plugin)
        }
        return status == noErr ? plugin : AudioObjectID(kAudioObjectUnknown)
    }

    /// Whether the virtual mic is currently published (cheap UID lookup).
    static func virtualMicPresent() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid = virtualDeviceUID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// After the first ping the driver adds the device on its own thread; give it
    /// a moment so the app's startup check doesn't report the driver missing.
    private func waitForVirtualMic(timeout: TimeInterval) {
        let start = Date()
        while !Self.virtualMicPresent() {
            if Date().timeIntervalSince(start) >= timeout {
                Diag.error("heartbeat: virtual mic did not appear within \(Int(timeout * 1000)) ms of the first ping")
                return
            }
            usleep(20_000)
        }
        let waited = Int(Date().timeIntervalSince(start) * 1000)
        if waited > 0 { Diag.note("heartbeat: virtual mic appeared \(waited) ms after the first ping") }
    }
}
