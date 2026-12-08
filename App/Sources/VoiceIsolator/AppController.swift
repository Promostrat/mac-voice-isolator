import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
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
    @Published private(set) var driverInstalled = false
    @Published private(set) var micAllowed = true
    @Published private(set) var modelsFound = true
    @Published private(set) var errorText: String?
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var outputLevel: Float = 0
    @Published private(set) var cpuLoad: Double = 0
    @Published private(set) var hasVoiceSample = false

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
    private let defaults = UserDefaults.standard

    var menuBarIcon: String {
        if !isEnabled { return "mic.slash" }
        if errorText != nil || !driverInstalled { return "exclamationmark.triangle" }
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

        Task { await requestMicAccess() }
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
        if wanted?.id != pipeline.inputDevice?.id || virtualPresent != driverInstalled || !pipeline.isRunning {
            restart()
        }
    }

    func restart() {
        inputs = AudioDevices.inputs()
        guard let virtualMic = AudioDevices.virtualMic() else {
            pipeline.stop()
            driverInstalled = false
            errorText = PipelineError.noVirtualMic.localizedDescription
            return
        }
        driverInstalled = true

        guard micAllowed else {
            pipeline.stop()
            errorText = "Microphone access is off for Mac Voice Isolator."
            return
        }
        guard let input = AudioDevices.resolveInput(uid: selectedInputUID) else {
            pipeline.stop()
            errorText = PipelineError.noMicrophone.localizedDescription
            return
        }

        do {
            try pipeline.start(input: input, output: virtualMic, models: models,
                               options: currentOptions, voiceSample: voiceSample)
            activeInputName = input.name
            errorText = models == nil ? "AI models are missing from the app bundle." : nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func tickMeters() {
        let levels = pipeline.takeLevels()
        // Smooth falloff for the meters.
        inputLevel = max(levels.input, inputLevel * 0.8)
        outputLevel = max(levels.output, outputLevel * 0.8)
        if let stats = pipeline.processor?.currentStats() {
            cpuLoad = stats.load
            if let modelError = stats.modelError, errorText == nil {
                errorText = modelError
            }
        }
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
    }

    static func delete() {
        try? FileManager.default.removeItem(at: url)
    }
}
