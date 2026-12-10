import AppKit
import SwiftUI

@main
struct VoiceIsolatorApp: App {
    // The App doesn't observe the controller (that redrew the menu bar item on
    // every change); the icon has its own model and the panel observes the rest.
    private let controller: AppController
    @StateObject private var menuBar: MenuBarIconModel

    init() {
        let controller = AppController()
        self.controller = controller
        _menuBar = StateObject(wrappedValue: controller.menuBar)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(controller)
        } label: {
            MenuBarIcon(name: menuBar.name)
        }
        .menuBarExtraStyle(.window)
    }
}

/// SwiftUI draws a plain SF Symbol in the menu bar noticeably smaller than other
/// apps' icons, so render it at a fixed size like the system's own status icons.
/// (Promostrat fork.)
struct MenuBarIcon: View {
    let name: String
    static let pointSize: CGFloat = 16

    var body: some View {
        let config = NSImage.SymbolConfiguration(pointSize: Self.pointSize, weight: .medium)
        if let image = NSImage(systemSymbolName: name, accessibilityDescription: "Mac Voice Isolator")?
            .withSymbolConfiguration(config) {
            let _ = (image.isTemplate = true)
            Image(nsImage: image)
        } else {
            Image(systemName: name)
        }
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
                    .disabled(!c.isEnabled || !c.hasVoiceSample)
                Text(c.hasVoiceSample
                     ? "Mutes other people talking near you."
                     : "Train your voice first so the app knows who to keep.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(c.hasVoiceSample ? "Retrain my voice..." : "Train my voice...") {
                    EnrollmentWindow.show(controller: c)
                }
                .buttonStyle(.link)
            }

            Divider()

            LevelRow(label: "Mic in", level: c.inputLevel)
            LevelRow(label: "Clean out", level: c.outputLevel)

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
                .foregroundStyle(.orange).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if let warning = c.warningText {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if c.isIdle {
            VStack(alignment: .leading, spacing: 2) {
                Label("Ready. Mic is off.", systemImage: "moon.zzz.fill")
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

struct LevelRow: View {
    let label: String
    let level: Float

    var body: some View {
        HStack {
            Text(label).font(.caption).frame(width: 64, alignment: .leading)
            LevelMeter(level: level)
        }
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        // Map -60...0 dBFS onto the bar.
        let db = 20 * log10(max(level, 1e-6))
        let fraction = CGFloat(max(0, min(1, (db + 60) / 60)))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 3)
                    .fill(fraction > 0.92 ? Color.red : Color.green)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 8)
    }
}

// MARK: - Voice enrollment window

struct EnrollmentView: View {
    @EnvironmentObject var c: AppController

    private let script = """
    Read this out loud in your normal voice, as if you were on a call:

    "Hi everyone, thanks for joining. Before we start, I want to go over the plan \
    for this week. We have a few new features to ship, some bugs to fix, and a \
    couple of meetings with clients. If anything is unclear, just stop me and ask. \
    The weather has been great lately, so maybe we can take the next meeting outside."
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

            Text("Tip: do this in a quiet room, with nobody else talking.")
                .font(.caption).foregroundStyle(.secondary)

            LevelRow(label: "Mic", level: c.inputLevel)

            if c.isRecording {
                ProgressView(value: c.recordProgress) {
                    Text("Recording... keep talking")
                }
            }

            if let message = c.enrollMessage {
                Text(message).font(.callout)
            }

            HStack {
                if c.hasVoiceSample && !c.isRecording {
                    Button("Delete my voice sample", role: .destructive) { c.deleteVoiceSample() }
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
