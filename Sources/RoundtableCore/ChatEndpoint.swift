import Foundation

/// Ollama, or any service with an OpenAI-style "chat completions" address.
public struct ChatEndpoint: Sendable {
    let name: String, url: String, key: String?, ollama: Bool

    public init(service s: AIService) { name = s.name; url = s.url.hasSuffix("/") ? String(s.url.dropLast()) : s.url; key = Keys.get(s.id); ollama = false }
    public init(ollama url: String) { name = "Ollama"; self.url = url; key = nil; ollama = true }

    private static let big = ProcessInfo.processInfo.physicalMemory > 30_000_000_000
    /// Ollama cuts long chats off silently at a small default size, so ask for more, but only what this Mac can hold.
    private static let context = big ? 32_768 : 16_384
    var room: Int { ollama || AIService.local(url) ? Self.context * 2 : 300_000 }

    /// Doesn't follow a service somewhere else with the key and the chat in hand.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 600; c.timeoutIntervalForResource = 3600
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private func request(_ path: String, _ body: [String: Any]? = nil, timeout: Double = 600) throws -> URLRequest {
        if let p = AIService.problem(url) { throw TurnError.failed("\(name): \(p)") }
        guard let u = URL(string: url + path) else { throw TurnError.failed("\(name)'s address isn't valid.") }
        var r = URLRequest(url: u, timeoutInterval: timeout)
        if let key, !key.isEmpty { r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    private func json(_ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        do {
            let (d, r) = try await Self.session.data(for: request(path, body, timeout: 15))
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw failure(code, d) }
            return try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:]
        } catch let e as URLError { throw explain(e) }
    }

    private func explain(_ e: URLError) -> Error {
        if e.code == .cancelled { return CancellationError() }
        if ollama { return TurnError.failed("Ollama isn't running. Open the Ollama app and try again.") }
        return TurnError.failed(AIService.local(url) ? "\(name) isn't running on this Mac. Start it and try again." : "\(name) can't be reached. \(e.localizedDescription)")
    }

    private struct Refusal: Error { let code: Int, message: String }

    private func failure(_ code: Int, _ d: Data) -> Error {
        var j = try? JSONSerialization.jsonObject(with: d)
        if let a = j as? [Any] { j = a.first }
        let e = (j as? [String: Any])?["error"]
        let message = String(((e as? [String: Any])?["message"] as? String ?? e as? String ?? String(decoding: d.prefix(300), as: UTF8.self)).prefix(400))
        switch code {
        case 401, 403: return TurnError.failed("\(name) didn't accept the key. Check it in Connection.\n\n\(message)")
        case 402: return TurnError.failed("\(name) says the account needs credit.\n\n\(message)")
        case 429: return TurnError.failed("\(name) says you've reached a limit.\n\n\(message)")
        default: return Refusal(code: code, message: message)
        }
    }

    public func models() async throws -> [AIModel] {
        do {
            if ollama {
                let all = try await json("/api/tags")["models"] as? [[String: Any]] ?? []
                var out: [AIModel] = []
                for m in all {
                    guard let n = m["name"] as? String else { continue }
                    // Leaves out models that can't chat, such as ones for search.
                    let can = try? await json("/api/show", ["model": n])["capabilities"] as? [String]
                    if let can, !can.contains("completion") { continue }
                    out.append(AIModel(id: n, name: n.hasSuffix(":latest") ? String(n.dropLast(7)) : n, remote: Self.remote(m)))
                }
                return out
            }
            let all = try await json("/models")["data"] as? [[String: Any]] ?? []
            let skip = ["embed", "whisper", "tts", "dall-e", "moderation", "image", "audio", "realtime", "transcribe", "veo", "imagen", "sora"]
            return all.compactMap { m in
                guard let id = m["id"] as? String, !skip.contains(where: id.lowercased().contains) else { return nil }
                return AIModel(id: id, name: id.hasPrefix("models/") ? String(id.dropFirst(7)) : id)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch let r as Refusal { throw TurnError.failed("\(name) didn't list its models (\(r.code)). \(r.message)") }
    }

    private static func remote(_ m: [String: Any]) -> Bool {
        if let h = m["remote_host"] as? String, !h.isEmpty { return true }
        return ((m["name"] as? String) ?? "").hasSuffix("cloud")
    }

    // MARK: One message

    private struct Call { var id: String, name: String, args: [String: Any] }

    func run(model: String, system: String, prompt: String, files: [Attachment], tools: TeamTools,
             onEvent: @escaping @MainActor (TurnEvent) -> Void) async throws -> String {
        guard !model.isEmpty else { throw TurnError.failed("Choose which \(name) model to use, in Details.") }
        var useTools = true, useImages = !files.isEmpty
        if ollama {
            do {
                if let can = try await json("/api/show", ["model": model])["capabilities"] as? [String] { useTools = can.contains("tools"); useImages = useImages && can.contains("vision") }
            } catch let r as Refusal { throw TurnError.failed(r.code == 404 ? "Ollama doesn't have \(model) any more. Choose another model in Details." : "Ollama: \(r.message)") }
        }
        var steps: [[String: Any]] = [], said: [String] = [], tries = 0, count = 0
        await onEvent(.tools(useTools ? (["Roundtable's own tools"] + tools.connectors).joined(separator: ", ") : "no tools"))
        while true {
            try Task.checkCancellation()
            // The first tool results make way when the work gets long.
            var size = steps.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) }
            for i in steps.indices where size > room / 2 {
                guard i < steps.count - 2, steps[i]["role"] as? String == "tool", let c = steps[i]["content"] as? String, c.count > 200 else { continue }
                steps[i]["content"] = "(left out to save space; look again if you need it)"; size -= c.count
            }
            let limits = (useTools ? "" : "\n\nYou have no tools in this chat, so you can't open, make or change files. Say so if asked to.")
                + (!files.isEmpty && !useImages ? "\n\nYou can't see pictures. Say so if someone asks about one." : "")
            let head: [[String: Any]] = [["role": "system", "content": system + limits], user(prompt, useImages ? files : [])]
            var body: [String: Any] = ["model": model, "messages": head + steps, "stream": true]
            if ollama { body["options"] = ["num_ctx": Self.context] }
            if useTools { body["tools"] = tools.list.map { ["type": "function", "function": ["name": $0.name, "description": $0.about, "parameters": $0.schema] as [String: Any]] } }
            let before = said
            do {
                let (text, calls) = try await stream(body) { t in await onEvent(.text((before + [t]).filter { !$0.isEmpty }.joined(separator: "\n\n"))) }
                tries = 0
                if !text.isEmpty { said.append(text) }
                if calls.isEmpty {
                    guard let last = said.last else { throw TurnError.failed("\(model) sent an empty reply. Try again, or choose another model in Details.") }
                    // What it said while working isn't the answer.
                    return text.isEmpty ? last : text
                }
                steps.append(ollama
                    ? ["role": "assistant", "content": text, "tool_calls": calls.map { ["function": ["name": $0.name, "arguments": $0.args] as [String: Any]] }]
                    : ["role": "assistant", "content": text, "tool_calls": calls.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": Self.text($0.args)]] as [String: Any] }])
                for c in calls {
                    try Task.checkCancellation()
                    count += 1
                    if count > 60 { throw TurnError.failed("\(model) kept using tools without finishing, so it was stopped.") }
                    await onEvent(.tool(tools.describe(c.name, c.args)))
                    let r = await tools.run(c.name, c.args)
                    steps.append(ollama ? ["role": "tool", "tool_name": c.name, "content": r] : ["role": "tool", "tool_call_id": c.id, "content": r])
                }
            } catch let r as Refusal {
                let m = r.message.lowercased()
                // Not every model can see pictures or use tools. Carry on with what it can do.
                if useImages, r.code < 500, ["image", "vision", "multimodal", "modalit", "content type"].contains(where: m.contains) { useImages = false; continue }
                if useTools, r.code < 500, m.contains("tool") || m.contains("function") || m.contains("schema") { if tools.simplify() { continue }; useTools = false; steps = []; await onEvent(.tools("no tools")); continue }
                if r.code >= 500, tries < 2 {
                    tries += 1
                    await onEvent(.status("\(name) is busy, trying again"))
                    try await Task.sleep(for: .seconds(tries * 2)); continue
                }
                throw TurnError.failed("\(name) couldn't answer (\(r.code)). \(r.message)")
            } catch let e as URLError { throw explain(e) }
        }
    }

    private static func text(_ o: [String: Any]) -> String { (try? JSONSerialization.data(withJSONObject: o)).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }

    private func user(_ prompt: String, _ files: [Attachment]) -> [String: Any] {
        guard !files.isEmpty else { return ["role": "user", "content": prompt] }
        let blocks = files.flatMap(\.blocks)
        if ollama {
            let pics = blocks.compactMap { ($0["source"] as? [String: Any])?["data"] as? String }
            return ["role": "user", "content": prompt, "images": pics]
        }
        return ["role": "user", "content": blocks.map { b -> [String: Any] in
            guard let d = (b["source"] as? [String: Any])?["data"] as? String else { return b }
            return ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + d]]
        } + [["type": "text", "text": prompt]]]
    }

    private func stream(_ body: [String: Any], _ show: (String) async -> Void) async throws -> (String, [Call]) {
        let (bytes, response) = try await Self.session.bytes(for: request(ollama ? "/api/chat" : "/chat/completions", body))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var d = Data()
            for try await b in bytes { d.append(b); if d.count > 4000 { break } }
            throw failure(code, d)
        }
        var text = "", calls: [Call] = [], parts: [Int: (id: String, name: String, args: String)] = [:]
        for try await line in bytes.lines {
            var l = Substring(line)
            if !ollama { guard l.hasPrefix("data:") else { continue }; l = l.dropFirst(5) }
            guard let j = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else { continue }
            if let e = j["error"] { throw Refusal(code: 500, message: (e as? [String: Any])?["message"] as? String ?? "\(e)") }
            let m = ollama ? j["message"] as? [String: Any] : (j["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
            for (n, c) in (m?["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                let f = c["function"] as? [String: Any] ?? [:]
                if ollama { calls.append(Call(id: "", name: f["name"] as? String ?? "", args: f["arguments"] as? [String: Any] ?? [:])); continue }
                let i = c["index"] as? Int ?? n
                var p = parts[i] ?? ("", "", "")
                if let id = c["id"] as? String, !id.isEmpty { p.id = id }
                p.name += f["name"] as? String ?? ""; p.args += f["arguments"] as? String ?? ""
                parts[i] = p
            }
            if let t = m?["content"] as? String, !t.isEmpty { text += t; await show(Self.clean(text)) }
        }
        for i in parts.keys.sorted() {
            let p = parts[i]!
            let args = (try? JSONSerialization.jsonObject(with: Data(p.args.utf8))) as? [String: Any]
            calls.append(Call(id: p.id.isEmpty ? "call_\(i)" : p.id, name: p.name, args: args ?? [:]))
        }
        return (Self.clean(text), calls)
    }

    /// Some models send their private thinking along with the answer.
    static func clean(_ t: String) -> String {
        var t = t
        while let a = t.range(of: "<think>") {
            guard let b = t.range(of: "</think>", range: a.upperBound..<t.endIndex) else { t = String(t[..<a.lowerBound]); break }
            t.removeSubrange(a.lowerBound..<b.upperBound)
        }
        if let b = t.range(of: "</think>") { t = String(t[b.upperBound...]) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
