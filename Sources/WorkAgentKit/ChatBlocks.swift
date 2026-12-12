import Foundation

extension WorkAgentCodex {
    /// Only display fields go to chat. Do not forward raw tool arguments, hidden
    /// reasoning, hook instructions, or base64 payloads into text or history titles.
    static func display(_ item: AgentArguments) -> [Message] {
        guard let type = item["type"] as? String else { return [.block("Unsupported item", "")] }
        func field(_ key: String) -> String { item[key] as? String ?? "" }
        func block(_ title: String, _ text: String = "") -> [Message] { [.block(title, text)] }
        let status = item["success"] as? Bool == false ? "failed" : field("status")
        switch type {
        case "userMessage":
            let parts = item["content"] as? [AgentArguments] ?? []
            return parts.flatMap { part -> [Message] in
                switch part["type"] as? String {
                case "image", "localImage", "inputImage":
                    return [image(part)]
                case "skill", "mention":
                    return [.user(part["name"] as? String ?? "Reference")]
                default:
                    return [.user(part["text"] as? String ?? "Attachment")]
                }
            }
        case "agentMessage":
            let text = field("text")
            return text.isEmpty ? [] : [.delta(text), .completed]
        case "plan": return block("Plan", field("text"))
        case "reasoning":
            let summary = (item["summary"] as? [String] ?? []).joined(separator: "\n")
            return summary.isEmpty ? [] : block("Summary", summary)
        case "commandExecution":
            return block("Command " + status, [field("command"), field("aggregatedOutput")].filter { !$0.isEmpty }.joined(separator: "\n"))
        case "fileChange":
            let changes = item["changes"] as? [AgentArguments] ?? []
            return block("File changes", changes.map { [$0["path"] as? String, $0["diff"] as? String].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n"))
        case "mcpToolCall", "dynamicToolCall", "functionCallOutput":
            let tool = field("tool").isEmpty ? field("name") : field("tool")
            let title = tool.replacingOccurrences(of: "workos_", with: "").replacingOccurrences(of: "_", with: " ")
            let result = item["result"] as? AgentArguments
            let parts = (item["contentItems"] ?? result?["content"] ?? item["output"]) as? [AgentArguments] ?? []
            let output = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            let detail = [status, output.isEmpty ? field("output") : output].filter { !$0.isEmpty }.joined(separator: "\n")
            var messages = block(title.isEmpty ? "Tool" : title.prefix(1).uppercased() + title.dropFirst(), detail)
            for part in parts where ["image", "inputImage"].contains(part["type"] as? String ?? "") {
                messages.append(image(part))
            }
            return messages
        case "webSearch": return block("Web search", field("query"))
        case "imageView": return block("Image", field("path"))
        case "imageGeneration": return block("Generated image", [field("savedPath"), field("failure"), status].filter { !$0.isEmpty }.joined(separator: "\n"))
        case "enteredReviewMode", "exitedReviewMode": return block("Review", field("review"))
        case "collabAgentToolCall", "subAgentActivity": return block("Agent", field("tool") + status)
        case "sleep": return block("Wait")
        case "hookPrompt": return block("Hook")
        case "contextCompaction": return block("Context compacted")
        default: return block("Unsupported item", String(type.prefix(64)))
        }
    }

    private static func image(_ part: AgentArguments) -> Message {
        if let url = (part["imageUrl"] ?? part["url"]) as? String, url.hasPrefix("data:image/"),
           let comma = url.firstIndex(of: ","), url[..<comma].hasSuffix(";base64"), url.utf8.count <= 4_194_304 {
            return .image(String(url[url.index(after: comma)...]))
        }
        if let data = part["data"] as? String, data.utf8.count <= 4_194_304 { return .image(data) }
        // Never fetch remote URLs or resolve model-supplied paths.
        return .block("Image attachment", part["path"] as? String ?? "Preview unavailable")
    }
}
