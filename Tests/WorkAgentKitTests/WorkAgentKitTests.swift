import XCTest
@testable import WorkAgentKit

final class WorkAgentKitTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Runtime")

    func testProfileAndClaudeLaunch() throws {
        let profile = try AgentProfile.load(root)
        let tools = profile.catalog
        XCTAssertEqual(Set(tools.map(\.name)).count, 10)
        for tool in tools {
            XCTAssertNotEqual(tool.description, String(tool.name.dropFirst(7)))
            XCTAssertTrue(JSONSerialization.isValidJSONObject(tool.schema))
        }
        let command = try profile.claudeCommand(url: "http://127.0.0.1:1234/mcp", token: "a'b", resuming: true)
        XCTAssertTrue(command.contains("--strict-mcp-config"))
        XCTAssertTrue(command.contains("--resume"))
        XCTAssertTrue(command.contains("--dns-result-order=ipv4first --no-network-family-autoselection"))
        XCTAssertTrue(command.contains("--append-system-prompt"))
        XCTAssertTrue(command.contains("export ENABLE_TOOL_SEARCH=false"))
        XCTAssertTrue(command.contains("WORKAGENT_BROWSER_URL='http://127.0.0.1:1234/browser'"))
        XCTAssertTrue(command.contains("a'\\''b"))
        XCTAssertFalse(command.contains("--dangerously-skip-permissions"))
    }

    #if os(macOS)
    func testPackagedControlSkill() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = root.deletingLastPathComponent()
        for args in [["python3", "scripts/package.py"], ["unzip", "-q", "dist/WorkAgent-v1.zip", "-d", directory.path]] {
            let process = Process()
            process.currentDirectoryURL = repo
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let profile = try AgentProfile.load(directory)
        let path = "skills/workos-control/SKILL.md"
        let source = try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8), source)
        let body = try XCTUnwrap(source.components(separatedBy: "\n---\n").last)
        XCTAssertEqual(profile.instructions, body.trimmingCharacters(in: .whitespacesAndNewlines))
        for tool in profile.catalog { XCTAssertTrue(profile.instructions.contains(tool.name)) }
    }
    #endif

    func testIncompatibleProfile() throws {
        let data = try Data(contentsOf: root.appendingPathComponent("agent.json"))
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload["version"] = 2
        XCTAssertThrowsError(try AgentProfile(data: JSONSerialization.data(withJSONObject: payload)))
        payload["version"] = 1
        payload["tools"] = ["unknown": "foo"]
        XCTAssertThrowsError(try AgentProfile(data: JSONSerialization.data(withJSONObject: payload)))
    }

    @MainActor func testCodexUsesOriginalAccountOverHTTPS() throws {
        let host = try Host(profile: AgentProfile.load(root))
        var command = ""
        _ = WorkAgentCodex(tools: host, resumeID: nil) {
            command = $0
            return Channel()
        }
        XCTAssertTrue(command.contains("requires_openai_auth=true"))
        XCTAssertTrue(command.contains("supports_websockets=false"))
        XCTAssertTrue(command.contains("Groups = X25519:P-256"))
        XCTAssertTrue(command.contains("--disable shell_tool --disable shell_snapshot"))
        XCTAssertFalse(command.contains("base_url"))
        XCTAssertFalse(command.contains("API_KEY"))
    }

    @MainActor func testSetupEventsKeepDownloadAndDeviceCodeOutOfChat() throws {
        let tab = Channel()
        let host = try Host(profile: AgentProfile.load(root))
        let codex = WorkAgentCodex(tools: host, resumeID: nil) { _ in tab }
        defer { codex.stop() }
        var stages: [WorkAgentCodex.Setup] = []
        var text = ""
        codex.setup = { stages.append($0) }
        codex.output = { text += $0 }
        func feed(_ message: String) { tab.onOutput?(Data(message.utf8)) }
        feed("Connecting to registry\nsaving to /tmp/codex.tgz\rco")
        feed("dex.tgz   12% |==    \rcodex.tgz  100% |======\r\n/tmp/codex.tgz: OK\nWORKAGENT_READY\n")
        feed("{\"id\":1,\"result\":{}}\n{\"id\":2,\"result\":{\"account\":null}}\n")
        feed("{\"id\":3,\"result\":{\"verificationUrl\":\"https://example.invalid/device\",\"userCode\":\"demo\"}}\n")
        XCTAssertEqual(stages, [.downloading(12), .downloading(100), .installing, .connecting, .requestingCode, .deviceCode("demo")])
        XCTAssertTrue(text.isEmpty)
        feed("{\"method\":\"account/login/completed\",\"params\":{\"success\":true}}\n")
        feed("{\"id\":4,\"result\":{\"thread\":{\"id\":\"test\"}}}\n")
        feed("{\"method\":\"item/agentMessage/delta\",\"params\":{\"delta\":\"Ready\"}}\n")
        XCTAssertEqual(stages.last, .openingThread)
        XCTAssertEqual(text, "Ready")
    }

    @MainActor func testChatEventsKeepRolesAndDoNotDuplicateStreamedMessages() throws {
        let tab = Channel()
        let codex = WorkAgentCodex(tools: try Host(profile: AgentProfile.load(root)), resumeID: "old") { _ in tab }
        defer { codex.stop() }
        var events: [WorkAgentCodex.Message] = []
        codex.message = { events.append($0) }
        func feed(_ text: String) { tab.onOutput?(Data((text + "\n").utf8)) }
        feed("WORKAGENT_READY")
        feed(#"{"id":1,"result":{}}"#)
        feed(#"{"id":2,"result":{"account":{}}}"#)
        feed(#"{"id":3,"result":{"thread":{"id":"old","turns":[{"items":[{"type":"userMessage","content":[{"text":"Hello"}]},{"type":"agentMessage","text":"Welcome"}]}]}}}"#)
        codex.prompt("Continue")
        feed(#"{"method":"item/agentMessage/delta","params":{"delta":"You   still there?"}}"#)
        feed(#"{"method":"item/completed","params":{"item":{"type":"agentMessage","text":"You   still there?"}}}"#)
        XCTAssertEqual(events, [.user("Hello"), .delta("Welcome"), .completed, .user("Continue"), .delta("You   still there?"), .completed])
    }

    @MainActor func testAuthenticatedBrowserHandoff() async throws {
        let host = try Host(profile: AgentProfile.load(root))
        let server = try AgentMCPServer()
        defer { server.stop() }
        let address = try await server.start(host)
        let url = try XCTUnwrap(URL(string: address)?.deletingLastPathComponent().appendingPathComponent("browser"))
        var accepted: [URL] = []
        server.onSignIn = { accepted.append($0) }
        for (link, authorized, code) in [("https://claude.ai/oauth/authorize", true, 200),
                                        ("https://claude.ai.example.org/", true, 403),
                                        ("https://claude.ai/", false, 403),
                                        ("http://claude.ai/", true, 403)] {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            if authorized { request.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization") }
            request.httpBody = Data(link.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, code)
        }
        XCTAssertEqual(accepted.map(\.absoluteString), ["https://claude.ai/oauth/authorize"])
    }
}

@MainActor private final class Host: AgentHost {
    let profile: AgentProfile
    let project = "home"
    init(profile: AgentProfile) { self.profile = profile }
    func call(_ name: String, data: Data) async -> AgentReply { AgentReply(text: "Denied", failed: true) }
}

@MainActor private final class Channel: AgentChannel {
    var exited = false
    var starting = false
    var onChange: (() -> Void)?
    var onOutput: ((Data) -> Void)?
    func start() {}
    func close() {}
    func sendFrame(_ data: Data) async throws {}
}
