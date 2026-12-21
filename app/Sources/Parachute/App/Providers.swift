import AppKit
import Foundation
import ParachuteCore

/// A model from the models.dev catalog, or from a custom endpoint's own list.
struct CatalogModel: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var vision: Bool? = nil
    var tools: Bool? = nil
    var reasoning = false
    var context: Int? = nil
    /// USD per million tokens.
    var inputCost: Double? = nil
    var outputCost: Double? = nil
    var deprecated = false
    var released = ""

    /// The lab behind a routed model ("anthropic/claude-…" on OpenRouter), for its logo.
    var lab: String? {
        if id.hasPrefix("accounts/fireworks/") {
            return id.split(separator: "/").last?.hasPrefix("deepseek-") == true ? "deepseek" : nil
        }
        guard id.contains("/"), let first = id.split(separator: "/").first else { return nil }
        return String(first).trimmingCharacters(in: CharacterSet(charactersIn: "~"))
    }
    /// Takes images and calls tools: can drive a computer.
    var usable: Bool { vision != false && tools != false }
}

/// All providers speak the OpenAI chat-completions protocol. Direct DeepSeek also supports file IDs.
struct Provider: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let baseURL: String
    var env: [String] = []
    var doc: URL? = nil
    var models: [CatalogModel] = []

    static func == (a: Provider, b: Provider) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    var dialect: Dialect { id == "deepseek" ? .deepseek : .openAI }
    var isCustom: Bool { id == "custom" }
    var isLocal: Bool { baseURL.contains("localhost") || baseURL.contains("127.0.0.1") }
    var needsKey: Bool { !isCustom && !isLocal }
    var keyURL: URL? { Self.keyPages[id].flatMap(URL.init(string:)) ?? doc }
    /// models.dev logo id.
    var logo: String? { isCustom ? nil : id }

    var blurb: String {
        switch id {
        case "deepseek": "Connect directly to DeepSeek. Parachute can reuse uploaded screen images across turns."
        case "fireworks-ai": "Nexus Auto chooses a model each turn. Select DeepSeek V4.1 Flash 1214 to pin the model if your account allows it."
        case "openrouter": "Hundreds of models from many labs with one key."
        case "custom": "Any OpenAI-compatible endpoint: LM Studio, Ollama, vLLM or your own gateway."
        default: isLocal ? "Runs on this Mac." : "Uses your \(name) API key."
        }
    }

    static let custom = Provider(id: "custom", name: "Custom endpoint", baseURL: "http://localhost:1234/v1")

    static let deepseek = Provider(id: "deepseek", name: "DeepSeek", baseURL: LLMConfig.defaultBaseURL.absoluteString,
                                   env: ["DEEPSEEK_API_KEY"], models: [
        CatalogModel(id: LLMConfig.defaultModel, name: "DeepSeek V4.1 Flash 1214", vision: true, tools: true, reasoning: true)
    ])
    static let fireworksFlash = "accounts/fireworks/models/deepseek-v4p1-flash-1214"
    static let fireworksUltra = "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast"
    // Keep the models.dev ID so existing Keychain items and saved model choices keep working.
    static let fireworks = Provider(id: "fireworks-ai", name: "Fireworks (Nexus)", baseURL: "https://api.fireworks.ai/inference/v1",
                                    env: ["FIREWORKS_API_KEY"], doc: URL(string: "https://docs.fireworks.ai/nexus"), models: [
        CatalogModel(id: "auto", name: "Nexus Auto", tools: true),
        CatalogModel(id: fireworksFlash, name: "DeepSeek V4.1 Flash 1214", vision: true, tools: true, reasoning: true, context: 1_048_576),
        CatalogModel(id: fireworksUltra, name: "DeepSeek V4.1 Flash 1214 Ultra-fast", vision: true, tools: true, reasoning: true, context: 1_048_576)
    ])

    /// Keep Auto and the pinned 1214 routes available even when the catalog is incomplete.
    /// The catalog supplies extra models and prices, never the endpoint for this API key.
    static func fireworksCatalog(_ models: [CatalogModel]) -> Provider {
        var provider = fireworks
        let pinned = Set(provider.models.map(\.id))
        provider.models = provider.models.map { entry in models.first { $0.id == entry.id } ?? entry }
        provider.models += models.filter { !pinned.contains($0.id) }
        return provider
    }

    /// Before the catalog has loaded (first launch offline).
    static let fallback: [Provider] = [
        deepseek, fireworks,
        Provider(id: "openrouter", name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", env: ["OPENROUTER_API_KEY"]),
        Provider(id: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1", env: ["OPENAI_API_KEY"]),
    ]

    /// OpenAI-compatible endpoints of providers models.dev lists without one (it targets their
    /// native SDKs).
    static let knownEndpoints: [String: String] = [
        "openai": "https://api.openai.com/v1",
        "anthropic": "https://api.anthropic.com/v1",
        "google": "https://generativelanguage.googleapis.com/v1beta/openai",
        "xai": "https://api.x.ai/v1",
        "mistral": "https://api.mistral.ai/v1",
        "groq": "https://api.groq.com/openai/v1",
        "cerebras": "https://api.cerebras.ai/v1",
        "togetherai": "https://api.together.xyz/v1",
        "deepinfra": "https://api.deepinfra.com/v1/openai",
        "venice": "https://api.venice.ai/api/v1",
    ]

    static let keyPages: [String: String] = [
        "deepseek": "https://platform.deepseek.com/api_keys",
        "fireworks-ai": "https://nexus.fireworks.ai",
        "openrouter": "https://openrouter.ai/keys",
        "openai": "https://platform.openai.com/api-keys",
        "anthropic": "https://console.anthropic.com/settings/keys",
        "google": "https://aistudio.google.com/apikey",
        "xai": "https://console.x.ai",
        "mistral": "https://console.mistral.ai/api-keys",
        "groq": "https://console.groq.com/keys",
    ]

    /// Shown first, in this order; the rest alphabetically.
    static let featured = ["deepseek", "fireworks-ai", "openrouter", "openai", "anthropic", "google", "xai", "mistral"]
}

// MARK: - Catalog

/// Providers and models from https://models.dev, cached on disk for half a day. Only providers
/// reachable over the OpenAI protocol, and only models that take images and call tools.
@MainActor @Observable
final class ModelCatalog {
    static let shared = ModelCatalog()

    private(set) var providers: [Provider] = Provider.fallback
    private(set) var loading = false
    @ObservationIgnored private var started = false

    private static let source = URL(string: "https://models.dev/api.json")!
    private static var cacheFile: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Parachute", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("models.dev.json")
    }

    func provider(_ id: String) -> Provider? {
        id == "custom" ? .custom : providers.first { $0.id == id }
    }

    /// Loads the cached catalog, then refreshes it from the web when it is old.
    func load() {
        guard !started else { return }
        started = true
        loading = true
        Task {
            let file = Self.cacheFile
            let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? .infinity
            if let data = try? Data(contentsOf: file), let parsed = await Self.parse(data), !parsed.isEmpty {
                providers = parsed
            }
            if age > 12 * 3600 {
                if let (data, response) = try? await URLSession.shared.data(from: Self.source),
                   (response as? HTTPURLResponse)?.statusCode == 200,
                   let parsed = await Self.parse(data), !parsed.isEmpty {
                    providers = parsed
                    try? data.write(to: file, options: .atomic)
                } else {
                    started = false // try again next time
                }
            }
            loading = false
        }
    }

    nonisolated private static func parse(_ data: Data) async -> [Provider]? {
        await Task.detached(priority: .utility) { () -> [Provider]? in
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return nil }
            var out: [Provider] = []
            var fireworks: [CatalogModel] = []
            for (key, p) in root {
                let id = p["id"] as? String ?? key
                guard let models = p["models"] as? [String: [String: Any]] else { continue }
                let list = models.values.compactMap(model).filter { $0.usable && !$0.deprecated }
                    .sorted { $0.released != $1.released ? $0.released > $1.released : $0.name < $1.name }
                if id == Provider.fireworks.id { fireworks = list; continue }
                guard !list.isEmpty, let base = (p["api"] as? String) ?? Provider.knownEndpoints[id] else { continue }
                out.append(Provider(id: id, name: p["name"] as? String ?? id, baseURL: base,
                                    env: p["env"] as? [String] ?? [],
                                    doc: (p["doc"] as? String).flatMap(URL.init(string:)), models: list))
            }
            guard !out.isEmpty || !fireworks.isEmpty else { return nil }
            out.append(Provider.fireworksCatalog(fireworks))
            return out.sorted { a, b in
                let ia = Provider.featured.firstIndex(of: a.id) ?? .max, ib = Provider.featured.firstIndex(of: b.id) ?? .max
                return ia != ib ? ia < ib : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }.value
    }

    nonisolated private static func model(_ m: [String: Any]) -> CatalogModel? {
        guard let id = m["id"] as? String else { return nil }
        let inputs = (m["modalities"] as? [String: Any])?["input"] as? [String] ?? []
        let cost = m["cost"] as? [String: Any]
        return CatalogModel(
            id: id, name: m["name"] as? String ?? id,
            vision: inputs.contains("image") || (m["attachment"] as? Bool ?? false),
            tools: m["tool_call"] as? Bool ?? false,
            reasoning: m["reasoning"] as? Bool ?? false,
            context: (m["limit"] as? [String: Any])?["context"] as? Int,
            inputCost: (cost?["input"] as? NSNumber)?.doubleValue,
            outputCost: (cost?["output"] as? NSNumber)?.doubleValue,
            deprecated: (m["status"] as? String) == "deprecated",
            released: m["release_date"] as? String ?? "")
    }
}

/// Provider and lab logos from models.dev (SVG, drawn in the text colour), cached on disk.
@MainActor
final class LogoCache {
    static let shared = LogoCache()
    private var images: [String: NSImage] = [:]
    private var pending: [String: Task<NSImage?, Never>] = [:]

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Parachute/logos", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func cached(_ id: String) -> NSImage? { images[id] }

    func image(_ id: String) async -> NSImage? {
        if let i = images[id] { return i }
        if let task = pending[id] { return await task.value }
        let task = Task<NSImage?, Never> {
            let file = Self.dir.appendingPathComponent("\(id).svg")
            var data = try? Data(contentsOf: file)
            if data == nil, let url = URL(string: "https://models.dev/logos/\(id).svg"),
               let (d, r) = try? await URLSession.shared.data(from: url), (r as? HTTPURLResponse)?.statusCode == 200 {
                data = d
                try? d.write(to: file, options: .atomic)
            }
            guard let data, let image = NSImage(data: data) else { return nil }
            image.isTemplate = true
            return image
        }
        pending[id] = task
        let image = await task.value
        pending[id] = nil
        if let image { images[id] = image }
        return image
    }
}

// MARK: - Settings

/// Which model a setting is for: the agent's decisions, or the screen and speech checks when they
/// run in the cloud.
enum ModelSlot: String, Sendable {
    case agent, checks
    var prefix: String { self == .agent ? "" : "checks." }
}

/// The chosen provider and model per slot. Choices live in UserDefaults; API keys in the Keychain,
/// one per provider, shared by every slot (and by cloud speech).
@MainActor
enum ModelSettings {
    private static var defaults: UserDefaults { .standard }

    static func providerID(_ slot: ModelSlot = .agent) -> String {
        if slot == .agent, let id = devOverride("PARACHUTE_PROVIDER") { return id }
        return defaults.string(forKey: slot.prefix + "provider") ?? (slot == .agent ? "deepseek" : providerID(.agent))
    }

    /// Development builds (PARACHUTE_DEV) can pick the agent's provider and model per launch, for
    /// comparing models without touching the saved settings.
    private static func devOverride(_ name: String) -> String? {
        let e = ProcessInfo.processInfo.environment
        guard e["PARACHUTE_DEV"] != nil, let v = e[name], !v.isEmpty else { return nil }
        return v
    }

    /// The chosen provider; works before the catalog loads from what was saved with it.
    static func provider(_ slot: ModelSlot = .agent) -> Provider {
        let id = providerID(slot)
        if let p = ModelCatalog.shared.provider(id) { return p }
        return Provider(id: id, name: defaults.string(forKey: "providerName.\(id)") ?? id,
                        baseURL: defaults.string(forKey: slot.prefix + "baseURL.\(id)") ?? defaults.string(forKey: "baseURL.\(id)") ?? "")
    }

    static var provider: Provider { provider(.agent) }

    static func model(for p: Provider, slot: ModelSlot = .agent) -> String {
        if slot == .agent, let m = devOverride("PARACHUTE_MODEL") { return m }
        if let m = defaults.string(forKey: slot.prefix + "model.\(p.id)"), !m.isEmpty { return m }
        if slot == .agent, p.id == "deepseek", let legacy = defaults.string(forKey: "model"), !legacy.isEmpty { return legacy }
        if slot == .checks, let m = defaults.string(forKey: "model.\(p.id)"), !m.isEmpty { return m }
        return p.models.first?.id ?? ""
    }

    static func baseURL(for p: Provider, slot: ModelSlot = .agent) -> String {
        let saved = defaults.string(forKey: slot.prefix + "baseURL.\(p.id)") ?? defaults.string(forKey: "baseURL.\(p.id)")
        if p.isCustom || p.baseURL.isEmpty { return saved ?? p.baseURL }
        return p.baseURL
    }

    static func keychainItem(providerID id: String) -> String { id == "deepseek" ? "deepseek" : "apikey.\(id)" }

    static func apiKey(providerID id: String, env: [String] = []) -> String {
        if let k = Keychain.get(keychainItem(providerID: id)), !k.isEmpty { return k }
        let e = ProcessInfo.processInfo.environment
        return (env + [id.uppercased() + "_API_KEY"]).lazy.compactMap { e[$0] }.first { !$0.isEmpty } ?? ""
    }

    static func setAPIKey(_ key: String, providerID id: String) {
        Keychain.set(keychainItem(providerID: id), key.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func apiKey(for p: Provider) -> String { apiKey(providerID: p.id, env: p.env) }

    /// The chosen model sees images: what the check found when it was saved, else the catalog.
    static func vision(for p: Provider, slot: ModelSlot = .agent) -> Bool {
        if let v = defaults.object(forKey: slot.prefix + "vision.\(p.id)") as? Bool { return v }
        let m = model(for: p, slot: slot)
        return p.models.first { $0.id == m }?.vision ?? true
    }

    static func save(provider p: Provider, apiKey: String, model: String, baseURL: String, vision: Bool?, slot: ModelSlot = .agent) {
        let k = slot.prefix
        if let vision { defaults.set(vision, forKey: k + "vision.\(p.id)") } else { defaults.removeObject(forKey: k + "vision.\(p.id)") }
        defaults.set(p.id, forKey: k + "provider")
        defaults.set(p.name, forKey: "providerName.\(p.id)")
        defaults.set(baseURL.trimmingCharacters(in: .whitespaces), forKey: k + "baseURL.\(p.id)")
        defaults.set(model.trimmingCharacters(in: .whitespaces), forKey: k + "model.\(p.id)")
        setAPIKey(apiKey, providerID: p.id)
    }

    static var thinking: Thinking {
        Thinking(rawValue: Defaults.string(.thinking) ?? "off") ?? .off
    }

    /// Everything the LLM client needs for a provider (the slot's current one by default).
    static func llmConfig(for p: Provider? = nil, model: String? = nil, apiKey: String? = nil, baseURL: String? = nil, slot: ModelSlot = .agent) -> LLMConfig {
        let p = p ?? provider(slot)
        var c = LLMConfig(apiKey: apiKey ?? self.apiKey(for: p),
                          baseURL: URL(string: baseURL ?? self.baseURL(for: p, slot: slot)) ?? LLMConfig.defaultBaseURL,
                          model: model ?? self.model(for: p, slot: slot), thinking: slot == .agent ? thinking : .off)
        c.dialect = p.dialect
        c.supportsImages = model == nil ? vision(for: p, slot: slot) : true
        // Local reasoning models (Ollama, LM Studio) and Fireworks' DeepSeek think by default;
        // Parachute needs speed.
        if p.isCustom || p.isLocal || p.id == "fireworks-ai" { c.reasoningOff = "none" }
        if p.id == "openrouter" {
            c.extraHeaders = ["HTTP-Referer": "https://github.com/yiss/parachute", "X-Title": "Parachute"]
        }
        return c
    }

    /// A model and an endpoint are chosen and, where the provider needs one, there is a key.
    static func isConfigured(_ slot: ModelSlot = .agent) -> Bool {
        let p = provider(slot)
        return !model(for: p, slot: slot).isEmpty && !baseURL(for: p, slot: slot).isEmpty && (!p.needsKey || !apiKey(for: p).isEmpty)
    }

    static var isConfigured: Bool { isConfigured(.agent) }
}
