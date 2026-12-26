import CryptoKit
import Foundation
import Network

/// What signing in to a service left us with. Kept in the keychain.
struct Token: Codable {
    var access: String
    var refresh: String?
    var expires: Date?
    var client: String
    var secret: String?
    /// How the service wants the secret: in the form, or as a header.
    var basic = false
    var endpoint: String
    var resource: String
}

/// Hands out tokens and renews them, one renewal at a time per service.
actor Tokens {
    static let shared = Tokens()
    private var known: [String: Token?] = [:]
    private var renewing: [String: Task<String?, Error>] = [:]

    private static func id(_ url: String) -> String { "connector:" + url }

    private func load(_ url: String) -> Token? {
        if let k = known[url] { return k }
        let t = Keys.get(Self.id(url)).flatMap { try? JSONDecoder().decode(Token.self, from: Data($0.utf8)) }
        known[url] = .some(t)
        return t
    }

    @discardableResult
    func save(_ url: String, _ t: Token?) -> Bool {
        known[url] = .some(t)
        guard let t, let d = try? JSONEncoder().encode(t) else { Keys.remove(Self.id(url)); return true }
        return Keys.set(String(decoding: d, as: UTF8.self), Self.id(url))
    }

    /// A token that's good right now, or nil when the user hasn't signed in.
    func get(_ url: String) async throws -> String? {
        guard let t = load(url) else { return nil }
        if let e = t.expires, e.timeIntervalSinceNow < 60 { return try await renew(url, instead: t.access) ?? t.access }
        return t.access
    }

    /// Nil when it can't be renewed, so the user has to sign in again.
    func renew(_ url: String, instead old: String) async throws -> String? {
        guard let t = load(url) else { return nil }
        // Someone else already did it.
        if t.access != old { return t.access }
        if let r = renewing[url] { return try await r.value }
        guard let refresh = t.refresh else { return nil }
        let job = Task { () -> String? in
            do {
                let n = try await SignIn.exchange(t, ["grant_type": "refresh_token", "refresh_token": refresh])
                save(url, n); return n.access
            } catch SignIn.Refused.no { return nil }
        }
        renewing[url] = job
        defer { renewing[url] = nil }
        return try await job.value
    }
}

/// Signs in to a service through the user's browser (OAuth with PKCE), the way the MCP rules describe.
final class SignIn: @unchecked Sendable {
    enum Refused: Error { case no }
    private var listener: NWListener?
    private let lock = NSLock()
    private var waiting: CheckedContinuation<[String: String], Error>?

    /// Goes through the whole sign-in and keeps the result. `open` shows a page in the browser.
    static func run(_ url: String, open: @escaping @MainActor (URL) -> Void) async throws {
        let s = SignIn()
        defer { s.listener?.cancel() }
        try await s.go(url, open)
    }

    private func go(_ url: String, _ open: @escaping @MainActor (URL) -> Void) async throws {
        guard let server = URL(string: url), let origin = Self.origin(server) else { throw ConnectorProblem.failed("Its address isn't valid.") }
        // Who handles sign-ins for this service?
        var about: [String: Any]?, scope: String?
        let (header, asked) = await Self.challenge(server)
        scope = asked
        let path = server.path == "/" ? "" : server.path
        for place in [header, origin + "/.well-known/oauth-protected-resource" + path, origin + "/.well-known/oauth-protected-resource"].compactMap({ $0 }) where about == nil {
            // It has to speak for itself, not send us to describe some other site.
            if let u = URL(string: place), u.host == server.host { about = await Self.json(place) }
        }
        let keeper = (about?["authorization_servers"] as? [String])?.first ?? origin
        guard let k = URL(string: keeper), let kOrigin = Self.origin(k) else { throw ConnectorProblem.failed("Its sign-in address isn't valid.") }
        let kPath = k.path == "/" ? "" : k.path.hasSuffix("/") ? String(k.path.dropLast()) : k.path
        var rules: [String: Any]?
        for place in ["/.well-known/oauth-authorization-server" + kPath, "/.well-known/openid-configuration" + kPath, kPath + "/.well-known/openid-configuration", "/.well-known/oauth-authorization-server"] where rules == nil {
            if let j = await Self.json(kOrigin + place), j["authorization_endpoint"] is String { rules = j }
        }
        guard let rules, let authorize = rules["authorization_endpoint"] as? String, let endpoint = rules["token_endpoint"] as? String else { throw ConnectorProblem.failed("It didn't say how to sign in.") }
        guard let register = rules["registration_endpoint"] as? String else { throw ConnectorProblem.failed("It only accepts sign-ins from apps it has approved.") }
        // These come from the service, so only ordinary secure web addresses are followed or opened.
        for a in [authorize, endpoint, register] where AIService.problem(a) != nil || (!AIService.local(url) && AIService.local(a)) { throw ConnectorProblem.failed("Its sign-in address isn't secure, so Roundtable stopped.") }

        let port = try await listen()
        let back = "http://localhost:\(port)/callback"
        let offered = (about?["scopes_supported"] as? [String]) ?? []
        var scopes = scope?.split(separator: " ").map(String.init) ?? offered
        // Without this, some services make the user sign in again every hour.
        if (rules["scopes_supported"] as? [String])?.contains("offline_access") == true, !scopes.contains("offline_access") { scopes.append("offline_access") }
        var me: [String: Any] = ["client_name": "Roundtable", "redirect_uris": [back], "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"], "token_endpoint_auth_method": "none", "application_type": "native"]
        if !scopes.isEmpty { me["scope"] = scopes.joined(separator: " ") }
        guard let card = await Self.json(register, post: me), let client = card["client_id"] as? String else { throw ConnectorProblem.failed("It didn't accept Roundtable as an app.") }

        let verifier = Self.random(), state = Self.random()
        let proof = Self.web64(Data(SHA256.hash(data: Data(verifier.utf8))))
        let said = about?["resource"] as? String
        let resource = said.flatMap { URL(string: $0)?.host == server.host ? $0 : nil } ?? url
        guard var page = URLComponents(string: authorize) else { throw ConnectorProblem.failed("Its sign-in address isn't valid.") }
        var q = page.queryItems ?? []
        q += [("response_type", "code"), ("client_id", client), ("redirect_uri", back), ("state", state), ("code_challenge", proof), ("code_challenge_method", "S256"), ("resource", resource)].map { URLQueryItem(name: $0.0, value: $0.1) }
        if !scopes.isEmpty { q.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        page.queryItems = q
        page.percentEncodedQuery = page.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let show = page.url else { throw ConnectorProblem.failed("Its sign-in address isn't valid.") }

        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.withLock { waiting = c }
                if Task.isCancelled { settle(.failure(CancellationError())); return }
                expected = state
                Task { await open(show) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 600) { [weak self] in self?.settle(.failure(ConnectorProblem.failed("The sign-in wasn't finished in time."))) }
            }
        } onCancel: { self.settle(.failure(CancellationError())) }
        if let iss = answer["iss"], let mine = rules["issuer"] as? String, iss != mine { throw ConnectorProblem.failed("The answer came from the wrong place, so Roundtable ignored it.") }
        guard let code = answer["code"] else { throw ConnectorProblem.failed(answer["error"] == "access_denied" ? "You said no in the browser." : "The sign-in didn't work. \(answer["error_description"] ?? answer["error"] ?? "")") }
        let method = card["token_endpoint_auth_method"] as? String
        let blank = Token(access: "", client: client, secret: card["client_secret"] as? String, basic: method == "client_secret_basic", endpoint: endpoint, resource: resource)
        let token: Token
        do { token = try await Self.exchange(blank, ["grant_type": "authorization_code", "code": code, "redirect_uri": back, "code_verifier": verifier]) }
        catch Refused.no { throw ConnectorProblem.failed("The service didn't accept the sign-in. Try again.") }
        if await !Tokens.shared.save(url, token) { throw ConnectorProblem.failed("The sign-in couldn't be saved in your keychain.") }
    }

    /// Trades a code or a refresh token for a new token.
    static func exchange(_ t: Token, _ extra: [String: String]) async throws -> Token {
        guard let u = URL(string: t.endpoint) else { throw Refused.no }
        var form = extra; form["client_id"] = t.client; form["resource"] = t.resource
        var r = URLRequest(url: u, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type"); r.setValue("application/json", forHTTPHeaderField: "Accept")
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let e = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }
        if let secret = t.secret {
            if t.basic { r.setValue("Basic " + Data("\(e(t.client)):\(e(secret))".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization") } else { form["client_secret"] = secret }
        }
        r.httpBody = Data(form.map { "\($0.key)=\(e($0.value))" }.joined(separator: "&").utf8)
        let d: Data, code: Int
        do { let (x, h) = try await Web.session.data(for: r); d = x; code = (h as? HTTPURLResponse)?.statusCode ?? 0 } catch { throw ConnectorProblem.failed("Couldn't reach the sign-in service. \(error.localizedDescription)") }
        let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        if code >= 500 { throw ConnectorProblem.failed("The sign-in service has a problem right now (\(code)).") }
        guard let access = j["access_token"] as? String, !access.isEmpty else { throw Refused.no }
        var n = t
        n.access = access
        n.refresh = j["refresh_token"] as? String ?? t.refresh
        n.expires = (j["expires_in"] as? Double ?? (j["expires_in"] as? String).flatMap(Double.init)).map { Date().addingTimeInterval($0) }
        return n
    }

    // MARK: Pieces

    private static func origin(_ u: URL) -> String? {
        guard let s = u.scheme, let h = u.host, AIService.problem(u.absoluteString) == nil else { return nil }
        return "\(s)://\(h)" + (u.port.map { ":\($0)" } ?? "")
    }
    private static func web64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    private static func random() -> String { web64(Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }

    private static func json(_ url: String, post: [String: Any]? = nil) async -> [String: Any]? {
        guard AIService.problem(url) == nil, let u = URL(string: url) else { return nil }
        var r = URLRequest(url: u, timeoutInterval: 20)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let post { r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.httpBody = try? JSONSerialization.data(withJSONObject: post) }
        guard let (d, h) = try? await Web.session.data(for: r), let c = (h as? HTTPURLResponse)?.statusCode, 200...299 ~= c else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    /// What the service says when we knock without a token.
    private static func challenge(_ u: URL) async -> (String?, String?) {
        var r = URLRequest(url: u, timeoutInterval: 20)
        r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Roundtable","version":"1.0"}}}"#.utf8)
        guard let (_, h) = try? await Web.session.data(for: r), let w = (h as? HTTPURLResponse)?.value(forHTTPHeaderField: "WWW-Authenticate") else { return (nil, nil) }
        let meta = w.firstMatch(of: #/resource_metadata="?([^",\s]+)/#).map { String($0.1) }, scope = w.firstMatch(of: #/scope="([^"]*)"/#).map { String($0.1) }
        return (meta, scope?.isEmpty == true ? nil : scope)
    }

    // MARK: The way back from the browser

    private var expected = ""

    private func settle(_ r: Result<[String: String], Error>) { lock.withLock { let w = waiting; waiting = nil; return w }?.resume(with: r) }

    /// Listens on this Mac only, for the browser's return.
    private func listen() async throws -> UInt16 {
        let p = NWParameters.tcp
        p.requiredInterfaceType = .loopback
        let l = try NWListener(using: p)
        listener = l
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { d, _, _, _ in
                guard let self, let line = d.map({ String(decoding: $0, as: UTF8.self) })?.split(separator: "\r\n").first else { c.cancel(); return }
                let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let q = URLComponents(string: "http://localhost" + target)
                let items = Dictionary((q?.queryItems ?? []).map { ($0.name, ($0.value ?? "").replacingOccurrences(of: "+", with: " ")) }) { $1 }
                // Anything that doesn't carry our own secret word is ignored.
                let ours = q?.path == "/callback" && items["state"] == self.expected && !self.expected.isEmpty
                let words = ours ? (items["code"] == nil ? "Nothing was connected." : "You're signed in.") + " You can close this page and go back to Roundtable." : "Not found"
                let html = "<!doctype html><meta charset=utf-8><title>Roundtable</title><body style='font:17px -apple-system;margin:20vh auto;max-width:420px;text-align:center;color-scheme:light dark'>\(words)"
                let reply = "HTTP/1.1 \(ours ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\nReferrer-Policy: no-referrer\r\n\r\n\(html)"
                c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() })
                if ours { self.settle(.success(items)) }
            }
        }
        return try await withCheckedThrowingContinuation { c in
            let once = NSLock()
            nonisolated(unsafe) var told = false
            l.stateUpdateHandler = { s in
                once.lock(); defer { once.unlock() }
                guard !told else { return }
                switch s {
                case .ready: told = true; c.resume(returning: l.port?.rawValue ?? 0)
                case .failed(let e): told = true; c.resume(throwing: ConnectorProblem.failed("Couldn't listen for the browser. \(e.localizedDescription)"))
                case .cancelled: told = true; c.resume(throwing: CancellationError())
                default: break
                }
            }
            l.start(queue: DispatchQueue(label: "sign-in"))
        }
    }
}
