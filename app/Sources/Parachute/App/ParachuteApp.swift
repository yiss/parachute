import AppKit
import ParachuteCore
import SwiftUI

@main
struct ParachuteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            Image(nsImage: MenuBarIcon.image)
        }
        Settings {
            SettingsView(model: delegate.model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor let model = AppModel()

    func applicationDidFinishLaunching(_: Notification) {
        MainActor.assumeIsolated {
            model.launch()
            if !Defaults.bool(.onboarded, default: false) || !Permissions.allGranted || !ModelSettings.isConfigured {
                OnboardingPresenter.show(model: model)
            }
        }
    }
}

// MARK: - Menu

struct MenuContent: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(model.sessionActive ? "Stop Parachute" : "Start Parachute") { model.toggleSession() }
            .keyboardShortcut(".")
        Divider()
        Button("Settings…") { openSettings(); NSApp.activate() }
            .keyboardShortcut(",")
        Button("Quit Parachute") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - Settings

struct SettingsView: View {
    let model: AppModel
    @AppStorage("settingsTab") private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            ModelSettingsTab(model: model)
                .tabItem { Label("Model", systemImage: "sparkles") }
                .tag("model")
            VoiceSettingsTab(model: model)
                .tabItem { Label("Voice", systemImage: "waveform") }
                .tag("voice")
            AdvancedSettings()
                .tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }
                .tag("advanced")
        }
        .frame(width: 560, height: 620)
    }
}

private struct GeneralSettings: View {
    let model: AppModel
    @AppStorage(Defaults.Key.holdToCommand.rawValue) private var holdToCommand = false
    @AppStorage(Defaults.Key.hudGlowEnabled.rawValue) private var glowEnabled = true
    @AppStorage(Defaults.Key.hudGlowPalette.rawValue) private var palette = "original"
    @AppStorage(Defaults.Key.cursorSpeed.rawValue) private var cursorSpeed = 2600.0
    @AppStorage(Defaults.Key.hudVisibleInRecordings.rawValue) private var visibleInRecordings = true
    @AppStorage(Defaults.Key.hudGlass.rawValue) private var glass = "fade"
    @AppStorage(Defaults.Key.keepPointer.rawValue) private var keepPointer = true

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Glass", selection: $glass) {
                    Text("Dark fade").tag("fade")
                    Text("Regular").tag("regular")
                    Text("Clear").tag("clear")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
                Toggle("Glow behind the HUD", isOn: $glowEnabled)
                LabeledContent("Glow colour") {
                    PalettePicker(selection: $palette)
                }
                .disabled(!glowEnabled)
                Toggle("Show in screen recordings and screen sharing", isOn: $visibleInRecordings)
            }
            Section("Pointer") {
                Toggle("Leave my pointer where it is", isOn: $keepPointer)
                Text(keepPointer
                     ? "Your pointer only jumps for a click, drag or scroll and comes straight back."
                     : "Parachute moves your pointer to each target, at this speed.")
                    .font(.caption).foregroundStyle(.secondary)
                if !keepPointer {
                    Slider(value: $cursorSpeed, in: 600...6000) {
                        Text("Speed")
                    } minimumValueLabel: { Text("Watchable") } maximumValueLabel: { Text("Instant") }
                }
            }
            Section {
                AppNotesEditor()
            } header: {
                Text("Notes for apps")
            } footer: {
                Text("Instructions Parachute follows in one app only, such as how to sign emails in Mail. Sent only while that app is in front.")
                    .foregroundStyle(.secondary)
            }
            Section("Shortcuts") {
                LabeledContent("Start or stop", value: "Tap the right ⌘ key")
                Toggle("Hold right Option to speak", isOn: $holdToCommand)
                if holdToCommand {
                    Text("During a session, hold the right ⌥ key while speaking. Release it to run the command. Pressing another key cancels the recording.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Stop the agent", value: "Esc Esc, or say “stop”")
                LabeledContent("Move the HUD", value: "Drag the pill")
            }
            Section {
                Button("Run setup again…") { OnboardingPresenter.show(model: model) }
            }
        }
        .formStyle(.grouped)
        .onChange(of: holdToCommand) { model.applyHoldMode() }
        .onChange(of: glowEnabled) { model.applyGlow(enabled: glowEnabled, palette: palette) }
        .onChange(of: palette) { model.applyGlow(enabled: glowEnabled, palette: palette) }
        .onChange(of: visibleInRecordings) { model.applySharing() }
        .onChange(of: glass) { model.applyGlass(LiquidGlassView.Material(rawValue: glass) ?? .fade) }
        .onChange(of: keepPointer) { model.applyKeepPointer(keepPointer) }
        .onChange(of: cursorSpeed) { model.applyCursorSpeed(cursorSpeed) }
    }
}

/// The six glow palettes as swatches.
private struct PalettePicker: View {
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 10) {
            ForEach(GlowPalette.all, id: \.self) { name in
                let colors = GlowPalette.colors(name)
                Button {
                    selection = name
                } label: {
                    Circle()
                        .fill(AngularGradient(colors: colors + [colors[0]], center: .center))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().strokeBorder(.primary.opacity(selection == name ? 0.9 : 0.15), lineWidth: selection == name ? 2 : 1).padding(-3))
                        .padding(3)
                }
                .buttonStyle(.plain)
                .help(name.capitalized)
                .accessibilityLabel(name.capitalized)
            }
        }
    }
}

private struct AdvancedSettings: View {
    @AppStorage(Defaults.Key.d1URL.rawValue) private var d1URL = Defaults.d1URL

    var body: some View {
        Form {
            Section {
                TextField("d1-2B sidecar", text: $d1URL)
            } header: {
                Text("On-device decision model")
            } footer: {
                Text("Parachute starts the local d1-2B server itself when it is installed (scripts/setup-d1.sh).")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
