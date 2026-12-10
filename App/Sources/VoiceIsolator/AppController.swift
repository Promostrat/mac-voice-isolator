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
    /// How "Only my voice" works (Promostrat fork, 10 Dec 2026). Default: the voice filter,
    /// until the replay report shows a gate does better on his real audio.
    @Published var isolationMode: IsolationMode { didSet { save(); pushOptions() } }
    @Published var chunkMs: Int { didSet { save(); pushOptions() } }
    @Published var outputGainDB: Double { didSet { save(); pushOptions() } }
    @Published var selectedInputUID: String { didSet { save(); restart() } }

    // Live state.
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var activeInputName = ""
    @Published private(set) var driverInstalled = false {
        didSet { if driverInstalled != oldValue { Diag.note("driver found: \(driverInstalled)") } }
    }
    @Published private(set) var micAllowed = true
    @Published private(set) var modelsFound = true
    @Published private(set) var errorText: String? {
        didSet {
            if errorText != oldValue { Diag.note("status error: \(errorText ?? "none")") }
            menuBar.update(menuBarIcon)
        }
    }
    /// Problems that mean "Only my voice" isn't protecting you right now: the voice
    /// filter not filtering, processing falling behind, or no voice training for
    /// the mic in use. Recomputed live, so it clears itself. (Promostrat fork.)
    @Published private(set) var warningText: String? {
        didSet { if warningText != oldValue { Diag.note("status warning: \(warningText ?? "none")") } }
    }
    private var peakHoldUntil = Date.distantPast
    private var clipUntil = Date.distantPast
    /// This session's highest mic peak and how many meter ticks clipped (session summary).
    private var sessionMaxPeak: Float = 0
    private var sessionClipTicks = 0
    private var readoutTicks = 0
    /// Serial queue for reading trainings from disk for their checks (off the main thread).
    private let voiceCheckQueue = DispatchQueue(label: "VoiceIsolator.VoiceCheck", qos: .utility)
    private var lastOverflows: UInt32 = 0
    private var behindTicks = 0
    private var logTicks = 0
    private var lastLoggedUnderruns: UInt32 = 0
    private var lastLoggedOverflows: UInt32 = 0
    /// Loaded models are dropped after this long unused (Caleb, 10 Dec 2026).
    static let modelIdleTimeout: TimeInterval = 60 * 60
    private var modelIdleWork: DispatchWorkItem?
    @Published private(set) var inputLevel: Float = 0
    /// Highest recent mic peak: holds `peakHoldSeconds`, then falls (meter marker).
    @Published private(set) var inputPeakHold: Float = 0
    /// The mic's true sample peak reached `clipLevel` within the last `clipShowSeconds`.
    @Published private(set) var inputClipped = false
    /// Gate modes, while audio runs: the live "sounds like you" line; nil otherwise.
    @Published private(set) var voiceMatchReadout: String?
    @Published private(set) var outputLevel: Float = 0
    @Published private(set) var cpuLoad: Double = 0
    /// Voice training per microphone (Caleb, 10 Dec 2026): a collar mic and the
    /// built-in mic make the same voice sound different, so each gets its own.
    @Published private(set) var voiceSamples: [String: VoiceSampleInfo] = [:]
    @Published private(set) var activeInputUID = ""
    /// How well each mic's training recognises him (keyed by mic UID, in memory only).
    @Published private(set) var voiceChecks: [String: VoiceCheck] = [:]
    /// Fingerprint of each mic's stored training, so a check that finishes after the
    /// training was deleted or replaced changes nothing.
    private var trainingKeys: [String: String] = [:]
    /// Trained on the mic in use right now.
    var hasVoiceSample: Bool { voiceSamples[activeInputUID] != nil }
    var hasAnyVoiceSample: Bool { !voiceSamples.isEmpty }
    private var startupChecked = false
    /// True while no call app is using the virtual mic: the real mic is closed.
    @Published private(set) var isIdle = false

    // Enrollment.
    @Published private(set) var isRecording = false
    @Published private(set) var recordProgress: Double = 0
    @Published var enrollMessage: String?

    // Replay report (Promostrat fork, Caleb 10 Dec 2026). Changes only when a
    // session ends or a report runs, so an idle app never redraws for these.
    /// Whole seconds of raw dictation audio collected (0...120).
    @Published private(set) var replayCollectedSeconds = 0
    /// The mic the collected audio came from.
    @Published private(set) var replayMicName = ""
    @Published private(set) var replayRunning = false
    @Published private(set) var replayProgress: Double = 0
    @Published private(set) var replayLabel = ""
    /// Result of the last run (saved, cancelled or what went wrong).
    @Published private(set) var replayMessage: String?
    /// Optional replay models that aren't installed, in plain words.
    @Published private(set) var replayMissingModels: [String] = []
    var replayReady: Bool { replayCollectedSeconds >= RawCaptureStore.seconds && !replayRunning }
    private var replayCancel: ReplayCancelFlag?
    private let rawStore = RawCaptureStore.shared
    private var terminateObserver: NSObjectProtocol?

    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    /// 30 s (was 12): more windows for his voice reference and its quality check
    /// (Caleb, 10 Dec 2026).
    static let enrollSeconds = 30.0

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

    /// The usual icon, drawn red when something needs attention (Caleb: a red
    /// version of the regular icon, so it's clear which app it is).
    /// Always the same icon (Caleb, 10 Dec 2026: icon changes "kill me"), drawn
    /// red when something needs attention.
    var menuBarIcon: MenuBarIconState {
        let alert = isEnabled && startupChecked && (errorText != nil || warningText != nil || !driverInstalled)
        return MenuBarIconState(name: "waveform.circle", alert: alert)
    }

    init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "isEnabled": true, "removeNoise": true, "onlyMyVoice": false,
            "chunkMs": 40, "outputGainDB": 0.0, "selectedInputUID": "",
            "isolationMode": IsolationMode.speakerGate.rawValue, // default since 10 Dec 2026: best on the synthetic replay
        ])
        isEnabled = defaults.bool(forKey: "isEnabled")
        removeNoise = defaults.bool(forKey: "removeNoise")
        onlyMyVoice = defaults.bool(forKey: "onlyMyVoice")
        isolationMode = IsolationMode(rawValue: defaults.string(forKey: "isolationMode") ?? "") ?? .speakerGate
        chunkMs = defaults.integer(forKey: "chunkMs")
        outputGainDB = defaults.double(forKey: "outputGainDB")
        selectedInputUID = defaults.string(forKey: "selectedInputUID") ?? ""

        modelsFound = models != nil
        VoiceSampleStore.migrateLegacy(toMic: selectedInputUID.isEmpty
            ? AudioDevices.resolveInput(uid: "") : AudioDevices.inputs().first { $0.uid == selectedInputUID })
        voiceSamples = VoiceSampleStore.all()
        Diag.note("app \(Self.appVersion) launched; voice trained on: \(voiceSamples.values.map(\.micName).sorted().joined(separator: ", ").ifEmpty("no mics"))")
        checkVoiceTrainings()

        applyRawCaptureInfo(rawStore.info())
        // Keep the current session's audio when the app quits mid-dictation.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveRawAudioBeforeQuit() }
        }

        watcher = AudioDeviceWatcher { [weak self] in
            Task { @MainActor in self?.devicesChanged() }
        }
        // The meter timer runs only while audio runs (startMeters/stopMeters): App Nap is off
        // app-wide for the driver heartbeat, so an always-on 15 Hz timer would wake the
        // idle app forever. Status and the icon update from events (refreshStatus).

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

    /// Preloads only what the chosen setup needs (and, for the gates, his voice on this mic).
    private func preloadModels() {
        let isolating = isEnabled && onlyMyVoice && hasAnyVoiceSample
        pipeline.modelCache.preload(
            models: models,
            noise: isEnabled && removeNoise,
            voice: isolating && isolationMode.usesVoiceFilter,
            gate: isolating && isolationMode.gateKind != nil,
            speaker: isolationMode.gateKind == .speaker,
            voiceSample: voiceSample)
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
            onlyMyVoice: onlyMyVoice && voiceSample != nil,
            isolation: isolationMode,
            chunkMs: chunkMs,
            outputGainDB: Float(outputGainDB))
    }

    private func pushOptions() {
        pipeline.processor?.update(options: currentOptions)
        if !pipeline.isRunning { preloadModels() }
        refreshStatus()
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
        defer {
            startupChecked = true
            refreshStatus()
        }
        inputs = AudioDevices.inputs()
        guard let virtualMic = AudioDevices.virtualMic() else {
            stopAudio(reason: "virtual mic driver missing")
            // When the virtual mic comes back it may have the same ID: drop the old
            // watcher so watchUsage registers afresh.
            usageWatcher = nil
            usageWatcherDevice = 0
            driverInstalled = false
            errorText = PipelineError.noVirtualMic.localizedDescription
            Diag.error("not starting: virtual mic driver not found")
            return
        }
        driverInstalled = true
        watchUsage(of: virtualMic.id)

        guard micAllowed else {
            stopAudio(reason: "microphone permission off")
            errorText = "Microphone access is off for Mac Voice Isolator."
            Diag.error("not starting: microphone permission is off")
            return
        }
        guard let input = AudioDevices.resolveInput(uid: selectedInputUID) else {
            stopAudio(reason: "no microphone")
            errorText = PipelineError.noMicrophone.localizedDescription
            Diag.error("not starting: no microphone found")
            return
        }

        // Falling back to another mic is fine (Caleb, 10 Dec 2026); it only
        // matters if your voice isn't trained on that mic (see tickMeters).
        if input.uid != activeInputUID {
            let fallback = !selectedInputUID.isEmpty && input.uid != selectedInputUID
            Diag.note("mic: \(input.name)\(fallback ? " (chosen mic not connected)" : ""); voice trained on it: \(voiceSamples[input.uid] != nil ? "yes" : "no")")
        }
        activeInputName = input.name
        activeInputUID = input.uid
        voiceSample = voiceSamples[input.uid] != nil ? VoiceSampleStore.load(micUID: input.uid) : nil

        // Keep the real microphone closed until a call app listens to the
        // virtual mic (or the voice training window needs it).
        guard micNeeded(virtualMic: virtualMic.id) else {
            stopAudio(reason: "no app using the virtual mic")
            isIdle = true
            errorText = models == nil ? "AI models are missing from the app bundle." : nil
            // Now the mic is known, the gates can prepare his voice for it.
            preloadModels()
            return
        }
        isIdle = false

        do {
            stopAudio(reason: "restarting")
            modelIdleWork?.cancel()
            try pipeline.start(input: input, output: virtualMic, models: models,
                               options: currentOptions, voiceSample: voiceSample)
            startMeters()
            errorText = models == nil ? "AI models are missing from the app bundle." : nil
            Diag.note("audio started on \(input.name): only my voice \(currentOptions.onlyMyVoice ? isolationMode.title : "off"), noise filter \(removeNoise ? "on" : "off"), \(chunkMs) ms, gain \(Int(outputGainDB)) dB")
        } catch {
            errorText = error.localizedDescription
            Diag.error("audio failed to start: \(error.localizedDescription)")
        }
    }

    /// Stops audio, logging a one-line summary of the session that just ended.
    private func stopAudio(reason: String) {
        guard pipeline.isRunning else { return }
        if let s = pipeline.processor?.currentStats() {
            let seconds = Double(s.chunks * chunkMs) / 1000
            let avg = s.chunks > 0 ? Int(s.loadSum / Double(s.chunks) * 100) : 0
            let isolating = currentOptions.onlyMyVoice
            let mode = isolating ? isolationMode.title + (s.voiceFilterDown ? " DOWN" : "") : "off"
            let gate = isolating ? s.gateOpenFraction.map { ", gate open \(Int(($0 * 100).rounded()))%" } ?? "" : ""
            let peak = sessionMaxPeak > 0 ? String(format: "%.1f dBFS", 20 * log10(sessionMaxPeak)) : "silent"
            let clip = sessionClipTicks > 0 ? "yes (\(String(format: "%.1f", Double(sessionClipTicks) / MicMeter.ticksPerSecond)) s)" : "no"
            Diag.note("session ended (\(reason)): \(String(format: "%.1f", seconds)) s on \(activeInputName), first audio after \(s.firstAudioMs.map { "\($0) ms" } ?? "never"), load avg \(avg)% worst \(Int(s.maxChunkLoad * 100))%, slow chunks \(s.slowChunks), dropouts \(pipeline.underruns), overflows \(pipeline.overflows), only my voice \(mode)\(gate), mic peak \(peak), clipped \(clip)")
        }
        sessionMaxPeak = 0
        sessionClipTicks = 0
        let processor = pipeline.processor
        let mic = pipeline.inputDevice
        pipeline.stop()
        if let processor, let mic {
            collectRawAudio(processor.takeRawAudio(), mic: mic)
        }
        stopMeters()
        scheduleModelIdleDrop()
        refreshStatus()
    }

    /// The 15 Hz meter timer, only while audio runs.
    private func startMeters() {
        guard meterTimer == nil else { return }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / MicMeter.ticksPerSecond, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickMeters() }
        }
    }

    /// Stops the timer and sets the meters to rest, so nothing redraws while idle.
    private func stopMeters() {
        meterTimer?.invalidate()
        meterTimer = nil
        setIfChanged(\.inputLevel, 0)
        setIfChanged(\.outputLevel, 0)
        setIfChanged(\.inputPeakHold, 0)
        setIfChanged(\.inputClipped, false)
        setIfChanged(\.voiceMatchReadout, nil)
        setIfChanged(\.cpuLoad, 0)
        peakHoldUntil = .distantPast
        clipUntil = .distantPast
        readoutTicks = 0
        behindTicks = 0
        logTicks = 0
        lastLoggedUnderruns = 0
        lastLoggedOverflows = 0
    }

    // MARK: - Replay report: collecting audio

    /// Merges a finished session's raw audio into the on-disk store, off the main thread.
    private func collectRawAudio(_ samples: [Float], mic: AudioDevice) {
        guard !samples.isEmpty else { return }
        let store = rawStore
        store.queue.async { [weak self] in
            let info = store.merge(samples, micUID: mic.uid, micName: mic.name)
            Task { @MainActor in self?.applyRawCaptureInfo(info) }
        }
    }

    /// Publishes the collected amount, only when the shown values change.
    private func applyRawCaptureInfo(_ info: RawCaptureInfo?) {
        let seconds = min(RawCaptureStore.seconds, Int((info?.seconds ?? 0) + 0.001))
        setIfChanged(\.replayCollectedSeconds, seconds)
        setIfChanged(\.replayMicName, seconds > 0 ? (info?.micName ?? "") : "")
    }

    /// On quit, end the session so its audio is merged, and wait for the write.
    private func saveRawAudioBeforeQuit() {
        stopAudio(reason: "app quitting")
        rawStore.queue.sync {}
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
        Diag.note("apps listening to the virtual mic: \(users.map(String.init) ?? "unknown")")
        if needed && !pipeline.isRunning {
            restart()
        } else if !needed && pipeline.isRunning && !isRecording {
            stopAudio(reason: "no app using the virtual mic")
            isIdle = true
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
        updatePeakAndClip(levels.input, now: Date())
        let stats = pipeline.processor?.currentStats()
        readoutTicks += 1
        if readoutTicks >= MicMeter.readoutEveryTicks || stats == nil {
            readoutTicks = 0
            setIfChanged(\.voiceMatchReadout, stats?.voiceMatch.map(MicMeter.readout))
        }
        if let stats {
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
                // Only log 5-second lines when something went wrong; the session
                // summary covers the rest and keeps the log readable.
                if u != lastLoggedUnderruns || o != lastLoggedOverflows || stats.load > 0.9 {
                    Diag.note("last 5 s: load \(Int(stats.load * 100))%, dropouts +\(u &- lastLoggedUnderruns), overflows +\(o &- lastLoggedOverflows)")
                }
                lastLoggedUnderruns = u
                lastLoggedOverflows = o
            }
        }
        refreshStatus(stats)
    }

    /// Recomputes the warning line and the menu bar icon. Called every meter tick while audio
    /// runs, and on every event that can change them while idle (settings, training, mic and
    /// driver changes, start and stop), since there is no timer then.
    private func refreshStatus(_ known: Processor.Stats?? = nil) {
        let stats = known ?? pipeline.processor?.currentStats()
        var warning: String?
        if isEnabled, onlyMyVoice, !activeInputUID.isEmpty, !hasVoiceSample {
            warning = "\"Only my voice\" is on, but your voice isn't trained on \(activeInputName). "
                + "Other voices are NOT being removed. Use Train my voice."
        } else if isEnabled, onlyMyVoice, let models, isolationMode.gateKind != nil, !models.hasGateModels {
            // Shown even while idle: the install is missing the gate models.
            warning = "The \(isolationMode.title.lowercased()) needs speech models that are missing from the app, "
                + "so other voices are NOT being removed. Reinstall the app, or pick Voice filter."
        }
        if let stats {
            if let modelError = stats.modelError {
                warning = modelError
            } else if stats.voiceFilterDown && hasVoiceSample {
                warning = "\"Only my voice\" is on but not filtering yet. Other voices are NOT being removed."
            } else if behindTicks >= 8 {
                warning = "Processing can't keep up, so audio is dropping out. "
                    + "Try Latency: Lowest CPU in Settings, or close heavy apps."
            }
        }
        if warning != warningText { warningText = warning }
        menuBar.update(menuBarIcon)
    }

    /// Peak-hold marker and the "Clipped" flag, from this tick's true sample peak. Values
    /// only change (and so only publish) while audio runs or while they fall back to 0.
    private func updatePeakAndClip(_ peak: Float, now: Date) {
        if pipeline.isRunning {
            sessionMaxPeak = max(sessionMaxPeak, peak)
            if peak >= MicMeter.clipLevel { sessionClipTicks += 1 }
        }
        if peak >= MicMeter.clipLevel { clipUntil = now.addingTimeInterval(MicMeter.clipShowSeconds) }
        setIfChanged(\.inputClipped, now < clipUntil)
        setIfChanged(\.inputPeakHold, MicMeter.peakHold(peak: peak, held: inputPeakHold, now: now, holdUntil: &peakHoldUntil))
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
        guard let mic = pipeline.inputDevice else {
            enrollMessage = "The microphone went away while recording. Try again."
            return
        }
        recordProgress = 0
        let rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count)))
        let peak = samples.reduce(0) { max($0, abs($1)) }
        Diag.note(String(format: "voice training on %@: level %.1f dBFS, peak %.1f dBFS", mic.name,
                         20 * log10(max(rms, 1e-9)), 20 * log10(max(peak, 1e-9))))
        guard rms > 0.005 else {
            enrollMessage = "That was too quiet. Move closer to the mic and try again."
            Diag.note("voice training rejected: too quiet")
            return
        }
        do {
            try VoiceSampleStore.save(samples, mic: mic)
        } catch {
            enrollMessage = "Couldn't save the voice sample: \(error.localizedDescription)"
            Diag.error("voice sample save failed: \(error.localizedDescription)")
            return
        }
        voiceSamples = VoiceSampleStore.all()
        let key = VoiceProfile.key(for: samples)
        trainingKeys[mic.uid] = key
        enrollMessage = "Saved your voice for \(mic.name)."
        refreshStatus()
        // Check the new training before the gates use it: building his voice profile takes
        // a few seconds, which must not stall the processing thread. The sample goes to the
        // processor once the check is done (passed or failed, said out loud).
        let onlyMyVoiceBefore = onlyMyVoice
        checkVoiceTraining(micUID: mic.uid, micName: mic.name, sample: samples) { [weak self] check in
            guard let self else { return }
            // Deleted or retrained meanwhile: this training is gone, apply nothing.
            guard self.trainingKeys[mic.uid] == key else { return }
            if self.activeInputUID == mic.uid {
                self.voiceSample = samples
                self.pipeline.processor?.update(voiceSample: samples)
            }
            // Turn "Only my voice" on only for a training that passed its check, and only if
            // he didn't switch it himself while it was being checked.
            let turnOn: Bool
            if case .ready = check { turnOn = self.onlyMyVoice == onlyMyVoiceBefore && !self.onlyMyVoice } else { turnOn = false }
            if turnOn { self.onlyMyVoice = true } else { self.pushOptions() }
            switch check {
            case .ready:
                self.enrollMessage = self.onlyMyVoice
                    ? "Done. \"Only my voice\" is now on for \(mic.name)."
                    : "Done. Your voice training for \(mic.name) is ready."
            case .failed:
                self.enrollMessage = "Saved, but it couldn't be checked, so \"Only my voice\" wasn't turned on (see below)."
            case .checking:
                break
            }
        }
    }

    // MARK: - Voice training checks

    /// Checks every trained mic that hasn't been checked in this run: cached profiles load
    /// at once; a training without one (e.g. from before this check existed) is checked
    /// once in the background and cached.
    private func checkVoiceTrainings() {
        for (uid, info) in voiceSamples where voiceChecks[uid] == nil {
            voiceChecks[uid] = .checking
            voiceCheckQueue.async { [weak self] in
                guard let sample = VoiceSampleStore.load(micUID: uid) else {
                    Diag.note("voice training check on \(info.micName) FAILED: the recording couldn't be read")
                    Task { @MainActor in self?.setVoiceCheck(uid, key: nil, .failed("the training recording couldn't be read. Record again.")) }
                    return
                }
                let key = VoiceProfile.key(for: sample)
                Task { @MainActor in
                    guard let self, self.voiceSamples[uid] != nil, self.trainingKeys[uid] == nil else { return }
                    self.trainingKeys[uid] = key
                    self.checkVoiceTraining(micUID: uid, micName: info.micName, sample: sample, then: nil)
                }
            }
        }
    }

    /// Builds (or loads) the voice profile for one training in the background (the store's
    /// build queue, with its own models), then publishes the result and logs it. If the
    /// training was deleted or replaced meanwhile, the result is dropped and any profile
    /// written for it is removed.
    private func checkVoiceTraining(micUID: String, micName: String, sample: [Float], then: ((VoiceCheck) -> Void)?) {
        voiceChecks[micUID] = .checking
        let key = VoiceProfile.key(for: sample)
        let started = Date()
        VoiceProfileStore.ensure(sample: sample, speakerModel: models?.speaker, vadModel: models?.vad) { [weak self] result in
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            Task { @MainActor in
                guard let self else { return }
                guard self.trainingKeys[micUID] == key else {
                    VoiceProfileStore.forget(sample) // finished after a delete: leave nothing behind
                    return
                }
                let check: VoiceCheck
                switch result {
                case let .success(p):
                    check = .ready(p)
                    Diag.note("voice training check on \(micName) (\(ms) ms): \(p.logLine)")
                case let .failure(f):
                    check = .failed(f.message)
                    Diag.note("voice training check on \(micName) FAILED (\(ms) ms): \(f.message)")
                }
                self.setVoiceCheck(micUID, key: key, check)
                then?(check)
            }
        }
    }

    /// Only for the training still stored for that mic.
    private func setVoiceCheck(_ uid: String, key: String?, _ check: VoiceCheck) {
        voiceChecks[uid] = voiceSamples[uid] != nil && (key == nil || trainingKeys[uid] == key) ? check : nil
    }

    /// Deletes the training for the mic in use (other mics keep theirs).
    func deleteVoiceSample() {
        VoiceSampleStore.delete(micUID: activeInputUID)
        Diag.note("voice training deleted for \(activeInputName)")
        voiceSamples = VoiceSampleStore.all()
        voiceChecks[activeInputUID] = nil
        trainingKeys[activeInputUID] = nil
        voiceSample = nil
        if voiceSamples.isEmpty { onlyMyVoice = false }
        pipeline.processor?.update(voiceSample: nil)
        pushOptions()
    }

    // MARK: - Replay report: running it

    /// Which optional replay models are missing (checked when Settings opens).
    func refreshReplayModelStatus() {
        let status = ReplayEngine.modelStatus()
        var missing: [String] = []
        if !status.transcription { missing.append("word counting (Parakeet)") }
        if !status.speechDetector { missing.append("speech detection (Silero VAD)") }
        if !status.speakerMatch { missing.append("speaker recognition") }
        setIfChanged(\.replayMissingModels, missing)
    }

    /// Replays the collected 2 minutes and saves report.md and raw-audio.wav
    /// into `folder` (created here). Heavy work runs off the main thread; the
    /// collected audio is cleared only after both files are written.
    func startReplayReport(folder: URL) {
        guard replayReady else { return }
        guard let models else {
            replayMessage = "The app's AI models are missing, so a replay report can't run."
            Diag.error("replay report not started: app models missing")
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            replayMessage = "Couldn't create the report folder."
            Diag.error("replay report not started: couldn't create the folder (error \((error as NSError).code))")
            return
        }
        let cancel = ReplayCancelFlag()
        replayCancel = cancel
        replayRunning = true
        replayProgress = 0
        replayLabel = "Reading the collected audio..."
        replayMessage = nil
        let started = Date()
        let settings = ReplaySettings(chunkMs: chunkMs, removeNoise: removeNoise,
                                      onlyMyVoice: onlyMyVoice, isolation: isolationMode,
                                      outputGainDB: Float(outputGainDB))
        Diag.note("replay report started")

        // Progress from the engine, forwarded to the UI only when it visibly changes.
        let relay = ReplayProgressRelay { [weak self] fraction, label in
            Task { @MainActor in
                guard let self, self.replayRunning else { return }
                self.setIfChanged(\.replayProgress, fraction)
                self.setIfChanged(\.replayLabel, label)
            }
        }
        // Back on the main thread once the engine is done (or the audio can't be read).
        let finish: @Sendable (ReplayOutcome, [Int16], RawCaptureInfo?) -> Void = { [weak self] outcome, raw, snapshot in
            Task { @MainActor in self?.finishReplay(outcome, folder: folder, started: started, raw: raw, snapshot: snapshot) }
        }
        let store = rawStore
        store.queue.async {
            guard let stored = store.load() else {
                finish(.failed("The collected audio couldn't be read. It has been cleared; dictate for 2 more minutes and try again."), [], nil)
                return
            }
            let voice = VoiceSampleStore.load(micUID: stored.info.micUID)
            DispatchQueue.global(qos: .utility).async {
                let input = ReplayInput(raw48k: stored.samples.map(RawCaptureStore.float),
                                        micName: stored.info.micName, voiceSample48k: voice,
                                        current: settings, models: models)
                let markdown = ReplayEngine.run(input, progress: relay.send, isCancelled: { cancel.isSet })
                finish(markdown.map { .finished($0) } ?? .cancelled, stored.samples, stored.info)
            }
        }
    }

    func cancelReplayReport() {
        guard replayRunning else { return }
        replayCancel?.set()
        replayLabel = "Cancelling..."
    }

    private enum ReplayOutcome: Sendable {
        case finished(String)
        case cancelled
        case failed(String)
    }

    private func finishReplay(_ outcome: ReplayOutcome, folder: URL, started: Date, raw: [Int16], snapshot: RawCaptureInfo?) {
        func end(_ message: String) {
            replayRunning = false
            replayCancel = nil
            replayProgress = 0
            replayLabel = ""
            replayMessage = message
        }
        switch outcome {
        case .cancelled:
            Diag.note("replay report cancelled")
            removeIfEmpty(folder)
            end("Cancelled. The collected audio is kept.")
        case let .failed(message):
            Diag.error("replay report failed: collected audio unreadable")
            removeIfEmpty(folder)
            applyRawCaptureInfo(rawStore.info())
            end(message)
        case let .finished(markdown):
            replayLabel = "Saving the report..."
            let report = markdown + "\n\n---\n\n" + diagnosticsReport(fullLog: true)
            let store = rawStore
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var failure: Int?
                var left: RawCaptureInfo?
                do {
                    try report.write(to: folder.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
                    try RawCaptureStore.wavData(raw).write(to: folder.appendingPathComponent("raw-audio.wav"), options: .atomic)
                } catch {
                    failure = (error as NSError).code
                }
                if failure == nil {
                    // Once the report is safely saved, remove only the audio it used: dictation
                    // merged while it ran stays collected.
                    store.queue.sync { left = snapshot.flatMap { store.removeReported($0) } }
                }
                Task { @MainActor in
                    guard let self else { return }
                    if let failure {
                        Diag.error("replay report failed: couldn't write the files (error \(failure))")
                        end("Couldn't save the report files. The collected audio is kept; try another folder.")
                    } else {
                        let kept = Int(left?.seconds ?? 0)
                        Diag.note("replay report finished in \(Int(Date().timeIntervalSince(started))) s; reported audio cleared\(kept > 0 ? ", \(kept) s recorded since kept" : "")")
                        self.applyRawCaptureInfo(left)
                        end("Saved report.md and raw-audio.wav to the folder you chose."
                            + (kept > 0 ? " Dictation recorded while it ran is kept (\(ReplayReportSection.minutesSeconds(kept)))." : ""))
                    }
                }
            }
        }
    }

    /// Removes a report folder this run created if nothing was written to it.
    private func removeIfEmpty(_ folder: URL) {
        if let items = try? FileManager.default.contentsOfDirectory(atPath: folder.path), items.isEmpty {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: - Diagnostics report

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// Markdown report: setup and status, then the log (last 400 lines, or all).
    func diagnosticsReport(fullLog: Bool) -> String {
        func sysctl(_ name: String) -> String {
            var size = 0
            sysctlbyname(name, nil, &size, nil, 0)
            var buf = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname(name, &buf, &size, nil, 0)
            return String(cString: buf)
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        let trained = voiceSamples.values.sorted { $0.micName < $1.micName }
            .map { "  - \($0.micName): trained \(df.string(from: $0.trainedAt))" }
        let stats = pipeline.processor?.currentStats()
        var lines = [
            "# Mac Voice Isolator diagnostics",
            "",
            "Generated \(df.string(from: Date())). Local only: no audio, no device serial numbers.",
            "",
            "## Setup",
            "- App \(Self.appVersion), macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion), \(sysctl("hw.model")), \(sysctl("machdep.cpu.brand_string"))",
            "- Processing: \(isEnabled ? "on" : "off"); Only my voice: \(onlyMyVoice ? "on (\(isolationMode.title))" : "off"); Remove background noise: \(removeNoise ? "on" : "off")",
            "- Latency \(chunkMs) ms, output gain \(Int(outputGainDB)) dB, voice model threads \(ModelCache.voiceThreads), launch at login \(launchAtLogin ? "on" : "off")",
            "- Chosen mic: \(selectedInputUID.isEmpty ? "System default" : (inputs.first { $0.uid == selectedInputUID }?.name ?? "not connected"))",
            "- Mics available: \(inputs.map(\.name).joined(separator: ", "))",
            "- Voice trained on:",
        ] + (trained.isEmpty ? ["  - none"] : trained) + [
            "",
            "## Status now",
            "- Mic in use: \(activeInputName.isEmpty ? "none" : activeInputName) (trained: \(hasVoiceSample ? "yes" : "no"))",
            "- Audio: \(pipeline.isRunning ? "running" : (isIdle ? "idle, waiting for an app to use the virtual mic" : "stopped"))",
            "- Driver installed: \(driverInstalled ? "yes" : "no"); mic permission: \(micAllowed ? "yes" : "no"); models in app: \(modelsFound ? "yes" : "no")",
            "- Error: \(errorText ?? "none")",
            "- Warning: \(warningText ?? "none")",
        ]
        if let stats {
            lines.append("- Load \(Int(stats.load * 100))% of real time, dropouts \(pipeline.underruns), overflows \(pipeline.overflows)")
        }
        lines.append("- Threads by priority: \(ModelCache.describeThreads())")
        lines += ["", fullLog ? "## Full log" : "## Log (last 400 lines)", "", "```text",
                  Diag.readLog(lastLines: fullLog ? nil : 400), "```", ""]
        return lines.joined(separator: "\n")
    }

    // MARK: - Settings

    private func save() {
        defaults.set(isEnabled, forKey: "isEnabled")
        defaults.set(removeNoise, forKey: "removeNoise")
        defaults.set(onlyMyVoice, forKey: "onlyMyVoice")
        defaults.set(isolationMode.rawValue, forKey: "isolationMode")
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

/// Cancel switch for a replay run, read by the engine from its own thread.
final class ReplayCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Forwards engine progress (any thread) only when the label changes or the
/// fraction moves by at least 1%, so the Settings window isn't flooded.
final class ReplayProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction = -1.0
    private var lastLabel = ""
    private let forward: (Double, String) -> Void

    init(_ forward: @escaping (Double, String) -> Void) { self.forward = forward }

    func send(_ fraction: Double, _ label: String) {
        let f = max(0, min(1, fraction))
        lock.lock()
        let changed = label != lastLabel || abs(f - lastFraction) >= 0.01
        if changed {
            lastFraction = f
            lastLabel = label
        }
        lock.unlock()
        if changed { forward(f, label) }
    }
}

struct MenuBarIconState: Equatable {
    var name: String
    var alert: Bool
}

@MainActor
final class MenuBarIconModel: ObservableObject {
    @Published private(set) var state = MenuBarIconState(name: "waveform.circle", alert: false)
    func update(_ newState: MenuBarIconState) {
        if newState != state { state = newState }
    }
}

struct VoiceSampleInfo: Codable, Equatable {
    var micName: String
    var trainedAt: Date
}

/// The enrolled voice, one recording per microphone, kept locally as raw 48 kHz
/// float samples (owner-only files). Which mic each belongs to is kept in
/// UserDefaults ("voiceSamples", keyed by the mic's CoreAudio UID).
enum VoiceSampleStore {
    private static let indexKey = "voiceSamples"
    private static var dir: URL { Diag.directory }
    private static var legacyURL: URL { dir.appendingPathComponent("voice-sample-48k.f32") }

    /// Stable file name per mic UID (FNV-1a 64), so the UID itself isn't a path.
    static func url(micUID: String) -> URL {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in micUID.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return dir.appendingPathComponent(String(format: "voice-sample-48k-%016llx.f32", hash))
    }

    static func all() -> [String: VoiceSampleInfo] {
        guard let data = UserDefaults.standard.data(forKey: indexKey),
              let index = try? JSONDecoder().decode([String: VoiceSampleInfo].self, from: data)
        else { return [:] }
        return index.filter { FileManager.default.fileExists(atPath: url(micUID: $0.key).path) }
    }

    private static func writeIndex(_ index: [String: VoiceSampleInfo]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(index), forKey: indexKey)
    }

    static func load(micUID: String) -> [Float]? {
        guard let data = try? Data(contentsOf: url(micUID: micUID)), data.count >= 4 * 48000 * 3 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func save(_ samples: [Float], mic: AudioDevice) throws {
        let file = url(micUID: mic.uid)
        // The old training's cached voice profile goes with it.
        if let old = load(micUID: mic.uid) { VoiceProfileStore.forget(old) }
        VoiceProfileStore.allow(samples)
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try data.write(to: file, options: .atomic)
        // Owner-only: this is a recording of your voice.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var index = all()
        index[mic.uid] = VoiceSampleInfo(micName: mic.name, trainedAt: Date())
        writeIndex(index)
    }

    static func delete(micUID: String) {
        if let old = load(micUID: micUID) { VoiceProfileStore.forget(old) }
        try? FileManager.default.removeItem(at: url(micUID: micUID))
        var index = all()
        index[micUID] = nil
        writeIndex(index)
    }

    /// Upstream kept one sample for whatever mic was in use. Assign it to the
    /// chosen mic (best guess at the one it was recorded on).
    static func migrateLegacy(toMic mic: AudioDevice?) {
        guard FileManager.default.fileExists(atPath: legacyURL.path), let mic else { return }
        var index = all()
        guard index[mic.uid] == nil else { return }
        do {
            try FileManager.default.moveItem(at: legacyURL, to: url(micUID: mic.uid))
            index[mic.uid] = VoiceSampleInfo(micName: mic.name, trainedAt: Date())
            writeIndex(index)
            Diag.note("moved the old single voice sample to \(mic.name)")
        } catch {
            Diag.error("couldn't move the old voice sample: \(error.localizedDescription)")
        }
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
