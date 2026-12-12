import Foundation

/// The app server owns account and conversation state. Commands are never
/// interpolated into the login shell, and the developer's CLI config is separate.
@MainActor
public final class WorkAgentCodex {
    private let tools: AgentHost
    private let tab: AgentChannel
    private let resumeID: String?
    private var buffer = Data()
    private var started = false
    private var stopped = false
    private var inTurn = false
    private var resumeRetries = 0
    private static var shutdown: Task<Void, Never>?
    private var next = 0
    private var callbacks = [Int: (AgentArguments) -> Void]()
    private var thread: String?
    private var streamed = false
    private var cursor: String?
    private var loadingHistory = false
    private var historyRequest: Int?
    private let pageOptions: AgentArguments = ["limit": 8, "sortDirection": "desc", "itemsView": "full"]
    public var earlier: (([Message], Bool) -> Void)?
    public var hasEarlier: Bool { cursor != nil }
    private var writes = [Data]()
    private var writer: Task<Void, Never>?
    public enum Setup: Equatable {
        case downloading(Int), installing, connecting, requestingCode, deviceCode(String), openingThread
    }
    public var setup: ((Setup) -> Void)?
    /// Typed events for transcript renderers. The text stream remains available to CLI clients.
    public enum Message: Equatable {
        case user(String), delta(String), completed, failure(String), block(String, String), image(String)
    }
    public var message: (Message) -> Void = { _ in }
    public var output: (String) -> Void = { _ in }
    public var ready: (Bool) -> Void = { _ in }
    public var signIn: (URL?) -> Void = { _ in }
    public var onThread: (String) -> Void = { _ in }
    public var ended: (String) -> Void = { _ in }

    public init(tools: AgentHost, resumeID: String?, fixture: String? = nil, channel: (String) -> AgentChannel) {
        self.tools = tools
        self.resumeID = resumeID
        // The guest cannot run the pinned WebSocket client's rustls provider.
        // Use Codex's HTTPS transport, retaining its own login and endpoint selection.
        var flags = "-c 'model_provider=\"openai_http\"' -c 'model_providers.openai_http={name=\"OpenAI\",requires_openai_auth=true,wire_api=\"responses\",supports_websockets=false}'"
        #if DEBUG
        if let fixture, let url = URL(string: fixture), url.host == "127.0.0.1", let port = url.port {
            flags = "-c 'model_provider=\"fixture\"' -c 'model_providers.fixture={name=\"Fixture\",base_url=\"http://127.0.0.1:\(port)/v1\",wire_api=\"responses\",supports_websockets=false}'"
        }
        #endif
        let command = """
        set -e
        export PATH=/usr/local/lib/workos/bin:$PATH
        umask 077
        export CODEX_HOME=/root/.workagent/codex
        mkdir -p "$CODEX_HOME"
        cd "$CODEX_HOME"
        binary=$(codex --workagent-install)
        # Limit key exchange to groups supported in the guest. Keep the default CA checks.
        export OPENSSL_CONF="$CODEX_HOME/workagent-openssl.cnf"
        conf=$(mktemp "$CODEX_HOME/.openssl.XXXXXX")
        printf '%s\\n' 'openssl_conf = init' '[init]' 'ssl_conf = ssl' '[ssl]' 'system_default = defaults' '[defaults]' 'Groups = X25519:P-256' >"$conf"
        mv -fT "$conf" "$OPENSSL_CONF"
        stty raw -echo
        printf 'WORKAGENT_READY\\n'
        exec "$binary" --no-daemon \(flags) --disable shell_tool --disable shell_snapshot app-server --stdio 2>/dev/null
        """
        tab = channel(command)
        tab.onOutput = { [weak self] in self?.receive($0) }
        tab.onChange = { [weak self] in
            guard let self, !stopped, tab.exited else { return }
            ended("Codex exited. Check Linux and the provider installation.")
        }
    }

    public func start() {
        Task { [weak self, previous = Self.shutdown] in
            await previous?.value
            guard let self, !stopped else { return }
            tab.start()
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        writer?.cancel()
        callbacks.removeAll()
        writes.removeAll()
        tab.onChange = nil
        tab.onOutput = nil
        guard let thread, !inTurn, !tab.exited else { tab.close(); return }
        // Let the idle App Server flush history and release the thread lock
        // before another session resumes it. Never accept more tool requests.
        Self.shutdown = Task { [tab] in
            defer { tab.close() }
            var closed = false
            var bytes = Data()
            tab.onOutput = { chunk in
                bytes.append(chunk)
                while let end = bytes.firstIndex(of: 10) {
                    let event = try? JSONSerialization.jsonObject(with: Data(bytes[..<end])) as? AgentArguments
                    bytes.removeSubrange(...end)
                    if event?["method"] as? String == "thread/closed" { closed = true }
                }
            }
            do {
                var data = try JSONSerialization.data(withJSONObject: [
                    "id": "stop", "method": "thread/unsubscribe", "params": ["threadId": thread]
                ] as AgentArguments)
                data.append(10)
                try await tab.sendFrame(data)
                for _ in 0..<60 {
                    if closed || tab.exited { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
            } catch { return }
        }
    }

    private func send(_ object: AgentArguments) {
        guard !stopped, var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        writes.append(data)
        guard writer == nil else { return }
        writer = Task { [weak self] in
            guard let self else { return }
            defer { writer = nil }
            do {
                while !writes.isEmpty {
                    if tab.starting { try await Task.sleep(for: .milliseconds(10)); continue }
                    try await tab.sendFrame(writes.removeFirst())
                }
            } catch { if !stopped { ended("Codex connection interrupted.") } }
        }
    }

    private func request(_ method: String, _ params: AgentArguments, complete: @escaping (AgentArguments) -> Void) {
        next += 1
        callbacks[next] = complete
        send(["id": next, "method": method, "params": params])
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        guard buffer.count < 16 * 1024 * 1024 else { ended("Codex message too large."); return }
        // BusyBox redraws its progress line using carriage returns. Once the
        // server is running, consume only newline-delimited protocol frames.
        while !stopped, let end = started ? buffer.firstIndex(of: 10) : buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            if !started {
                if String(decoding: line, as: UTF8.self) == "WORKAGENT_READY" {
                    started = true
                    setup?(.connecting)
                    request("initialize", ["clientInfo": ["name": "workagent", "version": "1"],
                                           "capabilities": ["experimentalApi": true]]) { [weak self] _ in
                        self?.send(["method": "initialized", "params": [:]])
                        self?.account()
                    }
                } else {
                    let text = String(decoding: line, as: UTF8.self)
                    if let setup {
                        if text.hasPrefix("codex.tgz"), let end = text.firstIndex(of: "%"),
                           let percent = Int(text[..<end].dropFirst("codex.tgz".count).trimmingCharacters(in: .whitespaces)),
                           (0...100).contains(percent) {
                            setup(.downloading(percent))
                        } else if text.hasSuffix("codex.tgz: OK") {
                            setup(.installing)
                        }
                    } else if !text.isEmpty { output(text + "\n") }
                }
            } else if let message = try? JSONSerialization.jsonObject(with: line) as? AgentArguments {
                handle(message)
            }
        }
    }

    private func account() {
        request("account/read", ["refreshToken": false]) { [weak self] result in
            guard let self else { return }
            if result["account"] is AgentArguments || result["requiresOpenaiAuth"] as? Bool == false {
                openThread()
            } else {
                setup?(.requestingCode)
                request("account/login/start", ["type": "chatgptDeviceCode"]) { [weak self] login in
                    guard let url = login["verificationUrl"] as? String, let code = login["userCode"] as? String else {
                        self?.ended("Device sign-in unavailable."); return
                    }
                    guard let target = URL(string: url), target.scheme == "https", target.host != nil,
                          target.user == nil, target.password == nil, !code.isEmpty else {
                        self?.ended("Device sign-in unavailable."); return
                    }
                    self?.signIn(target)
                    if let setup = self?.setup { setup(.deviceCode(code)) }
                    else { self?.output("\nSign in with ChatGPT in a browser\n\(url)\nDevice code  \(code)\n") }
                }
            }
        }
    }

    private func openThread() {
        setup?(.openingThread)
        let specs = tools.profile.catalog.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] as AgentArguments }
        var params: AgentArguments = [
            "sandbox": "read-only", "approvalPolicy": "never",
            "developerInstructions": tools.profile.instructions + " Active project is \(tools.project)."
        ]
        if let resumeID {
            params["threadId"] = resumeID
            params["excludeTurns"] = true
            params["initialTurnsPage"] = pageOptions
        }
        else { params["environments"] = []; params["dynamicTools"] = specs }
        request(resumeID == nil ? "thread/start" : "thread/resume", params) { [weak self] result in
            guard let self, let info = result["thread"] as? AgentArguments, let id = info["id"] as? String else { return }
            thread = id
            onThread(id)
            let page = result["initialTurnsPage"] as? AgentArguments
            cursor = page?["nextCursor"] as? String
            let turns = (page?["data"] ?? info["turns"]) as? [AgentArguments] ?? []
            for event in Self.history(page == nil ? turns : Array(turns.reversed())) {
                message(event)
                switch event {
                case .user(let text): output("\nYou   " + text + "\n")
                case .delta(let text): output("\n" + text + "\n")
                default: break
                }
            }
            if setup == nil { output("\nCodex is ready.\n") }
            ready(true)
        }
    }

    private static func history(_ turns: [AgentArguments]) -> [Message] {
        var events: [Message] = []
        for turn in turns {
            for item in turn["items"] as? [AgentArguments] ?? [] { events += display(item) }
            if let error = turn["error"] as? AgentArguments { events.append(.failure(error["message"] as? String ?? "Turn failed.")) }
        }
        return events
    }

    public func loadEarlier() {
        guard !stopped, !loadingHistory, let thread, let cursor else { return }
        loadingHistory = true
        var params = pageOptions
        params["cursor"] = cursor
        params["threadId"] = thread
        historyRequest = next + 1
        request("thread/turns/list", params) { [weak self] page in
            guard let self else { return }
            historyRequest = nil
            loadingHistory = false
            self.cursor = page["nextCursor"] as? String
            if self.cursor == cursor { self.cursor = nil }
            let turns = page["data"] as? [AgentArguments] ?? []
            earlier?(Self.history(Array(turns.reversed())), hasEarlier)
        }
    }

    public func prompt(_ text: String) {
        guard let thread, !stopped, !inTurn else { return }
        inTurn = true
        ready(false)
        streamed = false
        message(.user(text))
        output("\nYou   \(text)\n\n")
        request("turn/start", ["threadId": thread, "environments": [], "input": [["type": "text", "text": text]]]) { _ in }
    }

    private func handle(_ message: AgentArguments) {
        guard let method = message["method"] as? String else {
            guard let id = message["id"] as? Int, let complete = callbacks.removeValue(forKey: id) else { return }
            if let error = message["error"] as? AgentArguments {
                if id == historyRequest {
                    historyRequest = nil
                    loadingHistory = false
                    earlier?([.failure("Couldn’t load earlier messages. Try again.")], true)
                    return
                }
                let reason = error["message"] as? String ?? "Codex request failed."
                if resumeID != nil, thread == nil, reason.contains("failed to acquire thread writer lock"), resumeRetries < 2 {
                    resumeRetries += 1
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, !stopped else { return }
                        openThread()
                    }
                } else { ended(reason) }
            } else { complete(message["result"] as? AgentArguments ?? [:]) }
            return
        }
        let params = message["params"] as? AgentArguments ?? [:]
        if let id = message["id"] {
            guard method == "item/tool/call", let thread, params["threadId"] as? String == thread,
                  let tool = params["tool"] as? String, let args = params["arguments"] as? AgentArguments,
                  let data = try? JSONSerialization.data(withJSONObject: args) else {
                send(["id": id, "error": ["code": -32601, "message": "Use the WorkOS tools."]]); return
            }
            Task { [weak self] in
                guard let self else { return }
                let reply = await tools.call(tool, data: data)
                var content = [["type": "inputText", "text": reply.text]]
                if let image = reply.image { content.append(["type": "inputImage", "imageUrl": "data:image/jpeg;base64," + image]) }
                send(["id": id, "result": ["success": !reply.failed, "contentItems": content]])
            }
            return
        }
        switch method {
        case "account/login/completed":
            signIn(nil)
            if params["success"] as? Bool == true { openThread() } else { ended("Sign-in failed. Start again to retry.") }
        case "item/agentMessage/delta":
            if let delta = params["delta"] as? String { streamed = true; self.message(.delta(delta)); output(delta) }
        case "item/completed":
            if let item = params["item"] as? AgentArguments, item["type"] as? String == "agentMessage" {
                if !streamed, let text = item["text"] as? String { self.message(.delta(text)); output(text) }
                self.message(.completed)
                streamed = false
                output("\n")
            } else if let item = params["item"] as? AgentArguments, item["type"] as? String != "userMessage" {
                Self.display(item).forEach(self.message)
            }
        case "turn/completed":
            if streamed { self.message(.completed); streamed = false }
            inTurn = false
            if let turn = params["turn"] as? AgentArguments, let error = turn["error"] as? AgentArguments {
                let reason = error["message"] as? String ?? "Turn failed."
                self.message(.failure(reason))
                output("\n" + reason + "\n")
            }
            ready(true)
        default: break
        }
    }
}
