import SwiftUI

/// Included, or download, progress, installed or failed, for one on-device model.
struct LocalModelStatus: View {
    let kind: LocalModels.Kind
    @State private var models = LocalModels.shared

    var body: some View {
        if LocalModels.isBundled(kind) {
            Label("Included", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
        } else {
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch models.state(kind) {
        case .installed:
            HStack(spacing: 10) {
                Label("Downloaded", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("Remove") { models.remove(kind) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        case .notInstalled:
            Button {
                models.install(kind)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .help(LocalModels.downloadSize(kind))
        case let .installing(stage, fraction):
            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 3) {
                    if let fraction {
                        ProgressView(value: fraction).frame(width: 150)
                    } else {
                        ProgressView().progressViewStyle(.linear).frame(width: 150)
                    }
                    Text(stage).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Button {
                    models.cancel(kind)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Cancel")
            }
        case let .failed(why):
            HStack(spacing: 8) {
                Text(why).font(.caption).foregroundStyle(.orange).lineLimit(2).frame(maxWidth: 220, alignment: .trailing)
                Button("Try again") { models.install(kind) }
            }
        }
    }
}

/// A heading with a System Settings–style icon.
private struct ChoiceHeader<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

/// A labelled field row inside a choice.
private struct FieldRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) {
            Text(label).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }
}

// MARK: - Speech

/// Speech recognition: on this Mac (Cohere Transcribe 2 Nano) or a cloud service.
struct SpeechChoice: View {
    let model: AppModel
    @State private var backend = SpeechSettings.backend
    @State private var provider = SpeechSettings.provider
    @State private var apiKey = ModelSettings.apiKey(providerID: SpeechSettings.provider.id)
    @State private var modelID = SpeechSettings.model(for: SpeechSettings.provider)
    @State private var baseURL = SpeechSettings.baseURL(for: SpeechSettings.provider)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ChoiceHeader(symbol: "waveform", tint: .pink, title: "Speech recognition",
                         detail: backend == .local ? "Cohere Transcribe on this Mac: private, works offline, live text as you talk."
                                                   : "Each request is transcribed by \(provider.name) once you stop talking.") {
                Picker("Speech recognition", selection: $backend) {
                    Text("On this Mac").tag(Backend.local)
                    Text("Cloud").tag(Backend.cloud)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if backend == .local {
                HStack {
                    Text(LocalModels.isBundled(.speech) ? "Included with Parachute" : LocalModels.downloadSize(.speech))
                        .font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    LocalModelStatus(kind: .speech)
                }
            } else {
                FieldRow(label: "Service") {
                    Picker("Service", selection: $provider) {
                        ForEach(SpeechProvider.all) { Text($0.name).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if provider.isCustom {
                    FieldRow(label: "Endpoint") {
                        TextField("Endpoint", text: $baseURL, prompt: Text("http://localhost:8000/v1")).textFieldStyle(.roundedBorder)
                    }
                }
                FieldRow(label: "API key") {
                    HStack {
                        SecureField("API key", text: $apiKey, prompt: Text(provider.isCustom ? "Optional" : "Paste your key")).textFieldStyle(.roundedBorder)
                        if let url = provider.keyURL, apiKey.isEmpty { Link("Get a key", destination: url).font(.callout) }
                    }
                }
                FieldRow(label: "Model") {
                    if provider.models.isEmpty {
                        TextField("Model", text: $modelID, prompt: Text("whisper-large-v3")).textFieldStyle(.roundedBorder)
                    } else {
                        Picker("Model", selection: $modelID) {
                            ForEach(provider.models, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
        .onChange(of: backend) {
            SpeechSettings.backend = backend
            Task { await model.applySpeechSettings() }
        }
        .onChange(of: provider) {
            SpeechSettings.provider = provider
            apiKey = ModelSettings.apiKey(providerID: provider.id)
            modelID = SpeechSettings.model(for: provider)
            baseURL = SpeechSettings.baseURL(for: provider)
        }
        // Saved as you type; the voice engine is rebuilt once typing pauses.
        .task(id: "\(provider.id)|\(apiKey)|\(modelID)|\(baseURL)") {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, backend == .cloud else { return }
            ModelSettings.setAPIKey(apiKey, providerID: provider.id)
            SpeechSettings.setModel(modelID, for: provider)
            SpeechSettings.setBaseURL(baseURL, for: provider)
            await model.applySpeechSettings()
        }
    }
}

// MARK: - Checks

/// The screen and speech checks: on this Mac (d1-2B), a cloud vision model, or off.
struct ChecksChoice: View {
    let model: AppModel
    @State private var backend = ChecksSettings.backend
    @State private var setup = ModelSetup(slot: .checks)

    private var detail: String {
        switch backend {
        case .local: "Liquid AI d1-2B on this Mac checks each screen change in about 0.4 s: dialogs, loading, errors, whether a step worked."
        case .cloud: "A cloud vision model answers the same checks (about 1 s each); screen changes are sent to it."
        case .off: "No checks: Parachute relies on the accessibility tree and the main model alone."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ChoiceHeader(symbol: "eye", tint: .indigo, title: "Screen checks", detail: detail) {
                Picker("Screen checks", selection: $backend) {
                    Text("On this Mac").tag(Backend.local)
                    Text("Cloud").tag(Backend.cloud)
                    Text("Off").tag(Backend.off)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            switch backend {
            case .local:
                HStack {
                    Text(LocalModels.isBundled(.checks) ? "Included with Parachute" : LocalModels.downloadSize(.checks))
                        .font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    LocalModelStatus(kind: .checks)
                }
            case .cloud:
                FieldRow(label: "Provider") { ProviderPicker(setup: setup) }
                if setup.provider.isCustom {
                    FieldRow(label: "Endpoint") {
                        TextField("Endpoint", text: $setup.baseURL, prompt: Text("http://localhost:1234/v1")).textFieldStyle(.roundedBorder)
                    }
                }
                if setup.provider.needsKey || setup.provider.isCustom {
                    FieldRow(label: "API key") {
                        SecureField("API key", text: $setup.apiKey, prompt: Text(setup.provider.needsKey ? "Paste your key" : "Optional")).textFieldStyle(.roundedBorder)
                    }
                }
                FieldRow(label: "Model") {
                    HStack {
                        ModelPicker(setup: setup)
                        Spacer(minLength: 8)
                        SetupStatusView(status: setup.status, textOnly: setup.vision == false).font(.caption)
                    }
                }
            case .off:
                EmptyView()
            }
        }
        .onChange(of: backend) {
            ChecksSettings.backend = backend
            Task { await model.configureChecks() }
        }
        .task(id: setup.listKey) { await setup.loadEndpointModels() }
        .task(id: setup.verifyKey) {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, backend == .cloud else { return }
            await setup.verify()
            if setup.canSave {
                setup.save()
                await model.configureChecks()
            }
        }
    }
}

// MARK: - Settings tab

struct VoiceSettingsTab: View {
    let model: AppModel
    @AppStorage(Defaults.Key.speakReplies.rawValue) private var speakReplies = false

    var body: some View {
        Form {
            Section {
                SpeechChoice(model: model).padding(.vertical, 4)
                Toggle("Speak answers aloud", isOn: $speakReplies)
            }
            Section("What leaves your Mac") {
                DisclosureView()
            }
            Section {
                ChecksChoice(model: model).padding(.vertical, 4)
            } footer: {
                if !LocalModels.isBundled(.speech) || !LocalModels.isBundled(.checks) {
                    Text("Downloaded models are stored in ~/Library/Application Support/Parachute.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { LocalModels.shared.refresh() }
    }
}
