// The Apiary host as seen from the companion: discovery of the local
// desktop daemon (~/.apiary/desktop.json, 0600, written per launch), the
// agent roster, and the governed run endpoint (AG-UI SSE). The companion
// is the OPERATOR surface — it authenticates with the desktop token, so
// what you say is an instruction, not platform data.

import Foundation

struct AgentInfo: Identifiable, Hashable, Sendable {
    let npub: String
    let name: String
    let ratified: Bool
    let active: Bool
    var id: String { npub }
}

struct RunAttachment: Encodable, Sendable {
    let kind: String        // "image" | "audio"
    let media_type: String
    let base64: String
}

struct RunResult: Sendable {
    var text: String
    var model: String?
    var slot: String?
    var outcome: String?
    var inputTokens: Int?
    var outputTokens: Int?
    var toolCalls: [String] = []
}

enum ClientError: LocalizedError {
    case noHost, http(Int, String), runError(String), badResponse
    var errorDescription: String? {
        switch self {
        case .noHost: return "No Apiary desktop found — launch Apiary (it writes ~/.apiary/desktop.json), or set a host in Settings."
        case .http(let c, let m): return "host returned \(c): \(m)"
        case .runError(let m): return m
        case .badResponse: return "unexpected response from host"
        }
    }
}

final class ApiaryClient: Sendable {
    struct Host: Sendable { let url: URL; let token: String? }

    /// Discover the local desktop daemon. Env override APIARY_VOICE_HOST /
    /// APIARY_VOICE_TOKEN for a remote host (NIP-98 signing: later).
    static func discover() -> Host? {
        let env = ProcessInfo.processInfo.environment
        if let h = env["APIARY_VOICE_HOST"], let u = URL(string: h) {
            return Host(url: u, token: env["APIARY_VOICE_TOKEN"])
        }
        let home = env["APIARY_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".apiary")
        let path = home.appendingPathComponent("desktop.json")
        guard let data = try? Data(contentsOf: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlS = obj["url"] as? String, let url = URL(string: urlS)
        else { return nil }
        // Stale file from a crashed desktop? pid check is best-effort.
        if let pid = obj["pid"] as? Int32, kill(pid, 0) != 0 { return nil }
        return Host(url: url, token: obj["token"] as? String)
    }

    let host: Host
    init(host: Host) { self.host = host }

    /// Deterministic, local admission gate: ordinary spoken conversation
    /// skips connector negotiation, while explicit research/action language
    /// retains the agent's governed tools. This only selects whether already
    /// ratified capabilities are offered; it cannot grant a new one.
    private static func voiceRequestsTools(_ task: String) -> Bool {
        let text = task.lowercased()
        return [
            "search the web", "web search", "look up", "find online", "research ",
            "browse ", "http://", "https://", "send ", "post ", "publish ",
            "save to", "write to", "create a file", "update my", "read my",
            "in obsidian", "from obsidian",
        ].contains { text.contains($0) }
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: host.url.appendingPathComponent(path))
        r.httpMethod = method
        if let t = host.token { r.setValue(t, forHTTPHeaderField: "x-apiary-token") }
        if let b = body {
            r.httpBody = b
            r.setValue("application/json", forHTTPHeaderField: "content-type")
        }
        r.timeoutInterval = 180
        return r
    }

    func agents() async throws -> [AgentInfo] {
        let (data, resp) = try await URLSession.shared.data(for: request("/api/agents"))
        guard let http = resp as? HTTPURLResponse else { throw ClientError.badResponse }
        guard http.statusCode == 200 else {
            throw ClientError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["agents"] as? [[String: Any]] else { throw ClientError.badResponse }
        return list.compactMap { a in
            guard let npub = a["npub"] as? String else { return nil }
            return AgentInfo(npub: npub,
                             name: a["name"] as? String ?? String(npub.prefix(12)),
                             ratified: a["ratified"] as? Bool ?? false,
                             active: a["active"] as? Bool ?? false)
        }
    }

    /// Run a task and collect the AG-UI stream into one result. `onEvent`
    /// gets coarse progress ("thinking", "tool: name") for the HUD.
    func run(npub: String, task: String, taskClass: String = "voice",
             attachments: [RunAttachment] = [],
             onEvent: @escaping @Sendable (String) -> Void,
             onDelta: (@Sendable (String) -> Void)? = nil) async throws -> RunResult {
        struct Body: Encodable {
            let task: String
            let `class`: String
            let attachments: [RunAttachment]
            let disable_tools: Bool
        }
        let body = try JSONEncoder().encode(Body(
            task: task,
            class: taskClass,
            attachments: attachments,
            disable_tools: taskClass == "voice" && !Self.voiceRequestsTools(task)
        ))
        let req = request("/api/agents/\(npub)/run", method: "POST", body: body)
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ClientError.badResponse }
        guard http.statusCode == 200 else {
            var msg = ""
            for try await line in bytes.lines { msg += line }
            throw ClientError.http(http.statusCode, msg)
        }
        var result = RunResult(text: "")
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let d = payload.data(using: .utf8),
                  let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let type = ev["type"] as? String else { continue }
            switch type {
            case "STEP_STARTED":
                onEvent("thinking")
            case "TOOL_CALL_START":
                let name = ev["toolCallName"] as? String ?? "tool"
                result.toolCalls.append(name)
                onEvent("tool: \(name)")
            case "TEXT_MESSAGE_CONTENT":
                let d = ev["delta"] as? String ?? ""
                result.text += d
                if !d.isEmpty { onDelta?(d) }
            case "CUSTOM":
                if let v = ev["value"] as? [String: Any] {
                    result.model = v["model"] as? String
                    result.slot = v["slot"] as? String
                    result.outcome = v["outcome"] as? String
                    result.inputTokens = v["input_tokens"] as? Int
                    result.outputTokens = v["output_tokens"] as? Int
                }
            case "RUN_ERROR":
                throw ClientError.runError(ev["message"] as? String ?? "run failed")
            case "RUN_FINISHED":
                return result
            default: break
            }
        }
        return result
    }
}
