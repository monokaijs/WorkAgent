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
        XCTAssertTrue(command.contains("WORKAGENT_BROWSER_URL='http://127.0.0.1:1234/browser'"))
        XCTAssertTrue(command.contains("a'\\''b"))
        XCTAssertFalse(command.contains("--dangerously-skip-permissions"))
    }

    func testIncompatibleProfile() throws {
        let data = try Data(contentsOf: root.appendingPathComponent("agent.json"))
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload["version"] = 2
        XCTAssertThrowsError(try AgentProfile(data: JSONSerialization.data(withJSONObject: payload)))
        payload["version"] = 1
        payload["tools"] = ["unknown": "foo"]
        XCTAssertThrowsError(try AgentProfile(data: JSONSerialization.data(withJSONObject: payload)))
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
