import Foundation

extension AgentProfile {
    public func claudeCommand(url: String, token: String, resuming: Bool, sessionID: UUID? = nil) throws -> String {
        let config = ["mcpServers": ["workos": ["type": "http", "url": url,
                                               "headers": ["Authorization": "Bearer " + token]] as AgentArguments]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: config, options: [.withoutEscapingSlashes]), as: UTF8.self)
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Claude owns history, including sessions switched from the terminal.
        // Report a short title only after the user actually submits a prompt.
        let hook = """
        const http = require("http");
        const input = JSON.parse(require("fs").readFileSync(0, "utf8"));
        const body = JSON.stringify({id:input.session_id, title:String(input.prompt || "").slice(0, 96)});
        const url = process.env.WORKAGENT_BROWSER_URL.replace(/browser$/, "chat");
        const request = http.request(url, {method:"POST",headers:{
          "Authorization":"Bearer "+process.env.WORKAGENT_BROWSER_TOKEN,"Content-Length":Buffer.byteLength(body)
        }}, response => response.resume());
        request.on("error",()=>{}).setTimeout(1500,()=>request.destroy()).end(body);
        """
        let command = "workos-dev node -e " + quote(hook) + " 2>/dev/null || true"
        let settings = ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": command, "timeout": 5] as AgentArguments]]]]]
        let options = String(decoding: try JSONSerialization.data(withJSONObject: settings), as: UTF8.self)
        let resume = sessionID.map { "--resume " + $0.uuidString.lowercased() } ?? (resuming ? "--resume" : "")
        return """
        set -e
        export PATH=/usr/local/lib/workos/bin:$PATH
        export BROWSER=/usr/local/lib/workos/bin/workagent-browser
        export WORKAGENT_BROWSER_URL=\(quote(String(url.dropLast(4)) + "/browser"))
        export WORKAGENT_BROWSER_TOKEN=\(quote(token))
        export CLAUDE_CONFIG_DIR=/root/.workagent/claude
        export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
        # Keep all ten WorkOS tools available without deferred tool search.
        export ENABLE_TOOL_SEARCH=false
        export NODE_OPTIONS="$NODE_OPTIONS --dns-result-order=ipv4first --no-network-family-autoselection"
        umask 077
        mkdir -p "$CLAUDE_CONFIG_DIR"
        if ! (command -v node && command -v bash && command -v git && command -v rg) >/dev/null; then
            apk add nodejs bash git ripgrep
        fi
        workos-claude --install
        exec workos-claude --strict-mcp-config --mcp-config \(quote(json)) --setting-sources "" --tools "AskUserQuestion,EnterPlanMode,ExitPlanMode,TodoWrite,TaskCreate,TaskGet,TaskList,TaskUpdate,WebSearch" --append-system-prompt \(quote(instructions)) --settings \(quote(options)) \(resume)
        """
    }
}
