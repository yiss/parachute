import Foundation
import SwiftUI

/// What leaves the Mac, worked out from the current choices (shown in onboarding and the menu).
@MainActor
enum Disclosure {
    struct Line: Identifiable {
        let id: String
        let symbol: String
        let text: String
        let local: Bool
    }

    static var lines: [Line] {
        let provider = ModelSettings.provider.name
        var out = [Line(id: "model", symbol: "rectangle.dashed",
                        text: "While Parachute works: what changed on screen, the app's controls and your words go to \(provider).",
                        local: ModelSettings.provider.isLocal)]
        switch SpeechSettings.backend {
        case .cloud: out.append(Line(id: "voice", symbol: "waveform", text: "Your voice goes to \(SpeechSettings.provider.name) to be transcribed.", local: false))
        default: out.append(Line(id: "voice", symbol: "waveform", text: "Your voice stays on this Mac.", local: true))
        }
        switch ChecksSettings.backend {
        case .cloud: out.append(Line(id: "checks", symbol: "eye", text: "Screen checks go to \(ModelSettings.provider(.checks).name).", local: false))
        case .local: out.append(Line(id: "checks", symbol: "eye", text: "Screen checks run on this Mac.", local: true))
        case .off: break
        }
        out.append(Line(id: "never", symbol: "lock", text: "Nothing is captured outside a session. Password fields are never read.", local: true))
        return out
    }
}

/// "What leaves your Mac", as a list.
struct DisclosureView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Disclosure.lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: line.symbol)
                        .foregroundStyle(line.local ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .frame(width: 18)
                    Text(line.text).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
    }
}

/// Instructions the model follows in one app only, sent only while that app is in front
/// ("Mail: sign emails 'Best, Sam'").
@MainActor
enum AppNotes {
    private static let key = "appNotes"

    static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, forKey: key) }
    }

    /// The notes for an app, matched by name (case-insensitive).
    static func notes(for app: String) -> String? {
        all.first { $0.key.caseInsensitiveCompare(app) == .orderedSame }?.value
    }
}

/// Settings: add, edit and remove notes per app.
struct AppNotesEditor: View {
    @State private var notes = AppNotes.all.sorted { $0.key < $1.key }.map { (app: $0.key, text: $0.value) }
    @State private var newApp = ""

    var body: some View {
        ForEach(notes.indices, id: \.self) { i in
            HStack(alignment: .top) {
                Text(notes[i].app).frame(width: 90, alignment: .leading).padding(.top, 4)
                TextField("Note", text: Binding(get: { notes[i].text }, set: { notes[i].text = $0; save() }), axis: .vertical)
                    .lineLimit(1...3)
                Button {
                    notes.remove(at: i)
                    save()
                } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
            }
        }
        HStack {
            Picker("Add notes for", selection: $newApp) {
                Text("Choose an app…").tag("")
                ForEach(runningApps.filter { app in !notes.contains { $0.app == app } }, id: \.self) { Text($0).tag($0) }
            }
            .onChange(of: newApp) {
                guard !newApp.isEmpty else { return }
                notes.append((newApp, ""))
                newApp = ""
            }
        }
    }

    private var runningApps: [String] {
        Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName))
            .filter { $0 != "Parachute" }.sorted()
    }

    private func save() {
        AppNotes.all = Dictionary(notes.map { ($0.app, $0.text) }, uniquingKeysWith: { a, _ in a })
    }
}
