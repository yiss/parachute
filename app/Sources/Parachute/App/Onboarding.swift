import AppKit
import SwiftUI

@MainActor
enum OnboardingPresenter {
    private(set) static var window: NSWindow?

    static func show(model: AppModel, step: Int = 0) {
        ModelCatalog.shared.load()
        if step != 0 { window?.close(); window = nil }
        if window == nil {
            let view = OnboardingView(model: model, initialStep: step) { window?.close() }
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Welcome to Parachute"
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// First-run setup, in the manner of a macOS setup assistant: welcome, access, model, try it.
struct OnboardingView: View {
    let model: AppModel
    let close: () -> Void

    @State private var step: Int
    @State private var forward = true
    @State private var setup = ModelSetup()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let steps = 4

    init(model: AppModel, initialStep: Int = 0, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            VStack(spacing: 0) {
                page
                    .id(step)
                    .transition(pageTransition)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, 56)
                    .padding(.top, 52)
                footer
            }
        }
        .frame(width: 640, height: 700)
        .onChange(of: model.sessionActive) {
            // Tapping right ⌘ on the last page is the real thing: setup is done.
            if model.sessionActive, step == Self.steps - 1 { finish() }
        }
    }

    @ViewBuilder private var page: some View {
        switch step {
        case 0: WelcomePage()
        case 1: AccessPage()
        case 2: ModelPage(setup: setup, model: model)
        default: TryItPage()
        }
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let edge: Edge = forward ? .trailing : .leading
        return .asymmetric(insertion: .opacity.combined(with: .move(edge: edge)).combined(with: .scale(scale: 0.98)),
                           removal: .opacity)
    }

    private var footer: some View {
        HStack {
            if step > 0 {
                Button("Back") { go(-1) }
                    .buttonStyle(.glass)
            }
            Spacer()
            Button(primaryTitle) { primary() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(step == 2 && !setup.canSave)
        }
        .overlay { PageDots(count: Self.steps, current: step) }
        .controlSize(.large)
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }

    private var primaryTitle: String {
        switch step {
        case 0: "Get Started"
        case Self.steps - 1: "Done"
        default: "Continue"
        }
    }

    private func primary() {
        if step == 2 {
            setup.save()
            model.applyModelSettings()
        }
        if step == Self.steps - 1 { finish() } else { go(1) }
    }

    private func go(_ delta: Int) {
        forward = delta > 0
        withAnimation(.smooth(duration: 0.4)) { step = min(max(step + delta, 0), Self.steps - 1) }
    }

    private func finish() {
        Defaults.set(true, for: .onboarded)
        Task { await model.prepareVoice() }
        close()
    }
}

// MARK: - Pages

private struct WelcomePage: View {
    var body: some View {
        VStack(spacing: 0) {
            AppMark(height: 76)
                .padding(.top, 20)

            Text("Welcome to Parachute")
                .font(.system(size: 30, weight: .bold))
                .padding(.top, 28)
            Text("Say what you want done. Parachute works your Mac for you, through the apps you already use.")
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 22) {
                FeatureRow(symbol: "waveform", tint: .pink, title: "Just say it",
                           detail: "Speech is recognised on your Mac as you talk. No typing, no wake word.")
                FeatureRow(symbol: "cursorarrow.rays", tint: .blue, title: "Watch it work",
                           detail: "It clicks, types and scrolls through each app’s own buttons, menus and fields.")
                FeatureRow(symbol: "lock.shield.fill", tint: .green, title: "Private by design",
                           detail: "Listening and seeing happen on this Mac. Only what changed on screen goes to the model you choose.")
                FeatureRow(symbol: "hand.raised.fill", tint: .orange, title: "Always your call",
                           detail: "Say “stop” or press Esc twice, or just move the mouse: you always take over.")
            }
            .frame(maxWidth: 440)
            .padding(.top, 34)
        }
    }
}

private struct AccessPage: View {
    @State private var ax = Permissions.accessibility
    @State private var screen = Permissions.screenRecording
    @State private var mic = Permissions.microphone
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(symbol: "hand.raised.fingers.spread.fill", title: "Give Parachute access",
                       subtitle: "To see, hear and act, Parachute needs three permissions. The screen and microphone are used only while a session is on.")

            GroupedCard {
                PermissionRow(symbol: "accessibility", tint: .blue, title: "Accessibility",
                              detail: "Read buttons and fields, and use them.", granted: ax) {
                    Permissions.requestAccessibility()
                }
                CardDivider()
                PermissionRow(symbol: "rectangle.dashed.badge.record", tint: .purple, title: "Screen Recording",
                              detail: "Notice what changes on screen.", granted: screen) {
                    Permissions.requestScreenRecording()
                }
                CardDivider()
                PermissionRow(symbol: "mic.fill", tint: .orange, title: "Microphone",
                              detail: "Hear what you ask.", granted: mic) {
                    Task { mic = await Permissions.requestMicrophone() }
                }
            }
            .padding(.top, 30)

            Footnote(symbol: "info.circle",
                     text: "macOS asks you to confirm each one in System Settings. Screen Recording applies the next time Parachute opens.")
                .padding(.top, 14)
        }
        .onReceive(timer) { _ in
            withAnimation(.smooth) {
                ax = Permissions.accessibility
                screen = Permissions.screenRecording
                mic = Permissions.microphone
            }
        }
    }
}

private struct ModelPage: View {
    @Bindable var setup: ModelSetup
    let model: AppModel

    var body: some View {
        ScrollView {
        VStack(spacing: 0) {
            PageHeader(symbol: "sparkles", title: "Choose a model",
                       subtitle: "The model decides each step. Listening and seeing stay on your Mac.")

            GroupedCard {
                CardRow("Provider") {
                    ProviderPicker(setup: setup)
                }
                CardDivider()
                if setup.provider.isCustom {
                    CardRow("Endpoint") {
                        TextField("Endpoint", text: $setup.baseURL, prompt: Text("http://localhost:1234/v1"))
                            .textFieldStyle(.plain)
                    }
                    CardDivider()
                }
                if setup.provider.needsKey || setup.provider.isCustom {
                CardRow("API key") {
                    HStack {
                        SecureField("API key", text: $setup.apiKey, prompt: Text(setup.provider.needsKey ? "Paste your key" : "Optional"))
                            .textFieldStyle(.plain)
                        if let url = setup.provider.keyURL, setup.provider.needsKey, setup.apiKey.isEmpty {
                            Link(destination: url) {
                                HStack(spacing: 2) {
                                    Text("Get a key")
                                    Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold))
                                }
                            }
                            .font(.callout)
                        }
                    }
                }
                CardDivider()
                }
                CardRow("Model") {
                    HStack {
                        ModelPicker(setup: setup)
                        Spacer(minLength: 8)
                        SetupStatusView(status: setup.status, textOnly: setup.vision == false).font(.callout)
                    }
                }
            }
            .padding(.top, 30)

            Footnote(symbol: "key.fill", text: setup.provider.blurb + " Your key is kept in your Keychain.")
                .padding(.top, 14)

            Text("Listening and checking the screen")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 26)
                .padding(.bottom, 8)
            GroupedCard {
                SpeechChoice(model: model).padding(16)
                CardDivider()
                ChecksChoice(model: model).padding(16)
            }

            Text("What leaves your Mac")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 22)
                .padding(.bottom, 8)
            GroupedCard {
                DisclosureView().padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.bottom, 12)
        }
        }
        .scrollIndicators(.never)
        .onAppear { LocalModels.shared.refresh() }
        .task(id: setup.listKey) { await setup.loadEndpointModels() }
        .task(id: setup.verifyKey) {
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await setup.verify() }
        }
    }
}

private struct TryItPage: View {
    private let examples = [
        "Play some lo-fi music on YouTube",
        "Turn on Dark Mode",
        "Start a shopping list in Notes",
    ]

    var body: some View {
        VStack(spacing: 0) {
            CommandKeyIllustration()
                .padding(.top, 26)

            PageHeader(title: "Tap the right ⌘ key to start",
                       subtitle: "Tap it on its own, then say what you want done. Tap it again when you’re finished.")
                .padding(.top, 30)

            VStack(spacing: 8) {
                Text("Try saying")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                ForEach(examples, id: \.self) { e in
                    Text("“\(e)”")
                        .font(.system(size: 15))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .padding(.top, 26)

            HStack(spacing: 22) {
                Hint(keys: ["esc", "esc"], text: "Stop")
                Hint(symbol: "hand.draw", text: "Drag the pill to move it")
            }
            .padding(.top, 30)
        }
    }
}

// MARK: - Building blocks

/// Parachute's mark: the five-cursor fan, in the text colour, no background.
private struct AppMark: View {
    var height: CGFloat = 44

    var body: some View {
        Image(nsImage: ParachuteGlyph.templateImage(height: height))
            .renderingMode(.template)
            .foregroundStyle(.primary)
            .accessibilityLabel("Parachute")
    }
}

private struct PageHeader: View {
    var symbol: String?
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 0) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 68, height: 68)
                    .glassEffect(.regular, in: Circle())
                    .accessibilityHidden(true)
                    .padding(.bottom, 18)
            }
            Text(title)
                .font(.system(size: 28, weight: .bold))
            Text(subtitle)
                .font(.title3)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460)
                .padding(.top, 8)
        }
    }
}

private struct FeatureRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// An inset, rounded group of rows, like a grouped form.
private struct GroupedCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

private struct CardDivider: View {
    var body: some View { Divider().padding(.leading, 16) }
}

private struct CardRow<Content: View>: View {
    let label: String
    let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(label).frame(width: 76, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
    }
}

private struct PermissionRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let granted: Bool
    let request: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            SettingsIcon(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            } else {
                Button("Allow…", action: request)
                    .buttonStyle(.glass)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title), \(granted ? "allowed" : "not allowed yet")")
    }
}

/// A System Settings–style icon: a white symbol on a coloured rounded square.
private struct SettingsIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(tint, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct Footnote: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }
}

private struct Hint: View {
    var keys: [String] = []
    var symbol: String?
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, k in
                Text(k)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            }
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private struct PageDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == current ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .frame(width: i == current ? 18 : 7, height: 7)
            }
        }
        .animation(.smooth, value: current)
        .accessibilityElement()
        .accessibilityLabel("Step \(current + 1) of \(count)")
    }
}

/// The bottom-right of a Mac keyboard, the right ⌘ key glowing and being tapped.
private struct CommandKeyIllustration: View {
    @State private var pressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Keycap(width: 150, labelBottom: "", fadeLeading: true)
            Keycap(width: 112, labelTop: "⌘", labelBottom: "command", highlighted: true, pressed: pressed)
                .scaleEffect(pressed ? 0.95 : 1)
                .offset(y: pressed ? 2 : 0)
            Keycap(width: 84, labelTop: "⌥", labelBottom: "option", fadeTrailing: true)
        }
        .frame(height: 84)
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1400))
                withAnimation(.easeOut(duration: 0.12)) { pressed = true }
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.spring(duration: 0.4, bounce: 0.3)) { pressed = false }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("The right Command key")
    }
}

private struct Keycap: View {
    let width: CGFloat
    var labelTop = ""
    var labelBottom = ""
    var highlighted = false
    var pressed = false
    var fadeLeading = false
    var fadeTrailing = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading) {
            Text(labelTop).font(.system(size: 22, weight: .regular))
            Spacer()
            Text(labelBottom).font(.system(size: 13, weight: .regular))
        }
        .foregroundStyle(highlighted ? .primary : .secondary)
        .padding(12)
        .frame(width: width, height: 84, alignment: .leading)
        .background(shape.fill(highlighted && pressed ? Color.accentColor.opacity(0.25) : Color.primary.opacity(highlighted ? 0.1 : 0.06)))
        .overlay(shape.strokeBorder(highlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.12)),
                                    lineWidth: highlighted ? 2 : 1))
        .mask(
            LinearGradient(stops: [
                .init(color: fadeLeading ? .clear : .black, location: 0),
                .init(color: .black, location: fadeLeading ? 0.7 : 0),
                .init(color: .black, location: fadeTrailing ? 0.3 : 1),
                .init(color: fadeTrailing ? .clear : .black, location: 1),
            ], startPoint: .leading, endPoint: .trailing)
        )
    }
}
