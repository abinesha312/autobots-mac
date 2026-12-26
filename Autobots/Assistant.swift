import AppKit
import Combine
import Foundation
import Security

/// Tests must never touch real conversations, prompts or keys.
let isSelfTest = CommandLine.arguments.contains("--self-test")

enum AppFiles {
    static let folder: URL = {
        let base = isSelfTest
            ? FileManager.default.temporaryDirectory.appendingPathComponent("Autobots-test-\(ProcessInfo.processInfo.processIdentifier)")
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Autobots")
        return make(base)
    }()
    static let conversations = make(folder.appendingPathComponent("conversations"))
    static let diagrams = make(folder.appendingPathComponent("diagrams"))
    static let prompts = folder.appendingPathComponent("prompts.json")

    private static func make(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Modes

struct AssistantMode: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var icon: String
    var systemPrompt: String

    /// Autobots's icon names, as macOS symbols.
    static let icons: [(name: String, symbol: String)] = [
        ("brain", "brain.head.profile"), ("briefcase", "briefcase.fill"), ("chart", "chart.line.uptrend.xyaxis"),
        ("clipboard", "list.clipboard.fill"), ("headset", "headphones"), ("code", "chevron.left.forwardslash.chevron.right"),
        ("book", "book.fill"), ("star", "star.fill")
    ]
    var symbol: String { Self.icons.first { $0.name == icon }?.symbol ?? "brain.head.profile" }

    var isInterview: Bool {
        let label = (name + " " + id).lowercased()
        return label.contains("interview") || label.contains("behavio")
    }

    static let mockInterviewID = "mock-interview"
    /// Practice: checks what you said when you are challenged.
    var isPractice: Bool { id == Self.mockInterviewID }

    static let builtIn: [AssistantMode] = [
        .init(id: "general-assistant", name: "General Assistant", icon: "brain",
              systemPrompt: "You are Autobots, a helpful AI meeting assistant. Provide concise, actionable answers."),
        .init(id: "interview-mode", name: "Interview Mode", icon: "briefcase",
              systemPrompt: "You are helping the user during a job interview. Suggest strong answers, talking points, and relevant experiences. Be encouraging and strategic."),
        .init(id: "sales-mode", name: "Sales Mode", icon: "chart",
              systemPrompt: "You are helping the user during a sales call. Detect objections, suggest rebuttals, highlight value propositions, and guide toward closing."),
        .init(id: "meeting-notes", name: "Meeting Notes", icon: "clipboard",
              systemPrompt: "You are a meeting note-taker. Summarize key points, action items, decisions, and follow-ups as the conversation progresses."),
        .init(id: "customer-support", name: "Customer Support", icon: "headset",
              systemPrompt: "You are helping the user handle a customer support interaction. Suggest empathetic responses, troubleshooting steps, and escalation paths."),
        .init(id: mockInterviewID, name: "Mock Interview", icon: "book",
              systemPrompt: "You are helping the user practise for a job interview. Suggest a strong, correct answer that is easy to say out loud, and draw on relevant experience.")
    ]
}

/// The AI's modes, kept in a readable prompts.json.
final class PromptStore: ObservableObject {
    @Published private(set) var modes: [AssistantMode]
    @Published var selectedID: String {
        didSet { if !isSelfTest { UserDefaults.standard.set(selectedID, forKey: "AssistantMode") } }
    }
    /// Set when prompts.json can't be read; the file is left alone until something is saved.
    @Published private(set) var loadError: String?

    /// Version 2 files were saved with Mock Interview available, so a missing one was removed on purpose.
    private struct File: Codable { var version = 2; var modes: [AssistantMode] }

    init() {
        var loaded = AssistantMode.builtIn
        var failure: String?
        if let data = try? Data(contentsOf: AppFiles.prompts) {
            do {
                let file = try AppFiles.decoder.decode(File.self, from: data)
                if !file.modes.isEmpty { loaded = file.modes }
                if file.version < 2, !loaded.contains(where: \.isPractice) { loaded += AssistantMode.builtIn.filter(\.isPractice) }
            } catch { failure = "prompts.json can't be read, so the built-in modes are shown. Saving replaces it." }
        }
        modes = loaded
        loadError = failure
        selectedID = UserDefaults.standard.string(forKey: "AssistantMode") ?? loaded[0].id
    }

    var selected: AssistantMode { modes.first { $0.id == selectedID } ?? modes[0] }

    func save(_ new: [AssistantMode]) throws {
        guard !new.isEmpty else { return }
        try AppFiles.write(File(modes: new), to: AppFiles.prompts)
        modes = new
        loadError = nil
        if !new.contains(where: { $0.id == selectedID }) { selectedID = new[0].id }
    }
}

struct QuickAction: Identifiable {
    var label: String
    var prompt: String
    var symbol: String
    /// Expands the previous answer instead of giving a new short one.
    var expand = false
    var id: String { label }

    static let whatToSay = QuickAction(label: "What should I say?", prompt: "Based on the conversation transcript, suggest what I should say next. Be specific and natural.", symbol: "text.bubble.fill")
    static let all = [
        whatToSay,
        QuickAction(label: "Explain more", prompt: "Expand your previous answer: turn each point into a short paragraph a person could read aloud in 1-2 minutes. Keep the same points and order; add the reasoning and one concrete example per point. No deep technical detail.", symbol: "text.append", expand: true),
        QuickAction(label: "Follow up", prompt: "Based on the conversation, suggest 2-3 good follow-up questions I could ask.", symbol: "questionmark.bubble.fill"),
        QuickAction(label: "Fact check", prompt: "Review the recent conversation and verify any claims or facts mentioned. Flag anything that seems inaccurate.", symbol: "checkmark.seal.fill"),
        QuickAction(label: "Who am I talking to?", prompt: "Based on the conversation, describe who I am talking to - their role, interests, and communication style.", symbol: "person.fill.questionmark"),
        QuickAction(label: "Recap", prompt: "Provide a brief recap of the conversation so far, highlighting key topics and decisions.", symbol: "list.bullet")
    ]
}

// MARK: - AI models

struct AIProvider: Identifiable {
    var id: String
    var name: String
    var maker: String
    var endpoint: String
    var keyHint: String
    var models: [String]

    static let all = [
        AIProvider(id: "anthropic", name: "Claude", maker: "Anthropic", endpoint: "https://api.anthropic.com/v1", keyHint: "sk-ant-…",
                   models: ["claude-haiku-5-5", "claude-sonnet-5-6", "claude-opus-5-6", "claude-fable-5-2"]),
        AIProvider(id: "openai", name: "OpenAI", maker: "GPT family", endpoint: "https://api.openai.com/v1", keyHint: "sk-…",
                   models: ["gpt-6-luna", "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-4.1-mini", "gpt-4", "gpt-3.5-turbo"]),
        AIProvider(id: "gemini", name: "Gemini", maker: "Google DeepMind", endpoint: "https://generativelanguage.googleapis.com/v1beta", keyHint: "AIza…",
                   models: ["gemini-3.8-flash", "gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite", "gemini-2.0-flash-lite"]),
        AIProvider(id: "grok", name: "Grok", maker: "xAI", endpoint: "https://api.x.ai/v1", keyHint: "xai-…",
                   models: ["grok-4.20", "grok-4.20-reasoning"]),
        AIProvider(id: "ollama", name: "Ollama", maker: "On this Mac", endpoint: "http://127.0.0.1:11434", keyHint: "", models: [])
    ]
}

struct AIModel: Identifiable, Equatable {
    var id: String
    var name: String
    /// Ollama only.
    var size: Int64 = 0
    var isLoaded = false
    var seesPictures = false
}

/// What a service offers now, or why that isn't known.
struct AIModelList: Equatable {
    var models: [AIModel] = []
    var suggested: String?
    var note: String?
}

/// Which AI answers. Keys live in the Keychain; with no choice made, the backend's own .env decides.
final class AIModelStore: ObservableObject {
    /// Empty: the backend's default.
    @Published private(set) var provider: String
    @Published private(set) var model: String
    @Published private(set) var lists: [String: AIModelList] = [:]
    private let lock = NSLock()
    private var keys: [String: String] = [:]
    private static let service = "app.autobots.ai-keys"

    /// No choice of models: the agent uses the ones made for its work.
    init() {
        provider = ""
        model = ""
    }

    func save(provider new: String, model newModel: String, key: String) -> Bool {
        if !new.isEmpty, new != "ollama", !setKey(key, for: new) { return false }
        choose(provider: new, model: newModel)
        return true
    }

    /// Makes one model the active one. A local model is loaded now, so its first
    /// answer isn't slow, and the local model used before is freed.
    func choose(provider new: String, model newModel: String) {
        let old = provider == "ollama" ? model : "", local = new == "ollama" ? newModel : ""
        provider = new
        model = newModel
        guard !isSelfTest else { return }
        UserDefaults.standard.set(new, forKey: "AIProvider")
        UserDefaults.standard.set(newModel, forKey: "AIModel")
        if old != local { prepare(load: local, unload: old) }
    }

    /// Asks Ollama to load and free models, then reads its list again.
    private func prepare(load: String, unload: String) {
        Task { @MainActor in
            _ = try? await BackendAPI.call("POST", "/api/llm/ollama/use", ["load": load, "unload": unload], timeout: 200)
            await refresh("ollama")
        }
    }

    /// Fetches every list once the backend is up, for the quick switcher.
    func start() {
        Task { @MainActor in
            guard await Task.detached(operation: { BackendProcess.waitUntilReady(timeout: 60) }).value else { return }
            if provider == "ollama", !model.isEmpty { prepare(load: model, unload: "") }
            for service in AIProvider.all { await refresh(service.id) }
        }
    }

    /// Reads what one service offers now. `typed` is a key not saved yet.
    @MainActor
    func refresh(_ id: String, key typed: String = "", again: Bool = false) async {
        let key = typed.isEmpty ? await Task.detached { [self] in self.key(for: id) }.value : typed
        do {
            let reply = try await BackendAPI.call("POST", "/api/llm/models", ["provider": id, "api_key": key, "refresh": again], timeout: 40)
            let models = (reply["models"] as? [[String: Any]] ?? []).compactMap { item -> AIModel? in
                guard let id = item["id"] as? String else { return nil }
                return AIModel(id: id, name: item["name"] as? String ?? id, size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                               isLoaded: item["loaded"] as? Bool ?? false, seesPictures: item["vision"] as? Bool ?? false)
            }
            lists[id] = AIModelList(models: models, suggested: reply["suggested"] as? String, note: reply["error"] as? String)
        } catch {
            lists[id] = AIModelList(models: lists[id]?.models ?? [], suggested: lists[id]?.suggested, note: error.localizedDescription)
        }
    }

    /// May wait for the Keychain: not on the main thread.
    static func fields(provider: String, model: String, store: AIModelStore) -> [String: Any] {
        guard !provider.isEmpty else { return [:] }
        var fields: [String: Any] = ["provider": provider]
        if !model.isEmpty { fields["model"] = model }
        let key = store.key(for: provider)
        if !key.isEmpty { fields["api_key"] = key }
        return fields
    }

    func key(for provider: String) -> String {
        if isSelfTest || provider == "ollama" { return "" }
        if let known = lock.withLock({ keys[provider] }) { return known }
        var found: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service,
                                      kSecAttrAccount: provider, kSecReturnData: true]
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status == errSecSuccess || status == errSecItemNotFound else { return "" }
        let key = (found as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
        lock.withLock { keys[provider] = key }
        return key
    }

    private func setKey(_ key: String, for provider: String) -> Bool {
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: provider]
        SecItemDelete(item as CFDictionary)
        if !key.isEmpty {
            var new = item
            new[kSecValueData] = Data(key.utf8)
            new[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(new as CFDictionary, nil) == errSecSuccess else { return false }
        }
        lock.withLock { keys[provider] = key }
        return true
    }
}

// MARK: - Backend calls

enum BackendAPI {
    struct Failure: LocalizedError {
        var errorDescription: String?
    }

    @discardableResult
    static func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval = 30) async throws -> [String: Any] {
        let data = try await raw(method, path, body, timeout: timeout)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func raw(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval = 30) async throws -> Data {
        guard let url = URL(string: BackendProcess.baseURL.absoluteString + path) else { throw Failure(errorDescription: "Bad address") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let result: (Data, URLResponse)
        do { result = try await URLSession.shared.data(for: request) } catch { throw Failure(errorDescription: "The backend is offline") }
        guard let http = result.1 as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any]
            throw Failure(errorDescription: object?["error"] as? String ?? object?["detail"] as? String ?? "The backend returned an error")
        }
        return result.0
    }
}
