import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct VoiceIsolatorApp: App {
    // The App doesn't observe the controller (that redrew the menu bar item on
    // every change); the icon has its own model and the panel observes the rest.
    private let controller: AppController
    @StateObject private var menuBar: MenuBarIconModel

    init() {
        // First: ping the driver so the virtual mic exists before the controller looks for it.
        DriverHeartbeat.shared.start()
        let controller = AppController()
        self.controller = controller
        _menuBar = StateObject(wrappedValue: controller.menuBar)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(controller)
        } label: {
            MenuBarIcon(state: menuBar.state)
        }
        .menuBarExtraStyle(.window)
    }
}

/// SwiftUI draws a plain SF Symbol in the menu bar noticeably smaller than other
/// apps' icons, so render it at a fixed size like the system's own status icons.
/// (Promostrat fork.)
struct MenuBarIcon: View {
    let state: MenuBarIconState
    static let pointSize: CGFloat = 16

    var body: some View {
        if let image = Self.render(state) {
            Image(nsImage: image)
        } else {
            Image(systemName: state.name)
        }
    }

    static func render(_ state: MenuBarIconState) -> NSImage? {
        var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        if state.alert {
            // Same icon, drawn red, so it's clear which app needs attention.
            config = config.applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        }
        let image = NSImage(systemSymbolName: state.name, accessibilityDescription: "Mac Voice Isolator")?
            .withSymbolConfiguration(config)
        image?.isTemplate = !state.alert
        return image
    }
}

/// The enrollment window is opened by hand (not as a SwiftUI scene) so it never
/// pops up on its own when the app launches.
@MainActor
enum EnrollmentWindow {
    private static var window: NSWindow?
    private static var closeObserver: NSObjectProtocol?

    static func show(controller: AppController) {
        if window == nil {
            let host = NSHostingController(rootView: EnrollmentView().environmentObject(controller))
            let w = NSWindow(contentViewController: host)
            w.title = "Train Your Voice"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: w, queue: .main
            ) { _ in
                Task { @MainActor in controller.enrollmentWindowClosed() }
            }
        }
        controller.enrollmentWindowOpened()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Small window for the less common settings, so the menu bar panel keeps a
/// fixed height (a menu bar window does not grow reliably when content expands).
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show(controller: AppController) {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView().environmentObject(controller))
            let w = NSWindow(contentViewController: host)
            w.title = "Mac Voice Isolator Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Menu bar panel

struct MenuView: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mac Voice Isolator").font(.headline)
                Spacer()
                Toggle("", isOn: $c.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help("Turn processing on or off. When off, your mic passes through unchanged.")
            }

            status

            Divider()

            Picker("Microphone", selection: $c.selectedInputUID) {
                Text("System default").tag("")
                ForEach(c.inputs) { d in
                    Text(d.name).tag(d.uid)
                }
            }
            .pickerStyle(.menu)

            Toggle("Remove background noise", isOn: $c.removeNoise)
                .disabled(!c.isEnabled)

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Only my voice", isOn: $c.onlyMyVoice)
                    .disabled(!c.isEnabled || !c.hasAnyVoiceSample)
                // How it keeps others out; one plain caption for the chosen way.
                Picker("How", selection: $c.isolationMode) {
                    ForEach(IsolationMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .disabled(!c.isEnabled || !c.onlyMyVoice)
                .help("How \"Only my voice\" keeps other people out.")
                Text(c.isolationMode.caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(c.hasVoiceSample
                     ? "Mutes other people talking near you. Trained on \(c.activeInputName)."
                     : (c.hasAnyVoiceSample
                        ? "Not trained on \(c.activeInputName) yet. Each mic needs its own training."
                        : "Train your voice first so the app knows who to keep."))
                    .font(.caption)
                    .foregroundStyle(c.hasAnyVoiceSample && !c.hasVoiceSample ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(c.hasVoiceSample ? "Retrain my voice on this mic..." : "Train my voice on this mic...") {
                    EnrollmentWindow.show(controller: c)
                }
                .buttonStyle(.link)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                MicLevelRow(label: "Mic in", level: c.inputLevel, peakHold: c.inputPeakHold, clipped: c.inputClipped)
                LevelRow(label: "Clean out", level: c.outputLevel, trailing: MicLevelRow.clippedWidth)
                if let readout = c.voiceMatchReadout {
                    Text(readout)
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(readout.replacingOccurrences(of: "·", with: ","))
                }
            }

            Divider()

            Text("In Zoom, Meet, Teams or Discord, pick **Voice Isolator Microphone** as your mic.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button {
                    SettingsWindow.show(controller: c)
                } label: {
                    Label("Settings...", systemImage: "gearshape")
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 320)
        // Report the content's real height so the menu bar window grows and
        // shrinks with it (upstream's fix); otherwise a taller earlier state
        // leaves empty strips above and below the panel.
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var status: some View {
        if !c.driverInstalled {
            Label("Driver not installed. Run scripts/install.sh.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.callout)
        } else if !c.micAllowed {
            VStack(alignment: .leading, spacing: 4) {
                Label("Microphone access is off.", systemImage: "mic.slash.fill")
                    .foregroundStyle(.orange).font(.callout)
                Button("Open Privacy Settings") { c.openMicPrivacySettings() }
                    .buttonStyle(.link)
            }
        } else if let error = c.errorText {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if let warning = c.warningText {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if c.isIdle {
            VStack(alignment: .leading, spacing: 2) {
                Label("Ready on \(c.activeInputName). Mic is off.", systemImage: "moon.zzz.fill")
                    .foregroundStyle(.secondary).font(.callout)
                Text("Turns on when a call app uses Voice Isolator Microphone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Label("Listening to \(c.activeInputName)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.callout)
                .lineLimit(1)
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        Form {
            Picker("Latency", selection: $c.chunkMs) {
                Text("Lowest (20 ms, more CPU)").tag(20)
                Text("Balanced (40 ms)").tag(40)
                Text("Lowest CPU (80 ms)").tag(80)
            }
            HStack {
                Slider(value: $c.outputGainDB, in: -12...12, step: 1) {
                    Text("Output gain")
                }
                Text("\(Int(c.outputGainDB)) dB")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            LabeledContent("AI load") {
                Text(c.isIdle ? "Idle" : String(format: "%.0f%% of real time", c.cpuLoad * 100))
                    .foregroundStyle(c.cpuLoad > 0.8 ? .orange : .secondary)
            }
            Toggle("Launch at login", isOn: $c.launchAtLogin)
            VoiceTrainingSection()
            ReplayReportSection()
            Section("Diagnostics") {
                Text("A local record of each dictation: start delay, CPU load, dropouts and problems. "
                     + "The log holds no audio. Copy the recent part or save the full log to review how things went.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Copy diagnostics") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(c.diagnosticsReport(fullLog: false), forType: .string)
                    }
                    .help("Copies the setup and the last 400 log lines.")
                    Button("Save diagnostics...") { DiagnosticsExport.save(c.diagnosticsReport(fullLog: true), name: "diagnostics") }
                        .help("Saves the setup and the full log as a Markdown file.")
                }
            }
            LabeledContent("Version") {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Settings section for the replay report (Promostrat fork, Caleb 10 Dec 2026):
/// how much dictation audio is collected, and the button that replays it.
struct ReplayReportSection: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        Section("Replay report") {
            VStack(alignment: .leading, spacing: 4) {
                Text("Dictation audio collected: \(Self.minutesSeconds(c.replayCollectedSeconds)) of 2:00"
                     + (c.replayMicName.isEmpty ? "" : " (\(c.replayMicName))"))
                    .monospacedDigit()
                ProgressView(value: Double(c.replayCollectedSeconds), total: Double(RawCaptureStore.seconds))
                    .tint(c.replayCollectedSeconds >= RawCaptureStore.seconds ? .green : nil)
            }
            if c.replayRunning {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: c.replayProgress)
                    HStack {
                        Text(c.replayLabel).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { c.cancelReplayReport() }
                    }
                }
            } else {
                Button("Create replay report...") {
                    if let folder = ReplayReportPanel.chooseFolder() {
                        c.startReplayReport(folder: folder)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!c.replayReady)
            }
            if let message = c.replayMessage {
                Text(message).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(caption)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { c.refreshReplayModelStatus() }
    }

    private var caption: String {
        var text = "Keeps the last 2 minutes of raw dictation audio on this Mac and replays it through "
            + "the app's processing with a few settings, then saves a report, your diagnostics and the "
            + "raw audio to a folder you choose. The audio includes colleagues' voices near you. "
            + "Extra models are optional (get them with scripts/fetch-replay-models.sh)."
        if c.replayMissingModels.isEmpty {
            text += " All optional models are installed."
        } else {
            text += " Missing, so skipped in the report: " + c.replayMissingModels.joined(separator: ", ") + "."
        }
        return text
    }

    static func minutesSeconds(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Asks where to save a replay report; the chosen name becomes a new folder.
@MainActor
enum ReplayReportPanel {
    static func chooseFolder() -> URL? {
        let panel = NSSavePanel()
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HHmm"
        panel.title = "Save Replay Report"
        panel.message = "A folder with this name will hold report.md and raw-audio.wav."
        panel.nameFieldStringValue = "Mac Voice Isolator replay report \(df.string(from: Date()))"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

/// Saves a diagnostics report as a Markdown file the user picks.
@MainActor
enum DiagnosticsExport {
    static func save(_ markdown: String, name: String) {
        let panel = NSSavePanel()
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HHmm"
        panel.nameFieldStringValue = "Mac Voice Isolator \(name) \(df.string(from: Date())).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            Diag.error("couldn't save diagnostics: \(error.localizedDescription)")
        }
    }
}

/// Settings: each trained mic and how well its training recognises him.
struct VoiceTrainingSection: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        Section("Voice training") {
            if c.voiceSamples.isEmpty {
                Text("No mic is trained yet. Use Train my voice in the menu.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(c.voiceSamples.sorted { $0.value.micName < $1.value.micName }, id: \.key) { uid, info in
                VStack(alignment: .leading, spacing: 4) {
                    Text(info.micName).bold()
                    VoiceCheckView(check: c.voiceChecks[uid])
                }
            }
        }
    }
}

// MARK: - Voice enrollment window

struct EnrollmentView: View {
    @EnvironmentObject var c: AppController

    private let script = """
    Read this out loud in your normal voice, as if you were dictating or on a call. \
    If you finish early, keep talking about anything until the bar fills.

    "Okay, so here's where I've got to today. I spent most of the morning going \
    through emails and tidying up the project notes, and I think we're in pretty good \
    shape. There are still a couple of things I want to check before we send anything \
    out, mostly the numbers on the second page and the dates in the plan. If you've got \
    a few minutes later this afternoon, maybe we can go through it together. Otherwise \
    I'll keep going, and I'll send you a quick update before I head home. Oh, and \
    remind me to book the room for Thursday, because last time we ended up in the kitchen."
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Teach Mac Voice Isolator your voice").font(.title2).bold()
            Text("It records \(Int(AppController.enrollSeconds)) seconds of you speaking. "
                 + "The sample stays on this Mac and is only used to tell your voice apart from others.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(script)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                .fixedSize(horizontal: false, vertical: true)

            // Text doesn't read a built-up String as Markdown (the asterisks showed),
            // so the mic name is bolded directly; its own characters stay literal.
            (Text("Recording from ") + Text(c.activeInputName).bold()
                + Text(verbatim: ". Each microphone gets its own training, "
                    + "because the same voice sounds different through each. Do this in a quiet moment, "
                    + "with the mic where it normally sits and nobody else talking."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if c.hasAnyVoiceSample {
                Text("Trained on: " + c.voiceSamples.values.map(\.micName).sorted().joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                MicLevelRow(label: "Mic", level: c.inputLevel, peakHold: c.inputPeakHold, clipped: c.inputClipped)
                Text("Speak so the peaks land in the green zone. If they stay well left of it, turn the mic gain up; if \"Clipped\" shows, turn it down.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if c.isRecording {
                ProgressView(value: c.recordProgress) {
                    Text("Recording... keep talking")
                }
            }

            if let message = c.enrollMessage {
                Text(message).font(.callout)
            }
            if c.hasVoiceSample && !c.isRecording {
                VoiceCheckView(check: c.voiceChecks[c.activeInputUID])
            }

            HStack {
                if c.hasVoiceSample && !c.isRecording {
                    Button("Delete training for this mic", role: .destructive) { c.deleteVoiceSample() }
                }
                Spacer()
                if c.isRecording {
                    Button("Cancel") { c.cancelEnrollment() }
                } else {
                    Button(c.hasVoiceSample ? "Record again" : "Start recording") { c.startEnrollment() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}
