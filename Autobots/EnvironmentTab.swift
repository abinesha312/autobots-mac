import AppKit
import SwiftUI

/// Reads and changes a .env file. Lines it doesn't change stay exactly as they were.
struct EnvFile {
    private(set) var lines: [String]

    init(_ text: String) { lines = text.isEmpty ? [] : text.components(separatedBy: .newlines) }

    /// Name and value of one line, or nil for comments and anything else.
    static func parse(_ line: String) -> (name: String, value: String)? {
        var text = line.trimmed
        if text.hasPrefix("export ") { text = String(text.dropFirst(7)).trimmed }
        guard !text.hasPrefix("#"), let equals = text.firstIndex(of: "=") else { return nil }
        let name = text[..<equals].trimmingCharacters(in: .whitespaces)
        guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else { return nil }
        let raw = text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        guard let quote = raw.first, quote == "'" || quote == "\"" else {
            // Without quotes, a # after a space starts a comment.
            let end = raw.range(of: #"(^|\s+)#.*$"#, options: .regularExpression)?.lowerBound ?? raw.endIndex
            return (name, String(raw[..<end]))
        }
        var value = "", escaped = false
        for character in raw.dropFirst() {
            if escaped { value += character == quote || character == "\\" ? String(character) : "\\" + String(character); escaped = false }
            else if character == "\\" { escaped = true }
            else if character == quote { break } else { value.append(character) }
        }
        return (name, value)
    }

    /// In the order of the file. As for the backend, the last one counts if a name is there twice.
    var values: [(name: String, value: String)] {
        var found: [(name: String, value: String)] = []
        for item in lines.compactMap(Self.parse) {
            if let i = found.firstIndex(where: { $0.name == item.name }) { found[i].value = item.value } else { found.append(item) }
        }
        return found
    }

    mutating func set(_ name: String, _ value: String) {
        let value = value.components(separatedBy: .newlines).joined().trimmed
        let isPlain = value.range(of: #"^[A-Za-z0-9_./:@%+,=-]*$"#, options: .regularExpression) != nil
        let line = name + "=" + (isPlain ? value : "'" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'")
        if let i = lines.lastIndex(where: { Self.parse($0)?.name == name }) { lines[i] = line } else {
            while lines.last?.trimmed.isEmpty == true { lines.removeLast() }
            lines.append(line)
        }
    }

    var text: String { lines.joined(separator: "\n") + (lines.last?.isEmpty == false ? "\n" : "") }
}

/// The values on the Environment page. They live in backend-python/.env, which git ignores.
final class EnvironmentStore: ObservableObject {
    struct Service: Identifiable {
        var id: String
        var name: String
        var use: String
        var hint: String
        var page: String
        var check: String
        var header: (String) -> [String: String]
    }

    enum Check: Equatable { case checking, works, refused, unknown(String) }

    static let services = [
        Service(id: "ANTHROPIC_API_KEY", name: "Anthropic (Claude)", use: "Does the work in your apps and your code.", hint: "sk-ant-…",
                page: "https://platform.claude.com/settings/keys", check: "https://api.anthropic.com/v1/models") { ["x-api-key": $0, "anthropic-version": "2023-06-01"] },
        Service(id: "OPENAI_API_KEY", name: "OpenAI", use: "Live voice and the safety check. Does the work too if there is no Claude key.", hint: "sk-…",
                page: "https://platform.openai.com/api-keys", check: "https://api.openai.com/v1/models") { ["Authorization": "Bearer " + $0] },
        Service(id: "DEEPGRAM_API_KEY", name: "Deepgram", use: "Hears you when Live voice is off.", hint: "Your key",
                page: "https://console.deepgram.com", check: "https://api.deepgram.com/v1/auth/token") { ["Authorization": "Token " + $0] }
    ]

    @Published private(set) var names: [String] = []
    @Published var values: [String: String] = [:]
    @Published private(set) var checks: [String: Check] = [:]
    @Published private(set) var message = ""
    @Published private(set) var isSaving = false
    private var saved: [String: String] = [:]
    let file: URL?

    init(file: URL? = isSelfTest ? AppFiles.folder.appendingPathComponent("test.env") : BackendProcess.folder?.appendingPathComponent(".env")) {
        self.file = file
        load()
    }

    func load() {
        let found = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map { EnvFile($0).values } ?? []
        // The example's "your-…-key-here" counts as empty.
        saved = Dictionary(uniqueKeysWithValues: found.map { ($0.name, Self.isPlaceholder($0.value) ? "" : $0.value) })
        values = saved
        names = found.map(\.name)
    }

    static func isPlaceholder(_ value: String) -> Bool { value.range(of: #"^(sk-|sk-ant-)?your-.*"#, options: .regularExpression) != nil }
    static func isSecret(_ name: String) -> Bool { ["KEY", "SECRET", "TOKEN", "PASSWORD"].contains { name.hasSuffix($0) } }

    var others: [String] { names.filter { name in !Self.services.contains { $0.id == name } } }
    var changed: [String] { values.keys.filter { values[$0]?.trimmed != saved[$0, default: ""] }.sorted() }
    func has(_ name: String) -> Bool { !(values[name] ?? "").trimmed.isEmpty }
    var canWork: Bool { has("ANTHROPIC_API_KEY") || has("OPENAI_API_KEY") }
    var canHear: Bool { has("DEEPGRAM_API_KEY") || has("OPENAI_API_KEY") }

    func set(_ name: String, _ value: String) {
        values[name] = value
        checks[name] = nil
        message = ""
    }

    /// Adds an empty row. False if the name can't be used.
    func add(_ name: String) -> Bool {
        guard EnvFile.parse(name + "=")?.name == name, !names.contains(name) else { return false }
        names.append(name)
        values[name] = values[name] ?? ""
        return true
    }

    /// Fills the fields from a whole .env that was copied. Nothing is saved yet.
    func paste(_ text: String) {
        let found = EnvFile(text).values.filter { !$0.value.isEmpty && !Self.isPlaceholder($0.value) }
        for item in found {
            if !names.contains(item.name) { names.append(item.name) }
            set(item.name, item.value)
        }
        message = found.isEmpty ? "The clipboard has no lines like NAME=value." : "Filled in \(found.count) value\(found.count == 1 ? "" : "s"). Press Save to use them."
    }

    func undo() { load(); checks = [:]; message = "" }

    /// Writes only what changed, in a file only you can read, and restarts the backend with it.
    func save(restart: Bool = true) {
        guard let file, !isSaving else { return }
        do {
            // An unreadable file must not be replaced by an empty one.
            var env = EnvFile(FileManager.default.fileExists(atPath: file.path) ? try String(contentsOf: file, encoding: .utf8) : "")
            for name in changed { env.set(name, values[name] ?? "") }
            let new = file.deletingLastPathComponent().appendingPathComponent(".env.new")
            try? FileManager.default.removeItem(at: new)
            guard FileManager.default.createFile(atPath: new.path, contents: Data(env.text.utf8), attributes: [.posixPermissions: 0o600]),
                  rename(new.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch { return message = "Couldn't save: \(error.localizedDescription)" }
        load()
        guard restart else { return message = "Saved." }
        isSaving = true
        message = "Saved. Restarting…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ready = BackendProcess.restart() && BackendProcess.waitUntilReady(timeout: 40)
            DispatchQueue.main.async {
                self?.isSaving = false
                self?.message = ready ? "Saved, and in use now." : "Saved. Quit and open Autobots again to use it."
            }
        }
    }

    /// Asks the service itself whether it accepts the key. Costs nothing, and the key goes nowhere else.
    @MainActor func check(_ service: Service) async {
        let key = (values[service.id] ?? "").trimmed
        guard !key.isEmpty, let url = URL(string: service.check) else { return }
        checks[service.id] = .checking
        var request = URLRequest(url: url, timeoutInterval: 15)
        service.header(key).forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let code = ((try? await URLSession(configuration: .ephemeral).data(for: request))?.1 as? HTTPURLResponse)?.statusCode
        guard (values[service.id] ?? "").trimmed == key else { return } // edited meanwhile
        checks[service.id] = switch code {
        case 200?: .works
        case 401?: .refused
        case 403?: .unknown("Accepted, but with limited rights")
        case let code?: .unknown("Couldn't check (error \(code))")
        case nil: .unknown("Couldn't check: no connection")
        }
    }
}

/// Keys and other values, so a copy of this project works with your own.
struct EnvironmentPage: View {
    @ObservedObject var store: EnvironmentStore
    @ObservedObject var agent: AgentStore
    @State private var showsOthers = false
    @State private var newName = ""

    var body: some View {
        if !BackendProcess.isSetUp {
            Card("Set up first") { Note("Autobots can't find its backend. In Terminal, run ./setup.sh in the project folder, then open Autobots again.", strong: true) }
        }
        Card("Your keys") {
            ForEach(EnvironmentStore.services) { service in
                if service.id != EnvironmentStore.services.first?.id { Line() }
                KeyField(store: store, service: service)
            }
        }
        Card("Ready?") {
            ready(store.canWork, "Can work", "Needs a Claude or an OpenAI key.")
            ready(store.canHear, "Can hear you", "Needs a Deepgram or an OpenAI key. You can always type.")
        }
        Card("Other values") {
            Row("Paste a whole .env", note: "Copy all of its text, then press Paste. It fills in the fields.") {
                Button("Paste") { store.paste(NSPasteboard.general.string(forType: .string) ?? "") }.buttonStyle(PillStyle())
            }
            Line()
            Row("\(store.others.count) more", note: "Optional. Without them, the built-in values are used.") {
                Button(showsOthers ? "Hide" : "Show") { showsOthers.toggle() }.buttonStyle(PillStyle())
            }
            if showsOthers {
                ForEach(store.others, id: \.self) { name in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        ValueField(name: name, hint: "Empty", isSecret: EnvironmentStore.isSecret(name), value: Binding { store.values[name] ?? "" } set: { store.set(name, $0) })
                    }
                }
                HStack(spacing: 6) {
                    TextField("NEW_NAME", text: $newName).textFieldStyle(.plain).font(.system(size: 12, design: .monospaced)).padding(.horizontal, 10).frame(height: 30).background(Field())
                    Button("Add") { if store.add(newName.trimmed) { newName = "" } }.buttonStyle(PillStyle()).disabled(newName.trimmed.isEmpty)
                }
            }
        }
        Note("Kept only on this Mac, in backend-python/.env. Git leaves that file out, so your keys are never uploaded with the project.")
    }

    private func ready(_ ok: Bool, _ title: String, _ needs: String) -> some View {
        Row(title, note: ok ? "" : needs) { Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed").font(.system(size: 15)).accessibilityLabel(ok ? "Yes" : "Not yet") }
    }
}

/// Stays at the bottom of the page.
struct EnvironmentSaveBar: View {
    @ObservedObject var store: EnvironmentStore
    @ObservedObject var agent: AgentStore

    var body: some View {
        HStack(spacing: 8) {
            Text(agent.isRunning && !store.changed.isEmpty ? "Stop the task before saving." : store.message.isEmpty && !store.changed.isEmpty ? "Not saved yet." : store.message)
                .font(.system(size: 12, weight: .medium))
            Spacer(minLength: 0)
            Button("Undo") { store.undo() }.buttonStyle(PillStyle()).disabled(store.changed.isEmpty || store.isSaving)
            Button("Save") { store.save() }.buttonStyle(PillStyle(strong: true)).disabled(store.changed.isEmpty || store.isSaving || agent.isRunning)
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .overlay(alignment: .top) { Line() }
    }
}

private struct KeyField: View {
    @ObservedObject var store: EnvironmentStore
    let service: EnvironmentStore.Service

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Row(service.name, note: service.use) {
                Button("Get a key") { if let url = URL(string: service.page) { NSWorkspace.shared.open(url) } }.buttonStyle(PillStyle())
            }
            HStack(spacing: 6) {
                ValueField(name: service.name, hint: service.hint, isSecret: true, value: Binding { store.values[service.id] ?? "" } set: { store.set(service.id, $0) })
                Button("Test") { Task { await store.check(service) } }.buttonStyle(PillStyle()).disabled(!store.has(service.id) || store.checks[service.id] == .checking)
            }
            if let check = store.checks[service.id] {
                let (words, icon) = switch check {
                case .checking: ("Checking…", "ellipsis.circle")
                case .works: ("This key works", "checkmark.circle.fill")
                case .refused: ("\(service.name) doesn't accept this key", "xmark.circle.fill")
                case .unknown(let why): (why, "questionmark.circle")
                }
                Label(words, systemImage: icon).font(.system(size: 11.5, weight: .semibold))
            }
        }
    }
}

/// Dots until you press the eye.
private struct ValueField: View {
    let name: String
    let hint: String
    let isSecret: Bool
    @Binding var value: String
    @State private var isShown = false

    var body: some View {
        HStack(spacing: 4) {
            Group { if isSecret, !isShown { SecureField(hint, text: $value) } else { TextField(hint, text: $value) } }
                .textFieldStyle(.plain).font(.system(size: 12, design: .monospaced)).accessibilityLabel(name)
            if isSecret {
                Button { isShown.toggle() } label: { Image(systemName: isShown ? "eye.slash" : "eye").font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel(isShown ? "Hide" : "Show")
            }
        }
        .padding(.leading, 10).padding(.trailing, 4).frame(height: 30).background(Field())
    }
}
