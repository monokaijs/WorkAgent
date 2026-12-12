import Foundation
import MCP
import Network

/// One loopback listener per grant. No tokens in URLs, persistent preferences or web bridges.
@MainActor
public final class AgentMCPServer {
    private let server = Server(name: "WorkOS", version: "1", capabilities: .init(tools: .init()))
    private let transport = StatelessHTTPServerTransport()
    private let listener: NWListener
    private var connections = [ObjectIdentifier: NWConnection]()
    private var ready: CheckedContinuation<String, Error>?
    private var stopped = false
    public let token = UUID().uuidString + UUID().uuidString
    /// Expose the link to a native confirmation button. Never launch a system browser.
    public var onSignIn: ((URL) -> Void)?
    /// Index submitted Claude conversations by their native session ID.
    public var onChat: ((UUID, String) -> Void)?
    /// Claude can display its prompt before it asks for the WorkOS catalog.
    public var onToolsListed: (() -> Void)?
    public private(set) var toolsListed = false

    private func didListTools() {
        guard !stopped, !toolsListed else { return }
        toolsListed = true
        onToolsListed?()
    }

    public init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    public func start(_ tools: AgentHost) async throws -> String {
        let descriptions = try tools.profile.catalog.map { spec in
            Tool(name: spec.name, description: spec.description,
                 inputSchema: try JSONDecoder().decode(Value.self, from: JSONSerialization.data(withJSONObject: spec.schema)))
        }
        await server.withMethodHandler(ListTools.self) { [weak self] _ in
            await self?.didListTools()
            return .init(tools: descriptions)
        }
        await server.withMethodHandler(CallTool.self) { [weak tools] request in
            let data = try JSONEncoder().encode(request.arguments ?? [:])
            guard let tools else { throw MCPError.connectionClosed }
            let reply = await tools.call(request.name, data: data)
            var content: [Tool.Content] = [.text(text: reply.text, annotations: nil, _meta: nil)]
            if let image = reply.image {
                content.append(.image(data: image, mimeType: "image/jpeg", annotations: nil, _meta: nil))
            }
            return .init(content: content, isError: reply.failed)
        }
        try await server.start(transport: transport)
        guard !stopped else { await server.stop(); throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port else { stop(); return }
                        ready?.resume(returning: "http://127.0.0.1:\(port.rawValue)/mcp")
                        ready = nil
                    case .failed(let error):
                        ready?.resume(throwing: error)
                        ready = nil
                        stop()
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !self.stopped, self.connections.count < 16 else { connection.cancel(); return }
                    connections[ObjectIdentifier(connection)] = connection
                    connection.start(queue: .main)
                    receive(connection, Data())
                    DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self, weak connection] in
                        if let connection { self?.close(connection) }
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        ready?.resume(throwing: CancellationError())
        ready = nil
        listener.cancel()
        for connection in connections.values { close(connection) }
        Task { [server] in await server.stop() }
    }

    private func close(_ c: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(c))
        c.cancel()
    }

    // A single fixed-length POST per connection. The SDK handles MCP negotiation,
    // content validation, JSON-RPC dispatch, notifications and error responses.
    private func receive(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] bytes, _, done, error in
            MainActor.assumeIsolated { [weak self] in
                guard let self, !self.stopped, error == nil, let bytes, !bytes.isEmpty else {
                    self?.close(c); return
                }
                var data = buffer
                data.append(bytes)
                guard let end = data.range(of: Data("\r\n\r\n".utf8))?.upperBound else {
                    if done || data.count > 16384 { close(c) } else { receive(c, data) }
                    return
                }
                guard end <= 16384, let header = String(data: data.prefix(end), encoding: .utf8),
                      let port = listener.port else { close(c); return }
                let lines = header.components(separatedBy: "\r\n")
                var headers = [String: String]()
                for line in lines.dropFirst() where !line.isEmpty {
                    guard let split = line.firstIndex(of: ":") else { close(c); return }
                    let key = line[..<split].lowercased()
                    guard headers[key] == nil else { close(c); return }
                    headers[key] = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                }
                guard headers["host"] == "127.0.0.1:\(port.rawValue)", headers["origin"] == nil,
                      headers["authorization"] == "Bearer \(token)" else { send(c, 403); return }
                let browser = lines.first == "POST /browser HTTP/1.1"
                let chat = lines.first == "POST /chat HTTP/1.1"
                guard browser || chat || lines.first == "POST /mcp HTTP/1.1" else { send(c, 405); return }
                guard headers["transfer-encoding"] == nil, let size = Int(headers["content-length"] ?? ""),
                      (1...2_097_152).contains(size), data.count <= end + size else { send(c, 400); return }
                guard data.count == end + size else {
                    if done { close(c) } else { receive(c, data) }
                    return
                }
                if chat {
                    guard size <= 2048,
                          let object = try? JSONSerialization.jsonObject(with: data.suffix(size)) as? [String: String],
                          let value = object["id"], let id = UUID(uuidString: value),
                          let title = object["title"], title.utf8.count <= 512 else { send(c, 400); return }
                    onChat?(id, title)
                    send(c, 200, Data("{}".utf8))
                    return
                }
                if browser {
                    guard size <= 8192, let link = String(data: data.suffix(size), encoding: .utf8),
                          let url = URL(string: link), url.scheme == "https", let host = url.host?.lowercased(),
                          url.user == nil, url.password == nil, url.port == nil || url.port == 443,
                          ["claude.ai", "claude.com", "anthropic.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
                          let onSignIn else { send(c, 403); return }
                    onSignIn(url)
                    send(c, 200, Data("{}".utf8))
                    return
                }
                let request = MCP.HTTPRequest(method: "POST", headers: headers, body: Data(data.suffix(size)), path: "/mcp")
                Task {
                    let response = await self.transport.handleRequest(request)
                    if !self.stopped { self.send(c, response.statusCode, response.bodyData ?? Data()) }
                }
            }
        }
    }

    private func send(_ c: NWConnection, _ status: Int, _ body: Data = Data()) {
        var data = Data("HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\nContent-Type: application/json\r\nAllow: POST\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        data.append(body)
        c.send(content: data, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in self?.close(c) }
        })
    }
}
