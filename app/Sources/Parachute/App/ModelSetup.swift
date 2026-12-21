import ParachuteCore
import SwiftUI

/// Editing state for the provider, key and model, shared by onboarding and Settings. Nothing is
/// stored until `save()`.
@MainActor @Observable
final class ModelSetup {
    enum Status: Equatable { case idle, checking, connected, failed(String) }

    private(set) var provider: Provider
    var apiKey: String
    var modelID: String
    var baseURL: String
    /// A custom endpoint's own model list.
    private(set) var endpointModels: [CatalogModel] = []
    private(set) var loadingModels = false
    private(set) var status: Status = .idle
    /// Whether the model takes images: from the catalog, or tested on custom endpoints.
    private(set) var vision: Bool?

    let slot: ModelSlot

    init(slot: ModelSlot = .agent) {
        self.slot = slot
        let p = ModelSettings.provider(slot)
        provider = p
        apiKey = ModelSettings.apiKey(for: p)
        modelID = ModelSettings.model(for: p, slot: slot)
        baseURL = ModelSettings.baseURL(for: p, slot: slot)
        ModelCatalog.shared.load()
    }

    var providers: [Provider] { ModelCatalog.shared.providers + [.custom] }

    /// The catalog's latest entry for the provider (it may load after the setup opened).
    private var current: Provider { ModelCatalog.shared.provider(provider.id) ?? provider }

    var models: [CatalogModel] { provider.isCustom ? endpointModels : current.models }

    var model: CatalogModel? { models.first { $0.id == modelID } }

    func select(_ p: Provider) {
        guard p != provider else { return }
        provider = p
        apiKey = ModelSettings.apiKey(for: p)
        modelID = ModelSettings.model(for: p, slot: slot)
        baseURL = ModelSettings.baseURL(for: p, slot: slot)
        endpointModels = []
        status = .idle
        vision = nil
    }

    var canSave: Bool { !modelID.isEmpty && !baseURL.isEmpty && (!provider.needsKey || !apiKey.isEmpty) }

    /// Changes when a custom endpoint's model list should be fetched again.
    var listKey: String { provider.id + "|" + baseURL + "|" + (apiKey.isEmpty ? "" : "key") }
    /// Changes when the connection should be checked again.
    var verifyKey: String { provider.id + "|" + baseURL + "|" + apiKey + "|" + modelID }

    private func config() -> LLMConfig {
        ModelSettings.llmConfig(for: current, model: modelID, apiKey: apiKey, baseURL: baseURL, slot: slot)
    }

    /// Custom endpoints list their own models (`GET /models`).
    func loadEndpointModels() async {
        guard provider.isCustom else { return }
        loadingModels = true
        defer { loadingModels = false }
        let list = (try? await LLM(config: config()).listModels()) ?? []
        guard !Task.isCancelled else { return }
        endpointModels = list.map { CatalogModel(id: $0.id, name: $0.name, vision: $0.vision, tools: $0.tools, context: $0.contextLength) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// A one-token request with the current key and model.
    func verify() async {
        guard canSave else { status = .idle; return }
        status = .checking
        do {
            let llm = LLM(config: config())
            try await llm.ping()
            // The catalog says whether a listed model sees images; anything else is tested.
            let seen: Bool = if let v = model?.vision { v } else { try await llm.acceptsImages() }
            if !Task.isCancelled { vision = seen; status = .connected }
        } catch {
            if !Task.isCancelled { status = .failed(Self.explain(error, provider: provider, modelID: modelID)) }
        }
    }

    func save() {
        ModelSettings.save(provider: current, apiKey: apiKey, model: modelID, baseURL: baseURL, vision: vision, slot: slot)
    }

    static func explain(_ error: Error, provider: Provider? = nil, modelID: String = "") -> String {
        if case let LLMError.api(status, body) = error {
            if status == 403, provider == .fireworks, modelID != "auto" {
                return "Fireworks denied access to this model. Check your plan or select Nexus Auto."
            }
            switch status {
            case 401, 403: return "The key was rejected"
            case 402: return "No credit left on this account"
            case 404: return "Unknown model or endpoint"
            case 429: return "Rate limited, try again shortly"
            default: return "Error \(status): " + String(body.prefix(80))
            }
        }
        return "Couldn’t reach the provider"
    }
}

// MARK: - Logos

/// A provider's or lab's logo from models.dev, in the text colour.
struct ProviderLogo: View {
    let id: String?
    var size: CGFloat = 16
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().renderingMode(.template).interpolation(.high)
            } else {
                Image(systemName: id == nil ? "server.rack" : "circle.dashed")
                    .resizable().scaledToFit().padding(size * 0.08)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .task(id: id) {
            guard let id else { image = nil; return }
            image = LogoCache.shared.cached(id)
            if image == nil { image = await LogoCache.shared.image(id) }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Filterable dropdown

/// A pop-up button whose menu can be filtered by typing; ↑ ↓ and Return work as in a menu.
struct FilterDropdown<Item: Identifiable & Hashable>: View where Item.ID == String {
    let items: [Item]
    let selection: String?
    let prompt: String
    var loading = false
    var empty = "No matches"
    /// Offers "Use “typed text”" when nothing matches exactly.
    var custom: ((String) -> Void)? = nil
    let text: (Item) -> String
    let label: AnyView
    let row: (Item, _ highlighted: Bool) -> AnyView
    let choose: (Item) -> Void
    /// Opens on appear (window captures).
    var startOpen = false

    @State private var open = false
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool

    var body: some View {
        Button {
            query = ""
            highlighted = selection
            open.toggle()
        } label: {
            HStack(spacing: 6) {
                label
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $open, arrowEdge: .bottom) { menu }
        .task {
            guard startOpen else { return }
            try? await Task.sleep(for: .milliseconds(500))
            highlighted = selection
            open = true
        }
    }

    private var filtered: [Item] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return items }
        let words = q.split(separator: " ")
        return items.filter { item in
            let hay = (text(item) + " " + item.id).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    private var typed: String { query.trimmingCharacters(in: .whitespaces) }

    private var menu: some View {
        let list = filtered
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { submit(list) }
                    .onKeyPress(.downArrow) { move(1, in: list); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: list); return .handled }
                if loading { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        if let custom, !typed.isEmpty, !items.contains(where: { $0.id == typed }) {
                            Button { custom(typed); open = false } label: {
                                Label("Use “\(typed)”", systemImage: "plus.circle")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8).padding(.vertical, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(list) { item in
                            let on = item.id == highlighted
                            Button { pick(item) } label: {
                                row(item, on)
                                    .padding(.horizontal, 8).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                                    .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear),
                                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { if $0 { highlighted = item.id } }
                            .id(item.id)
                        }
                        if list.isEmpty && (custom == nil || typed.isEmpty) {
                            Text(loading ? "Loading…" : empty)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 18)
                        }
                    }
                    .padding(6)
                }
                .onAppear { if let selection { proxy.scrollTo(selection, anchor: .center) } }
                .onChange(of: highlighted) { if let h = highlighted { proxy.scrollTo(h) } }
            }
        }
        .frame(width: 400, height: 380)
        .onAppear { searchFocused = true }
    }

    private func move(_ delta: Int, in list: [Item]) {
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == highlighted } ?? (delta > 0 ? -1 : list.count)
        highlighted = list[min(max(i + delta, 0), list.count - 1)].id
    }

    private func submit(_ list: [Item]) {
        if let h = highlighted, let item = list.first(where: { $0.id == h }) {
            pick(item)
        } else if let first = list.first {
            pick(first)
        } else if let custom, !typed.isEmpty {
            custom(typed)
            open = false
        }
    }

    private func pick(_ item: Item) {
        choose(item)
        open = false
    }
}

struct ProviderPicker: View {
    @Bindable var setup: ModelSetup
    var startOpen = false

    var body: some View {
        FilterDropdown(
            items: setup.providers, selection: setup.provider.id, prompt: "Search providers",
            loading: ModelCatalog.shared.loading,
            text: { $0.name },
            label: AnyView(HStack(spacing: 7) {
                ProviderLogo(id: setup.provider.logo)
                Text(setup.provider.name).lineLimit(1)
            }),
            row: { p, on in
                AnyView(HStack(spacing: 9) {
                    ProviderLogo(id: p.logo)
                    Text(p.name).lineLimit(1)
                    if p.id == "deepseek" {
                        Text("Recommended").font(.caption).foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    }
                    Spacer(minLength: 8)
                    if !p.isCustom {
                        Text("\(p.models.count)").font(.caption).monospacedDigit()
                            .foregroundStyle(on ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
                    }
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                        .opacity(p.id == setup.provider.id ? 1 : 0)
                })
            },
            choose: { p in withAnimation(.smooth(duration: 0.2)) { setup.select(p) } },
            startOpen: startOpen)
    }
}

struct ModelPicker: View {
    @Bindable var setup: ModelSetup
    var startOpen = false

    var body: some View {
        FilterDropdown(
            items: setup.models, selection: setup.modelID.isEmpty ? nil : setup.modelID, prompt: "Search or type a model id",
            loading: setup.loadingModels || ModelCatalog.shared.loading,
            empty: setup.provider.isCustom ? "Type the id of the model to use." : "No models that see images and use tools.",
            custom: { setup.modelID = $0 },
            text: { $0.name },
            label: AnyView(HStack(spacing: 7) {
                if !setup.modelID.isEmpty { ProviderLogo(id: setup.model?.lab ?? setup.provider.logo) }
                Text(setup.modelID.isEmpty ? "Choose a model" : (setup.model?.name ?? setup.modelID))
                    .foregroundStyle(setup.modelID.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
            }),
            row: { m, on in AnyView(ModelRow(model: m, fallbackLogo: setup.provider.logo, selected: m.id == setup.modelID, highlighted: on)) },
            choose: { setup.modelID = $0.id },
            startOpen: startOpen)
        .onChange(of: setup.models.first?.id) {
            // The catalog arrived after this provider was chosen: preselect its newest model.
            if setup.modelID.isEmpty, let first = setup.models.first { setup.modelID = first.id }
        }
    }
}

private struct ModelRow: View {
    let model: CatalogModel
    let fallbackLogo: String?
    let selected: Bool
    let highlighted: Bool

    var body: some View {
        let secondary = highlighted ? AnyShapeStyle(.white.opacity(0.75)) : AnyShapeStyle(.secondary)
        HStack(spacing: 9) {
            ProviderLogo(id: model.lab ?? fallbackLogo)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.name).lineLimit(1)
                Text(model.id).font(.caption).foregroundStyle(secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                if let c = model.context { Text(Self.tokens(c)).font(.caption).monospacedDigit() }
                if let i = model.inputCost, let o = model.outputCost {
                    Text(i == 0 && o == 0 ? "Free" : "$\(Self.price(i)) · $\(Self.price(o))").font(.caption).monospacedDigit()
                }
            }
            .foregroundStyle(secondary)
            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).opacity(selected ? 1 : 0)
        }
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? "\(n / 1_000_000)M" : "\(n / 1000)K"
    }

    static func price(_ p: Double) -> String {
        p >= 10 ? String(format: "%.0f", p) : p >= 1 ? String(format: "%.1f", p) : String(format: "%.2f", p)
    }
}

/// "Checking…", "Connected" or why it failed.
struct SetupStatusView: View {
    let status: ModelSetup.Status
    var textOnly = false

    var body: some View {
        switch status {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking…").foregroundStyle(.secondary)
            }
        case .connected:
            Label(textOnly ? "Connected · text only" : "Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help(textOnly ? "This model can’t see images: Parachute works from the accessibility tree and on-device screen readings." : "")
        case let .failed(why):
            Label(why, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
    }
}

// MARK: - Settings tab

struct ModelSettingsTab: View {
    let model: AppModel
    @State private var setup = ModelSetup()
    @State private var saved = false
    @AppStorage(Defaults.Key.thinking.rawValue) private var thinking = "off"

    var body: some View {
        Form {
            Section {
                LabeledContent("Provider") { ProviderPicker(setup: setup) }
                if setup.provider.isCustom {
                    TextField("Endpoint", text: $setup.baseURL, prompt: Text("http://localhost:1234/v1"))
                }
                if setup.provider.needsKey || setup.provider.isCustom {
                    SecureField("API key", text: $setup.apiKey, prompt: Text(setup.provider.needsKey ? "Required" : "Optional"))
                }
                LabeledContent("Model") { ModelPicker(setup: setup) }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(setup.provider.blurb)
                    if setup.provider.needsKey, let url = setup.provider.keyURL { Link("Get a \(setup.provider.name) API key", destination: url) }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Section {
                Picker("Thinking", selection: $thinking) {
                    Text("Off").tag("off"); Text("Low").tag("low"); Text("High").tag("high")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Off is fastest. Providers and models come from models.dev; only models that see images and use tools are listed.")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    if saved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { SetupStatusView(status: setup.status, textOnly: setup.vision == false) }
                    Spacer()
                    Button("Save") {
                        setup.save()
                        model.applyModelSettings()
                        saved = true
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!setup.canSave)
                }
            } footer: {
                Text("Keys are stored in your Keychain.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: setup.listKey) { await setup.loadEndpointModels() }
        .task(id: setup.verifyKey) {
            saved = false
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await setup.verify() }
        }
    }
}
