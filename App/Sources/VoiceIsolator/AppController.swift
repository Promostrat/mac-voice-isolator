import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import OSLog
import ServiceManagement
import SwiftUI

/// App state, settings and the glue between the UI and the audio pipeline.
@MainActor
final class AppController: ObservableObject {
    // Settings (persisted).
    @Published var isEnabled: Bool { didSet { save(); pushOptions() } }
    @Published var removeNoise: Bool { didSet { save(); pushOptions() } }
    @Published var onlyMyVoice: Bool { didSet { save(); pushOptions() } }
    @Published var chunkMs: Int { didSet { save(); pushOptions() } }
    @Published var outputGainDB: Double { didSet { save(); pushOptions() } }
    @Published var selectedInputUID: String { didSet { save(); restart() } }

    // Live state.
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var activeInputName = ""
    @Published private(set) var driverInstalled = false {
        didSet { if driverInstalled != oldValue { diagnostics.notice("driver found: \(self.driverInstalled, privacy: .public)") } }
    }
    @Published private(set) var micAllowed = true
    @Published private(set) var modelsFound = true
    @Published private(set) var errorText: String? {
        didSet { if errorText != oldValue { diagnostics.notice("status error: \(self.errorText ?? "none", privacy: .public)") } }
    }
    /// Problems while audio is flowing: the voice filter not filtering, processing
    /// falling behind, or the chosen mic missing. Recomputed live, so it clears
    /// itself once the problem goes away. (Promostrat fork.)
    @Published private(set) var warningText: String? {
        didSet { if warningText != oldValue { diagnostics.notice("status warning: \(self.warningText ?? "none", privacy: .public)") } }
    }
    private var micFallbackWarning: String?
    private var lastOverflows: UInt32 = 0
    private var behindTicks = 0
    private var logTicks = 0
    private var lastLoggedUnderruns: UInt32 = 0
    private var lastLoggedOverflows: UInt32 = 0
    /// Local diagnostics only (macOS unified log). Read with:
    /// log show --last 10m --predicate 'subsystem == "agency.prompt-digital.VoiceIsolator"'
    private let log = diagnostics
    /// Loaded models are dropped after this long unused (Caleb, 10 Dec 2026).
    static let modelIdleTimeout: TimeInterval = 60 * 60
    private var modelIdleWork: DispatchWorkItem?
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var outputLevel: Float = 0
    @Published private(set) var cpuLoad: Double = 0
    @Published private(set) var hasVoiceSample = false
    /// True while no call app is using the virtual mic: the real mic is closed.
    @Published private(set) var isIdle = false

    // Enrollment.
    @Published private(set) var isRecording = false
    @Published private(set) var recordProgress: Double = 0
    @Published var enrollMessage: String?

    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    static let enrollSeconds = 12.0

    private let pipeline = AudioPipeline()
    private let models = ModelFiles.inBundle()
    private var voiceSample: [Float]?
    private var watcher: AudioDeviceWatcher?
    private var meterTimer: Timer?
    private var restartWork: DispatchWorkItem?
    private var usageWatcher: VirtualMicUsageWatcher?
    private var usageWatcherDevice: AudioDeviceID = 0
    private var enrollmentWindowOpen = false
    private let defaults = UserDefaults.standard

    /// Separate tiny model for the menu bar icon, so the status item only
    /// redraws when the icon itself changes (not on every meter tick).
    let menuBar = MenuBarIconModel()

    var menuBarIcon: String {
        if !isEnabled { return "mic.slash" }
        if errorText != nil || warningText != nil || !driverInstalled { return "exclamationmark.triangle" }
        if isIdle { return "waveform.circle" }
        return onlyMyVoice && hasVoiceSample ? "person.wave.2.fill" : "waveform.circle.fill"
    }

    init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "isEnabled": true, "removeNoise": true, "onlyMyVoice": false,
            "chunkMs": 40, "outputGainDB": 0.0, "selectedInputUID": "",
        ])
        isEnabled = defaults.bool(forKey: "isEnabled")
        removeNoise = defaults.bool(forKey: "removeNoise")
        onlyMyVoice = defaults.bool(forKey: "onlyMyVoice")
        chunkMs = defaults.integer(forKey: "chunkMs")
        outputGainDB = defaults.double(forKey: "outputGainDB")
        selectedInputUID = defaults.string(forKey: "selectedInputUID") ?? ""

        modelsFound = models != nil
        voiceSample = VoiceSampleStore.load()
        hasVoiceSample = voiceSample != nil

        watcher = AudioDeviceWatcher { [weak self] in
            Task { @MainActor in self?.devicesChanged() }
        }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickMeters() }
        }

        ModelCache.recordBaselineThreads()
        preloadModels()
        scheduleModelIdleDrop()
        Task { await requestMicAccess() }
    }

    /// Loads the models now, so the first dictation doesn't wait ~1 s for them.
    /// Restarts the one-hour countdown to unloading the models.
    private func scheduleModelIdleDrop() {
        modelIdleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.pipeline.isRunning else { return }
                self.pipeline.modelCache.purge()
            }
        }
        modelIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.modelIdleTimeout, execute: work)
    }

    private func preloadModels() {
        pipeline.modelCache.preload(
            models: models,
            noise: isEnabled && removeNoise,
            voice: isEnabled && onlyMyVoice && hasVoiceSample)
    }

    // MARK: - Mic permission

    private func requestMicAccess() async {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micAllowed = true
        case .notDetermined:
            micAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            micAllowed = false
        }
        restart()
    }

    func openMicPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Pipeline

    private var currentOptions: ProcessingOptions {
        ProcessingOptions(
            enabled: isEnabled,
            removeNoise: removeNoise,
            onlyMyVoice: onlyMyVoice && hasVoiceSample,
            chunkMs: chunkMs,
            outputGainDB: Float(outputGainDB))
    }

    private func pushOptions() {
        pipeline.processor?.update(options: currentOptions)
        if !pipeline.isRunning { preloadModels() }
    }

    private func devicesChanged() {
        // Coalesce the bursts of notifications CoreAudio sends.
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.restartIfNeeded() }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func restartIfNeeded() {
        inputs = AudioDevices.inputs()
        let wanted = AudioDevices.resolveInput(uid: selectedInputUID)
        let virtualPresent = AudioDevices.virtualMic() != nil
        let inputChanged = pipeline.isRunning && wanted?.id != pipeline.inputDevice?.id
        if inputChanged || virtualPresent != driverInstalled || (!pipeline.isRunning && micNeeded()) {
            restart()
        }
    }

    func restart() {
        inputs = AudioDevices.inputs()
        guard let virtualMic = AudioDevices.virtualMic() else {
            pipeline.stop()
            driverInstalled = false
            errorText = PipelineError.noVirtualMic.localizedDescription
            log.error("not starting: virtual mic driver not found")
            return
        }
        driverInstalled = true
        watchUsage(of: virtualMic.id)

        guard micAllowed else {
            pipeline.stop()
            errorText = "Microphone access is off for Mac Voice Isolator."
            log.error("not starting: microphone permission is off")
            return
        }
        guard let input = AudioDevices.resolveInput(uid: selectedInputUID) else {
            pipeline.stop()
            errorText = PipelineError.noMicrophone.localizedDescription
            log.error("not starting: no microphone found")
            return
        }

        activeInputName = input.name
        if !selectedInputUID.isEmpty, input.uid != selectedInputUID {
            micFallbackWarning = "Your chosen microphone isn't connected. Using \(input.name) instead."
        } else {
            micFallbackWarning = nil
        }
        warningText = micFallbackWarning

        // Keep the real microphone closed until a call app listens to the
        // virtual mic (or the voice training window needs it).
        guard micNeeded(virtualMic: virtualMic.id) else {
            if pipeline.isRunning { scheduleModelIdleDrop() }
            pipeline.stop()
            isIdle = true
            errorText = models == nil ? "AI models are missing from the app bundle." : nil
            return
        }
        isIdle = false

        do {
            modelIdleWork?.cancel()
            try pipeline.start(input: input, output: virtualMic, models: models,
                               options: currentOptions, voiceSample: voiceSample)
            activeInputName = input.name
            errorText = models == nil ? "AI models are missing from the app bundle." : nil
            log.notice("audio started (mic in use by another app)")
        } catch {
            errorText = error.localizedDescription
            log.error("audio failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Whether the real mic should be open right now. Drivers from before this
    /// feature can't report listeners, so then the mic stays open as before.
    private func micNeeded(virtualMic: AudioDeviceID? = nil) -> Bool {
        if enrollmentWindowOpen { return true }
        guard let id = virtualMic ?? AudioDevices.virtualMic()?.id else { return false }
        guard let users = AudioDevices.virtualMicUsers(id) else { return true }
        return users > 0
    }

    private func watchUsage(of device: AudioDeviceID) {
        guard usageWatcherDevice != device else { return }
        usageWatcherDevice = device
        usageWatcher = VirtualMicUsageWatcher(device: device) { [weak self] in
            Task { @MainActor in self?.usageChanged() }
        }
    }

    private func usageChanged() {
        let needed = micNeeded()
        let users = AudioDevices.virtualMic().flatMap { AudioDevices.virtualMicUsers($0.id) }
        log.notice("virtual mic listeners: \(users.map(String.init) ?? "unknown", privacy: .public), running: \(self.pipeline.isRunning, privacy: .public)")
        if needed && !pipeline.isRunning {
            restart()
        } else if !needed && pipeline.isRunning && !isRecording {
            pipeline.stop()
            log.notice("audio stopped (no app using the virtual mic)")
            scheduleModelIdleDrop()
            isIdle = true
            inputLevel = 0
            outputLevel = 0
            cpuLoad = 0
        }
    }

    func enrollmentWindowOpened() {
        enrollmentWindowOpen = true
        usageChanged()
    }

    func enrollmentWindowClosed() {
        if isRecording { cancelEnrollment() }
        enrollmentWindowOpen = false
        usageChanged()
    }

    private func tickMeters() {
        let levels = pipeline.takeLevels()
        // Smooth falloff for the meters. Only publish real changes: every
        // assignment to a @Published value redraws the UI, and upstream's
        // unconditional writes kept the app at ~30% CPU while idle.
        setIfChanged(\.inputLevel, Self.meterFalloff(levels.input, inputLevel))
        setIfChanged(\.outputLevel, Self.meterFalloff(levels.output, outputLevel))
        defer { menuBar.update(menuBarIcon) }
        var warning = micFallbackWarning
        if let stats = pipeline.processor?.currentStats() {
            setIfChanged(\.cpuLoad, (stats.load * 100).rounded() / 100)
            // Input ring overflowing or load above real time means audio is being dropped.
            let overflows = pipeline.overflows
            let behind = stats.load > 1.0 || overflows != lastOverflows
            lastOverflows = overflows
            behindTicks = behind ? min(behindTicks + 1, 30) : max(behindTicks - 1, 0)
            logTicks += 1
            if logTicks >= 75 { // about every 5 s while audio runs
                logTicks = 0
                let u = pipeline.underruns, o = pipeline.overflows
                log.notice("load \(Int(stats.load * 100), privacy: .public)% dropouts +\(u &- self.lastLoggedUnderruns, privacy: .public) overflows +\(o &- self.lastLoggedOverflows, privacy: .public) chunk \(self.chunkMs, privacy: .public)ms voice \(stats.voiceFilterDown ? "DOWN" : "ok", privacy: .public)")
                lastLoggedUnderruns = u
                lastLoggedOverflows = o
            }
            if let modelError = stats.modelError {
                warning = modelError
            } else if stats.voiceFilterDown {
                warning = "\"Only my voice\" is on but not filtering yet. Other voices are NOT being removed."
            } else if behindTicks >= 8 {
                warning = "Processing can't keep up, so audio is dropping out. "
                    + "Try Latency: Lowest CPU in Settings, or close heavy apps."
            }
        } else {
            behindTicks = 0
            logTicks = 0
            lastLoggedUnderruns = 0
            lastLoggedOverflows = 0
        }
        if warning != warningText { warningText = warning }
    }

    private static func meterFalloff(_ peak: Float, _ current: Float) -> Float {
        let v = max(peak, current * 0.8)
        return v < 0.0005 ? 0 : v // below -66 dBFS the meter shows nothing anyway
    }

    private func setIfChanged<T: Equatable>(_ key: ReferenceWritableKeyPath<AppController, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    // MARK: - Voice enrollment

    func startEnrollment() {
        guard pipeline.isRunning, let processor = pipeline.processor else {
            enrollMessage = "Audio isn't running yet. Check the status in the menu."
            return
        }
        isRecording = true
        recordProgress = 0
        enrollMessage = nil
        processor.capture(seconds: Self.enrollSeconds) { [weak self] progress in
            Task { @MainActor in self?.recordProgress = progress }
        } completion: { [weak self] samples in
            Task { @MainActor in self?.finishEnrollment(samples) }
        }
    }

    func cancelEnrollment() {
        pipeline.processor?.cancelCapture()
        isRecording = false
        recordProgress = 0
    }

    private func finishEnrollment(_ samples: [Float]) {
        isRecording = false
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count)))
        guard rms > 0.005 else {
            enrollMessage = "That was too quiet. Move closer to the mic and try again."
            return
        }
        do {
            try VoiceSampleStore.save(samples)
            voiceSample = samples
            hasVoiceSample = true
            pipeline.processor?.update(voiceSample: samples)
            onlyMyVoice = true
            enrollMessage = "Done. \"Only my voice\" is now on."
        } catch {
            enrollMessage = "Couldn't save the voice sample: \(error.localizedDescription)"
        }
    }

    func deleteVoiceSample() {
        VoiceSampleStore.delete()
        voiceSample = nil
        hasVoiceSample = false
        onlyMyVoice = false
        pipeline.processor?.update(voiceSample: nil)
    }

    // MARK: - Settings

    private func save() {
        defaults.set(isEnabled, forKey: "isEnabled")
        defaults.set(removeNoise, forKey: "removeNoise")
        defaults.set(onlyMyVoice, forKey: "onlyMyVoice")
        defaults.set(chunkMs, forKey: "chunkMs")
        defaults.set(outputGainDB, forKey: "outputGainDB")
        defaults.set(selectedInputUID, forKey: "selectedInputUID")
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorText = "Couldn't change Launch at Login: \(error.localizedDescription)"
        }
    }
}

@MainActor
final class MenuBarIconModel: ObservableObject {
    @Published private(set) var name = "waveform.circle"
    func update(_ newName: String) {
        if newName != name { name = newName }
    }
}

/// The enrolled voice, kept locally as raw 48 kHz float samples.
enum VoiceSampleStore {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voice-sample-48k.f32")
    }

    static func load() -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count >= 4 * 48000 * 3 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func save(_ samples: [Float]) throws {
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try data.write(to: url, options: .atomic)
        // Owner-only: this is a recording of your voice.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: url)
    }
}
