import Foundation

public struct AgentReply: Sendable {
    public let text: String
    public var image: String?
    public var failed = false

    public init(text: String, image: String? = nil, failed: Bool = false) {
        self.text = text
        self.image = image
        self.failed = failed
    }

    public static func json(_ value: Any) throws -> Self {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return Self(text: String(decoding: data, as: UTF8.self))
    }
}

public struct AgentToolSpec {
    public let name: String
    public let description: String
    public let schema: [String: Any]

    init(_ name: String, _ description: String, _ fields: String = "", required: [String] = []) {
        self.name = "workos_" + name
        self.description = description
        var properties = [String: Any]()
        for field in fields.split(separator: " ").map(String.init) {
            let number = ["x", "y", "toX", "toY", "dx", "dy", "width", "height", "index"].contains(field)
            properties[field] = ["type": number ? "number" : "string"]
        }
        schema = ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }
}

public typealias AgentArguments = [String: Any]


@MainActor public protocol AgentChannel: AnyObject {
    var exited: Bool { get }
    var starting: Bool { get }
    var onChange: (() -> Void)? { get set }
    var onOutput: ((Data) -> Void)? { get set }
    func start()
    func close()
    func sendFrame(_ data: Data) async throws
}

@MainActor public protocol AgentHost: AnyObject {
    var profile: AgentProfile { get }
    var project: String { get }
    func call(_ name: String, data: Data) async -> AgentReply
}

/// Installed profiles supply instructions and tool descriptions. API names,
/// argument types, launch commands and permission decisions stay in signed code.
public struct AgentProfile: Sendable {
    public let instructions: String
    public let codex: String
    public let claude: String
    private let descriptions: [String: String]

    public init(data: Data) throws {
        struct Payload: Decodable {
            let version: Int
            let instructions, codex, claude: String
            let tools: [String: String]
        }
        guard data.count <= 65536 else { throw CocoaError(.fileReadCorruptFile) }
        let info = try JSONDecoder().decode(Payload.self, from: data)
        instructions = info.instructions
        codex = info.codex
        claude = info.claude
        descriptions = info.tools
        let fields = [instructions, codex, claude] + Array(descriptions.values)
        guard info.version == 1, Set(catalog.map { String($0.name.dropFirst(7)) }) == Set(descriptions.keys),
              fields.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2048 && !$0.contains("\0") })
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    public static func load(_ directory: URL) throws -> Self {
        try Self(data: Data(contentsOf: directory.appendingPathComponent("agent.json")))
    }

    public var catalog: [AgentToolSpec] { [
        .init("desktop", descriptions["desktop"] ?? "desktop"),
        .init("screenshot", descriptions["screenshot"] ?? "screenshot"),
        .init("pointer", descriptions["pointer"] ?? "pointer",
              "action frame x y toX toY dx dy", required: ["action", "frame", "x", "y"]),
        .init("keyboard", descriptions["keyboard"] ?? "keyboard", "text key modifiers"),
        .init("apps", descriptions["apps"] ?? "apps", "action app window x y width height", required: ["action"]),
        .init("browser", descriptions["browser"] ?? "browser", "action url index", required: ["action"]),
        .init("files", descriptions["files"] ?? "files", "action path text revision from to", required: ["action"]),
        .init("code", descriptions["code"] ?? "code", "path"),
        .init("shell", descriptions["shell"] ?? "shell", "command", required: ["command"]),
        .init("process", descriptions["process"] ?? "process", "action job", required: ["action", "job"])
    ] }
}
