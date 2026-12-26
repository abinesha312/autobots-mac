import AppKit
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit
import Vision

struct CaptureContext {
    var windowID: CGWindowID
    var screen: NSScreen
}

private enum LiveAnswerFailure: Error {
    case notConfigured
    case unavailable
    case captureDenied
    case captureFailed
    case server(String)
}

private struct SearchResult {
    var text: String
    var streamed: Bool
}

private enum SSEPiece {
    case token(String)
    case full(String)
    case confidence(Double)
    /// All words are in; a diagram may still be on its way.
    case textEnded
    case drawing(String)
    case diagram(id: String, title: String)
    case diagramFailed
}

/// A picture of the screen waiting to be sent with others.
struct PendingCapture: Identifiable {
    let id = UUID()
    let image: CGImage
    let thumbnail: NSImage
    /// Read right away, so sending doesn't have to wait.
    let text: Task<String, Never>
}

private enum ServerEvent {
    /// `ended`: the utterance is over. `segmentFinal`: these words won't change any more.
    case speech(kind: ChatMessage.Kind, key: String, text: String, ended: Bool, segmentFinal: Bool, turnOver: Bool)
    case ignore
}

/// Makes sure a backend is running: one that already is, else backend-python with its own Python.
enum BackendProcess {
    private static var running: Process?
    private static var stopping = false
    private static var crashes = 0
    private static let lock = NSLock()
    /// Another port only for tests, so they can run beside the real app.
    static let port = ProcessInfo.processInfo.environment["AUTOBOTS_PORT"].flatMap(UInt16.init) ?? 8090
    static let baseURL = URL(string: "http://127.0.0.1:\(port)")!

    /// Proves to the backend that a task comes from this app. Kept in a file only you can
    /// read, so it still fits a backend left over from a crash.
    static let token: String = {
        let file = AppFiles.folder.appendingPathComponent("agent-token")
        if let saved = try? String(contentsOf: file, encoding: .utf8), saved.count == 64 { return saved }
        let new = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        FileManager.default.createFile(atPath: file.path, contents: Data(new.utf8), attributes: [.posixPermissions: 0o600])
        return new
    }()

    static func startIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        if stopping { return }
        if let running, running.isRunning { return }
        if isPortOpen(port) { return }
        guard let (binary, backendDir) = pythonBackend() else {
            NSLog("Autobots: backend-python (.venv) not found")
            return
        }

        let process = Process()
        process.executableURL = binary
        process.arguments = ["main.py"]
        process.currentDirectoryURL = backendDir
        process.standardInput = FileHandle.nullDevice
        // Login is off by default, so never listen beyond this Mac.
        process.environment = ProcessInfo.processInfo.environment.merging([
            "API_HOST": "127.0.0.1",
            "API_PORT": "\(port)",
            "AUTOBOTS_TOKEN": token,
            // End the other side's sentences at a natural pause, so answers start sooner.
            "LIVE_SPEAKER_ENDPOINTING_MS": "800",
            "LIVE_SPEAKER_IDLE_FINALIZE_SECONDS": "0.8"
        ]) { $1 }
        let started = Date()
        process.terminationHandler = { _ in
            lock.lock()
            running = nil
            crashes = Date().timeIntervalSince(started) > 60 ? 1 : crashes + 1
            let retry = !stopping && crashes <= 5
            let delay = min(pow(2, Double(crashes)), 30)
            lock.unlock()
            guard retry else { return }
            NSLog("Autobots: backend stopped, restarting in \(delay)s")
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { startIfNeeded() }
        }
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("autobots-backend.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        do {
            try process.run()
            running = process
            NSLog("Autobots: started backend at \(binary.path) cwd=\(backendDir.path)")
        } catch {
            running = nil
            NSLog("Autobots: failed to start backend: \(error)")
        }
    }

    /// Polls `/health` until ready or timeout. Call off the main thread if you want.
    @discardableResult
    static func waitUntilReady(timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isHealthy() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return isHealthy()
    }

    static func isHealthy() -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 1.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["status"] as? String) == "healthy" else { return }
            ok = true
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return ok
    }

    static func healthSummary(completion: @escaping (String) -> Void) {
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 2
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion("Backend offline (start with: cd backend-python && .venv/bin/python main.py)") }
                return
            }
            let services = obj["services"] as? [String: Any] ?? [:]
            let flags = services.keys.sorted().compactMap { key in (services[key] as? String).map { "\(key): \($0)" } }.joined(separator: " · ")
            DispatchQueue.main.async {
                completion("Backend healthy · \(flags)")
            }
        }.resume()
    }

    /// Finds `backend-python/` (FastAPI) and its venv interpreter, falling back to system python3.
    private static func pythonBackend() -> (URL, URL)? {
        var roots: [URL] = [
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // Autobots
                .deletingLastPathComponent(), // project
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        ]
        var walk = Bundle.main.bundleURL
        for _ in 0..<10 {
            walk.deleteLastPathComponent()
            roots.append(walk)
        }
        let fm = FileManager.default
        for root in roots {
            let dir = root.appendingPathComponent("backend-python")
            guard fm.fileExists(atPath: dir.appendingPathComponent("main.py").path) else { continue }
            let venv = dir.appendingPathComponent(".venv/bin/python")
            let python = fm.isExecutableFile(atPath: venv.path) ? venv : URL(fileURLWithPath: "/usr/bin/python3")
            return (python, dir)
        }
        return nil
    }

    static var folder: URL? { pythonBackend()?.1 }
    /// False in a fresh copy, until setup.sh has run.
    static var isSetUp: Bool { folder.map { FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent(".venv/bin/python").path) } ?? false }

    /// Starts the backend again so it reads .env anew. False if it isn't ours to stop. Not on the main thread.
    static func restart() -> Bool {
        lock.lock()
        let old = running
        old?.terminationHandler = nil
        running = nil
        crashes = 0
        lock.unlock()
        old?.terminate()
        for _ in 0..<60 where old?.isRunning == true || isPortOpen(port) {
            if old == nil { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard old?.isRunning != true, !isPortOpen(port) else { return false }
        startIfNeeded()
        return true
    }

    /// Stops the backend we started (call on app quit).
    static func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopping = true
        running?.terminate()
        running = nil
    }

    private static func isPortOpen(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        if errno != EINPROGRESS && errno != EWOULDBLOCK { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, 250)
        guard ready > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }
}

/// Mic and computer audio to the live transcription socket; questions to the AI.
final class LiveAnswerService {
    weak var owner: AppModel?
    let systemAudio = SystemAudioCapture()

    private let sendQueue = DispatchQueue(label: "app.autobots.live-audio")
    // Only touched on `sendQueue`:
    private let encoder = PCM16Encoder()
    private let speakerEncoder = PCM16Encoder()
    private var speakerPending = Data()
    private var lastSpeakerSound = Date.distantPast
    private var connection = 0
    private let stateLock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var shouldRun = false
    private var reconnectGeneration = 0
    // Main thread only:
    private var tasks: [Int: Task<Void, Never>] = [:]
    /// Answers whose words are still coming in.
    private var writing: Set<Int> = []
    private(set) var lastScreenText = ""
    private var micOn = true
    private var pending = Data()
    private var reconnects = 0

    func setEnabled(_ enabled: Bool) {
        stateLock.lock()
        shouldRun = enabled
        if !enabled { reconnectGeneration += 1 }
        stateLock.unlock()

        if enabled {
            systemAudio.onBuffer = { [weak self] in self?.enqueueSpeaker($0) }
            if speakerOn { systemAudio.start() }
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.getShouldRun() else { return }
                    // Without the mic, the other side is still worth transcribing.
                    self.micGranted = granted
                    self.owner?.micDenied = !granted
                    self.updateMic()
                    self.connectIfNeeded()
                }
            }
        } else {
            systemAudio.stop()
            updateMic()
            disconnect()
            owner?.conversation.closeLiveMessages()
        }
    }

    private var micGranted = false
    private var speakerOn = false

    /// Hears this Mac's sound too. Only captions of a call or video need it.
    func setSpeaker(_ on: Bool) {
        speakerOn = on
        if on, getShouldRun() { systemAudio.start() } else { systemAudio.stop() }
    }

    /// Muting leaves the other side running.
    func setMic(_ on: Bool) {
        micOn = on
        updateMic()
    }

    private func updateMic() {
        if getShouldRun(), micGranted, micOn {
            owner?.audioMonitor.setHandler(.questions) { [weak self] buffer, _ in self?.enqueue(buffer) }
        } else {
            owner?.audioMonitor.setHandler(.questions, nil)
        }
    }

    // MARK: - Answers

    func cancelAnswers() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        writing = []
    }

    func cancelAnswer(_ id: Int) {
        tasks.removeValue(forKey: id)?.cancel()
        writing.remove(id)
    }

    func forgetScreen() { lastScreenText = "" }

    /// Streams one answer into the conversation. The conversation asks one at a time.
    func answer(_ message: ChatMessage) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let owner else { return }
        let id = message.id
        // Only the capture button may bring up the screen recording prompt.
        let forScreen = message.request == .screen
        var context: CaptureContext?
        if forScreen || message.request == .spoken {
            let canCapture = CGPreflightScreenCaptureAccess() || (forScreen && CGRequestScreenCaptureAccess())
            context = canCapture ? owner.captureContext?() : nil
        }
        var captures: [PendingCapture] = []
        if case .captures(let batch, _) = message.request { captures = owner.batches[batch] ?? [] }
        let ask = Ask(message: message, transcript: owner.conversation.transcript,
                      history: owner.conversation.history(before: id), mode: owner.prompts.selected,
                      job: owner.job, diagramStyle: owner.diagramStyle, sendsPictures: owner.sendsScreenPictures)
        let models = owner.models, provider = models.provider, model = models.model
        let earlierScreen = lastScreenText

        writing.insert(id)
        tasks[id] = Task { [weak self] in
            var failure: String?
            do {
                if case .review(let review) = message.request {
                    let fields = AIModelStore.fields(provider: provider, model: model, store: models)
                    let (verdict, text) = try await Self.check(review, job: ask.job, fields: fields)
                    await self?.onMain {
                        guard let self, self.tasks[id] != nil else { return }
                        self.owner?.conversation.setVerdict(id, verdict)
                        self.received(.full(text), for: id)
                        self.received(.textEnded, for: id)
                        self.tasks[id] = nil
                    }
                    return
                }
                var body: [String: Any]
                var path = "/api/llm/context-stream"
                switch message.request {
                case .spoken:
                    var screen = ""
                    if let context {
                        // Nice to have; the answer matters more than the wait.
                        let reading = Task { (try? await Self.screenText(context)) ?? "" }
                        screen = await Self.value(of: reading, within: 1.5)
                    }
                    body = ask.context(screen: screen)
                case .screen:
                    guard let context else { throw LiveAnswerFailure.captureDenied }
                    let (image, name) = try await Self.capture(context)
                    await self?.onMain { owner.show(notice: "Captured \(name)") }
                    let reading = Task { await Self.text(in: image) }
                    // The AI sees the picture itself, so its text can be late.
                    let text = await Self.value(of: reading, within: ask.sendsPictures ? 2 : 30)
                    await self?.onMain { self?.lastScreenText = text }
                    body = ask.pictures([(image, text)])
                    path = "/api/llm/stream"
                case .captures:
                    guard !captures.isEmpty else { throw LiveAnswerFailure.server("Those screens are gone; capture them again") }
                    var read: [(CGImage, String)] = []
                    for capture in captures { read.append((capture.image, await Self.value(of: capture.text, within: ask.sendsPictures ? 2 : 30))) }
                    let all = read.map(\.1).filter { !$0.isEmpty }.joined(separator: "\n\n")
                    await self?.onMain { self?.lastScreenText = all }
                    body = ask.pictures(read)
                    path = "/api/llm/stream"
                case .typed, .again: body = ask.context(screen: earlierScreen)
                case .action: body = ask.context(screen: "") // never slips in an old screenshot
                case .review: return // checked above
                }
                body.merge(AIModelStore.fields(provider: provider, model: model, store: models)) { $1 }
                try Task.checkCancellation()
                let result = try await Self.stream(path: path, body: body) { piece in
                    DispatchQueue.main.async { self?.received(piece, for: id) }
                }
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    failure = "No answer came back"
                } else if !result.streamed {
                    await self?.onMain { self?.received(.full(text), for: id) }
                }
            } catch LiveAnswerFailure.notConfigured {
                failure = "Add a key in Settings › Environment"
            } catch LiveAnswerFailure.captureDenied {
                failure = "Allow Screen Recording in System Settings, then reopen the app"
            } catch LiveAnswerFailure.captureFailed {
                failure = "Couldn't capture the screen"
            } catch LiveAnswerFailure.server(let message) {
                failure = message
            } catch {
                failure = "The backend is offline"
            }
            let message = failure
            await self?.onMain {
                guard let self, self.tasks[id] != nil else { return }
                self.tasks[id] = nil
                if self.writing.remove(id) != nil {
                    self.owner?.answerEnded(id, error: message)
                } else if message != nil {
                    self.owner?.diagramStopped(id)
                }
            }
        }
    }

    /// Asks the backend whether a spoken answer was right, incomplete or wrong.
    /// Returns the verdict and the words to show.
    private static func check(_ review: ChatMessage.Review, job: JobDetails, fields: [String: Any]) async throws -> (ChatMessage.Verdict, String) {
        var body: [String: Any] = [
            "question": review.question, "suggested": review.suggested, "said": review.said,
            "challenge": review.challenge, "second_try": review.secondTry,
            "role": job.role, "job_description": job.description
        ]
        body.merge(fields) { $1 }
        let reply: [String: Any]
        do { reply = try await BackendAPI.call("POST", "/api/llm/review", body, timeout: 60) } catch let error as BackendAPI.Failure {
            throw LiveAnswerFailure.server(error.errorDescription ?? "Couldn't check that answer")
        }
        if reply["code"] as? String == "no_ai_configured" { throw LiveAnswerFailure.notConfigured }
        guard let verdict = (reply["verdict"] as? String).flatMap(ChatMessage.Verdict.init), let answer = reply["answer"] as? String else {
            throw LiveAnswerFailure.server(reply["error"] as? String ?? "Couldn't check that answer")
        }
        let why = reply["why"] as? String ?? ""
        return (verdict, why.isEmpty ? answer : answer + "\n\n" + why)
    }

    private func received(_ piece: SSEPiece, for id: Int) {
        guard tasks[id] != nil, let owner = self.owner else { return } // stopped or cleared
        switch piece {
        case .token(let text): owner.answerToken(id, text, replace: false)
        case .full(let text): owner.answerToken(id, text, replace: true)
        case .confidence(let value): owner.conversation.setConfidence(id, value)
        case .textEnded: if writing.remove(id) != nil { owner.answerEnded(id, error: nil) }
        case .drawing(let title): owner.conversation.setDiagram(id, .drawing(title: title))
        case .diagramFailed: owner.conversation.setDiagram(id, .failed)
        case .diagram(let picture, let title):
            Task { [weak owner] in
                let file = picture.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } + ".png"
                let saved: Bool
                do {
                    let png = try await BackendAPI.raw("GET", "/api/llm/diagrams/" + (picture.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""))
                    try png.write(to: AppFiles.diagrams.appendingPathComponent(file), options: .atomic)
                    saved = true
                } catch { saved = false }
                await MainActor.run { owner?.conversation.setDiagram(id, saved ? .ready(title: title, file: file) : .failed) }
            }
        }
    }

    /// Everything one question is sent with.
    private struct Ask {
        var message: ChatMessage
        var transcript: String
        var history: [[String: String]]
        var mode: AssistantMode
        var job: JobDetails
        var diagramStyle: String
        var sendsPictures: Bool

        private var systemPrompt: String {
            switch message.request {
            // Out loud: words to say, as long as the question needs.
            case .spoken, .screen: mode.systemPrompt + "\n\n" + LiveAnswerService.answerInstructions
            default: mode.systemPrompt + "\n\n" + LiveAnswerService.chatInstructions
            }
        }

        private var prompt: String {
            switch message.request {
            case .action(let prompt, _), .again(let prompt): prompt
            default: message.question
            }
        }

        func context(screen: String) -> [String: Any] {
            var quick = false, expand = false
            if case .action(_, let longer) = message.request { quick = !longer; expand = longer }
            var body: [String: Any] = [
                "question": String(prompt.prefix(expand ? 12_000 : 4_000)),
                "transcript_context": String(transcript.suffix(4000)),
                "screen_context": screen,
                "history": history,
                "system_prompt": systemPrompt,
                "mode": mode.name + "|" + mode.id,
                "quick_action": quick,
                "expand": expand,
                "diagram_style_prompt": diagramStyle,
                "use_profile": true
            ]
            if mode.isInterview {
                body["company"] = job.company
                body["role"] = job.role
                body["job_description"] = job.description
            }
            return body
        }

        func pictures(_ screens: [(CGImage, String)]) -> [String: Any] {
            var parts: [[String: Any]] = []
            func add(_ text: String) { parts.append(["type": "text", "text": text]) }
            if !transcript.isEmpty { add("LIVE CONVERSATION TRANSCRIPT:\n---\n" + String(transcript.suffix(4000)) + "\n---") }
            if mode.isInterview, !job.isEmpty { add("TARGET JOB: \(job.role) at \(job.company)\n\(job.description)") }
            var attached = 0
            for (n, screen) in screens.enumerated() {
                let png = sendsPictures ? LiveAnswerService.png(screen.0, longSide: 1920) : nil
                let text = screen.1.isEmpty ? "(no text found)" : screen.1
                add("SCREEN CAPTURE \(n + 1) of \(screens.count) (OCR\(png == nil ? "" : ", rough backup only")):\n---\n\(text)\n---")
                if let png {
                    parts.append(["type": "image", "data": png.base64EncodedString()])
                    attached += 1
                }
            }
            let asked = message.request == .screen ? " The question that goes with it: " + message.question : ""
            add(attached > 0
                ? "USER REQUEST: The attached images are my screens in order. Read each image directly; the OCR text above each image is only a rough backup. Respond exactly as your system instructions say." + asked
                : "USER REQUEST: This is the text captured from my screen. Respond to it exactly as your system instructions say." + asked)
            return [
                "messages": history.map { $0 as [String: Any] } + [["role": "user", "content": "", "parts": parts]],
                "system_prompt": systemPrompt,
                "diagram_style_prompt": diagramStyle
            ]
        }
    }

    private func onMain(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                body()
                continuation.resume()
            }
        }
    }

    // MARK: - WebSocket

    private func connectIfNeeded() {
        guard getShouldRun() else { return }
        stateLock.lock()
        let existing = socket
        stateLock.unlock()
        guard existing == nil else { return }
        guard let url = URL(string: "ws://127.0.0.1:\(BackendProcess.port)/api/transcribe/audio?endpointing_ms=300&suggestions=false&model=flux-general-en") else { return }
        let task = URLSession.shared.webSocketTask(with: url)
        stateLock.lock()
        socket = task
        connection += 1
        let number = connection
        stateLock.unlock()
        task.resume()
        receive(on: task, number: number)
    }

    private func receive(on task: URLSessionWebSocketTask, number: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.reconnects = 0
                if case .string(let text) = message {
                    if case .speech(let kind, let key, let words, let ended, let segmentFinal, let turnOver) = Self.parseServerEvent(text) {
                        DispatchQueue.main.async {
                            // Ids start over with every connection.
                            self.owner?.conversation.heard(kind, key: "\(number).\(key)", text: words, ended: ended, segmentFinal: segmentFinal, turnOver: turnOver)
                        }
                    }
                }
                self.receive(on: task, number: number)
            case .failure:
                self.drop(task)
                DispatchQueue.main.async { self.owner?.conversation.closeLiveMessages() }
                self.scheduleReconnect()
            }
        }
    }

    private func scheduleReconnect() {
        guard getShouldRun() else { return }
        stateLock.lock()
        reconnectGeneration += 1
        let generation = reconnectGeneration
        reconnects += 1
        let delay = min(1.5 * pow(2, Double(reconnects - 1)), 30)
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let current = self.reconnectGeneration
            self.stateLock.unlock()
            guard current == generation, self.getShouldRun() else { return }
            self.connectIfNeeded()
        }
    }

    private func drop(_ task: URLSessionWebSocketTask) {
        stateLock.lock()
        if socket === task {
            socket = nil
        }
        stateLock.unlock()
    }

    private func disconnect() {
        stateLock.lock()
        let task = socket
        socket = nil
        stateLock.unlock()
        task?.cancel(with: .goingAway, reason: nil)
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer) {
        sendQueue.async { [weak self] in
            guard let self, self.getShouldRun() else { return }
            guard let encoded = self.encoder.encode(buffer), !encoded.isEmpty else { return }
            // Deepgram prefers fewer, larger chunks: 200 ms of 24 kHz mono PCM16.
            self.pending.append(encoded)
            guard self.pending.count >= 9_600 else { return }
            let data = self.pending
            self.pending = Data()
            self.stateLock.lock()
            let task = self.socket
            self.stateLock.unlock()
            task?.send(.data(data)) { _ in }
        }
    }

    #if DEBUG
    /// Test hook: feed a recording as if this Mac were playing it.
    func injectSpeaker(_ buffer: AVAudioPCMBuffer) { enqueueSpeaker(buffer) }
    var isConnected: Bool { stateLock.withLock { socket?.state == .running } }
    #endif

    private func enqueueSpeaker(_ buffer: AVAudioPCMBuffer) {
        sendQueue.async { [weak self] in
            guard let self, self.getShouldRun() else { return }
            // 80 ms at a time, as Deepgram recommends for Flux.
            // Nothing playing: send nothing. A little trailing silence closes the sentence.
            if AudioMonitor.rms(buffer) > 0.0003 { self.lastSpeakerSound = Date() }
            guard Date().timeIntervalSince(self.lastSpeakerSound) < 2 else { return }
            guard let encoded = self.speakerEncoder.encode(buffer) else { return }
            self.speakerPending.append(encoded)
            guard self.speakerPending.count >= 3_840 else { return }
            let message: [String: Any] = ["type": "audio", "source": "speaker", "data": self.speakerPending.base64EncodedString()]
            self.speakerPending = Data()
            guard let json = try? JSONSerialization.data(withJSONObject: message) else { return }
            self.stateLock.lock()
            let task = self.socket
            self.stateLock.unlock()
            task?.send(.string(String(decoding: json, as: UTF8.self))) { _ in }
        }
    }

    private func getShouldRun() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shouldRun
    }

    private static func parseServerEvent(_ raw: String) -> ServerEvent {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let type = obj["type"] as? String,
              let message = obj["message"] as? [String: Any] else { return .ignore }
        let ended = type == "message.finalized"
        // The socket also carries session events; only speech counts here.
        guard ended || type.hasPrefix("transcript.") else { return .ignore }
        let text = obj["transcript"] as? String ?? message["transcript"] as? String ?? message["text"] as? String ?? ""
        let source = obj["source"] as? String ?? message["source"] as? String ?? "microphone"
        guard !text.isEmpty, let id = message["message_id"] ?? message["id"] else { return .ignore }
        return .speech(kind: source == "speaker" ? .them : .you, key: "\(id)", text: text,
                       ended: ended, segmentFinal: ended || obj["is_final"] as? Bool == true,
                       turnOver: obj["reason"] as? String == "end_of_turn")
    }

    // MARK: - Screenshot and HTTP

    private static func screenText(_ context: CaptureContext) async throws -> String {
        await text(in: try await capture(context).image)
    }

    /// Reads a screenshot on this Mac: ocrmac in the backend, which keeps columns and
    /// indentation. While that is loading or down, the app's own recognizer is used.
    private static func text(in image: CGImage) async -> String {
        if let png = png(image, longSide: 3200),
           let reply = try? await BackendAPI.call("POST", "/api/ocr/extract", ["image": png.base64EncodedString()], timeout: 5),
           let text = reply["text"] as? String {
            return String(text.prefix(12_000))
        }
        return await recognizeText(in: image)
    }

    /// Empty if it takes longer than that.
    private static func value(of task: Task<String, Never>, within seconds: Double) async -> String {
        let lock = NSLock()
        var waiting: CheckedContinuation<String, Never>?
        func answer(_ text: String) {
            let continuation = lock.withLock { () -> CheckedContinuation<String, Never>? in
                defer { waiting = nil }
                return waiting
            }
            continuation?.resume(returning: text)
        }
        return await withCheckedContinuation { continuation in
            waiting = continuation
            Task { answer(await task.value) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { answer("") }
        }
    }

    /// macOS needs many seconds to load its text recognition the first time.
    static func warmUp() {
        Task.detached(priority: .utility) {
            let card = CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            if let image = card?.makeImage() { _ = await recognizeText(in: image) }
        }
    }

    static func pendingCapture(_ context: CaptureContext) async throws -> PendingCapture {
        pendingCapture(of: try await capture(context).image)
    }

    static func pendingCapture(of image: CGImage) -> PendingCapture {
        let height = 40.0, width = height * Double(image.width) / Double(max(1, image.height))
        let small = scaled(image, longSide: 240) ?? image
        return PendingCapture(image: image, thumbnail: NSImage(cgImage: small, size: NSSize(width: width, height: height)),
                              text: Task.detached { await text(in: image) })
    }

    private static func scaled(_ image: CGImage, longSide: Int) -> CGImage? {
        let ratio = Double(longSide) / Double(max(image.width, image.height, 1))
        guard ratio < 1 else { return image }
        let width = max(1, Int(Double(image.width) * ratio)), height = max(1, Int(Double(image.height) * ratio))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func png(_ image: CGImage, longSide: Int) -> Data? {
        scaled(image, longSide: longSide).flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    static func recognizeText(in image: CGImage) async -> String {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false // keeps code and identifiers intact
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            return String(lines.joined(separator: "\n").prefix(12_000))
        }.value
    }

    /// The window you are working in, never one of ours. Nil when there is none,
    /// such as on an empty desktop. Windows come front to back.
    static func frontWindow() -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        let own = getpid(), front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let usable = list.filter {
            guard $0[kCGWindowLayer] as? Int == 0, $0[kCGWindowOwnerPID] as? pid_t != own, $0[kCGWindowAlpha] as? Double ?? 1 > 0,
                  let bounds = $0[kCGWindowBounds] as? [String: Double] else { return false }
            return bounds["Width"] ?? 0 >= 200 && bounds["Height"] ?? 0 >= 120
        }
        let window = front == nil || front == own ? usable.first : usable.first { $0[kCGWindowOwnerPID] as? pid_t == front }
        return window?[kCGWindowNumber] as? CGWindowID
    }

    /// Takes the picture of the front window, and of the whole screen if that fails.
    private static func capture(_ context: CaptureContext) async throws -> (image: CGImage, name: String) {
        if let id = frontWindow(),
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
           let window = content.windows.first(where: { $0.windowID == id }) {
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            let size = filter.contentRect.size, longSide = max(size.width, size.height, 1)
            let scale = min(CGFloat(filter.pointPixelScale), 3200 / longSide)
            config.width = max(2, Int(size.width * scale))
            config.height = max(2, Int(size.height * scale))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                return (image, window.owningApplication?.applicationName ?? "the window")
            }
        }
        return (try await capture(excluding: context.windowID, on: context.screen), "the whole screen")
    }

    private static func capture(excluding windowID: CGWindowID, on screen: NSScreen) async throws -> CGImage {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.min(by: { distance($0, screen) < distance($1, screen) }) else {
                throw LiveAnswerFailure.captureFailed
            }
            let excluded = content.windows.filter { $0.windowID == windowID }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let config = SCStreamConfiguration()
            let pointScale = max(1, screen.backingScaleFactor)
            var pixelW = Int((CGFloat(display.width) * pointScale).rounded())
            var pixelH = Int((CGFloat(display.height) * pointScale).rounded())
            let longSide = max(pixelW, pixelH)
            if longSide > 3200 {
                let ratio = 3200.0 / Double(longSide)
                pixelW = max(2, Int((Double(pixelW) * ratio).rounded()))
                pixelH = max(2, Int((Double(pixelH) * ratio).rounded()))
            }
            config.width = pixelW
            config.height = pixelH
            config.showsCursor = false
            config.capturesAudio = false
            let image: CGImage = try await withCheckedThrowingContinuation { continuation in
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
                    if let image {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(throwing: error ?? LiveAnswerFailure.captureFailed)
                    }
                }
            }
            return image
        } catch let failure as LiveAnswerFailure {
            throw failure
        } catch {
            throw LiveAnswerFailure.captureFailed
        }
    }

    private static func distance(_ display: SCDisplay, _ screen: NSScreen) -> CGFloat {
        abs(display.frame.origin.x - screen.frame.origin.x) + abs(display.frame.origin.y - screen.frame.origin.y)
    }

    /// Replaces the backend's default style rules, which cap answers at about 220 words.
    fileprivate static let answerInstructions = """
    You write what I will say out loud next in a live conversation. Speak as me, in the first person, \
    in natural spoken sentences.
    Answer the question completely. There is no word limit: a simple question gets a short answer, and a deep one \
    gets every step, the reasoning, a concrete example and the trade-offs.
    Use short paragraphs. Avoid headings, tables and bold, and use lists only for real steps.
    If this follows up on an earlier question, build on that answer instead of repeating it.
    The transcript is automatic, so read past misheard words without mentioning them.
    """

    /// For what you type or tap yourself.
    fileprivate static let chatInstructions = """
    IMPORTANT: You have access to the live conversation transcript provided in the user message. \
    Never say you don't have access to the conversation. \
    Put code and anything that depends on column alignment inside ``` fenced code blocks. \
    NEVER draw ASCII/box UML or text flow diagrams: describe structure in short bullets; \
    a separate architecture image is attached by the system when needed. \
    Do NOT write Visual 1/2/3 sections or 'the architecture image should show…'.
    """

    private static func stream(path: String, body: [String: Any], onPiece: @escaping (SSEPiece) -> Void) async throws -> SearchResult {
        var request = URLRequest(url: URL(string: BackendProcess.baseURL.absoluteString + path)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 180
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await URLSession.shared.bytes(for: request)
        } catch {
            throw LiveAnswerFailure.unavailable
        }
        let http = response as? HTTPURLResponse
        let contentType = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("text/event-stream") {
            return try await consumeSSE(bytes, onPiece: onPiece)
        }

        var data = Data()
        for try await byte in bytes {
            data.append(byte)
        }
        if isNotConfigured(data) { throw LiveAnswerFailure.notConfigured }
        guard let http, (200...299).contains(http.statusCode) else {
            throw LiveAnswerFailure.unavailable
        }
        let text = stringField(data, keys: ["answer", "text", "result", "response", "message", "content"]) ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "not_configured" {
            throw LiveAnswerFailure.notConfigured
        }
        return SearchResult(text: text, streamed: false)
    }

    private static func post(url: URL, body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 90
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw LiveAnswerFailure.unavailable
        }
        if isNotConfigured(data) { throw LiveAnswerFailure.notConfigured }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw LiveAnswerFailure.unavailable
        }
        return data
    }

    private static func consumeSSE(
        _ bytes: URLSession.AsyncBytes,
        onPiece: (SSEPiece) -> Void
    ) async throws -> SearchResult {
        var accumulated = ""
        var streamed = false
        for try await line in bytes.lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            if let data = payload.data(using: .utf8), isNotConfigured(data) {
                throw LiveAnswerFailure.notConfigured
            }
            if let data = payload.data(using: .utf8),
               let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = event["type"] as? String {
                switch type {
                case "error":
                    if event["code"] as? String == "no_ai_configured" { throw LiveAnswerFailure.notConfigured }
                    throw LiveAnswerFailure.server("The AI service returned an error")
                case "token": break
                case "text_end": onPiece(.textEnded); continue
                case "image_pending": onPiece(.drawing(event["title"] as? String ?? "Diagram")); continue
                case "image_error": onPiece(.diagramFailed); continue
                case "image":
                    if let id = event["diagram_id"] as? String { onPiece(.diagram(id: id, title: event["title"] as? String ?? "Diagram")) }
                    continue
                case "end":
                    if let value = event["confidence"] as? Double { onPiece(.confidence(value)) }
                    continue
                default: continue
                }
            }
            switch ssePiece(String(payload)) {
            case .token(let text):
                streamed = true
                accumulated += text
                onPiece(.token(text))
            case .full(let text):
                streamed = true
                accumulated = text
                onPiece(.full(text))
            default:
                break
            }
        }
        return SearchResult(text: accumulated, streamed: streamed)
    }

    private static func ssePiece(_ payload: String) -> SSEPiece? {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return payload.isEmpty ? nil : .token(payload)
        }
        if let choices = obj["choices"] as? [[String: Any]], let choice = choices.first {
            if let delta = choice["delta"] as? [String: Any],
               let content = delta["content"] as? String, !content.isEmpty {
                return .token(content)
            }
            if let text = choice["text"] as? String, !text.isEmpty {
                return .token(text)
            }
        }
        for key in ["token", "delta", "content"] {
            if let text = obj[key] as? String, !text.isEmpty { return .token(text) }
        }
        for key in ["answer", "text", "result", "response", "message"] {
            if let text = obj[key] as? String, !text.isEmpty { return .full(text) }
        }
        return nil
    }

    private static func isNotConfigured(_ data: Data) -> Bool {
        let raw = String(data: data, encoding: .utf8)?.lowercased() ?? ""
        guard raw.contains("not_configured") else { return false }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["error", "code", "status", "detail"] {
                if let value = obj[key] as? String, value.lowercased().contains("not_configured") {
                    return true
                }
            }
            let answerKeys = ["answer", "text", "result", "message", "content"]
            let hasAnswer = answerKeys.contains { obj[$0] is String }
            if !hasAnswer { return true }
            for key in answerKeys {
                if let value = obj[key] as? String,
                   value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "not_configured" {
                    return true
                }
            }
            return false
        }
        return true
    }

    private static func stringField(_ data: Data, keys: [String]) -> String? {
        if let raw = try? JSONDecoder().decode(String.self, from: data) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if raw.isEmpty || raw.hasPrefix("{") || raw.hasPrefix("[") { return nil }
            return raw
        }
        if let nested = obj["data"] as? [String: Any], let found = firstString(nested, keys: keys) {
            return found
        }
        if let found = firstString(obj, keys: keys) { return found }
        if let choices = obj["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any],
           let content = message["content"] as? String,
           !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return content
        }
        return nil
    }

    private static func firstString(_ obj: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = obj[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

final class PCM16Encoder {
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    init() {
        targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 24_000,
            channels: 1,
            interleaved: true
        )!
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }
        if converter == nil || sourceFormat != buffer.format {
            sourceFormat = buffer.format
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(capacity, 32)) else {
            return nil
        }
        var error: NSError?
        var didProvide = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvide = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status != .error, let samples = output.int16ChannelData else { return nil }
        let count = Int(output.frameLength)
        guard count > 0 else { return nil }
        return Data(bytes: samples[0], count: count * MemoryLayout<Int16>.size)
    }
}
