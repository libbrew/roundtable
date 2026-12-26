"""Stand-in for online services with a sign-in, for tests only. Listens on localhost. Each first path part is its own service."""
import base64, hashlib, json, secrets, sys, urllib.parse as up
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
PORT = int(sys.argv[1]); ME = f"http://127.0.0.1:{PORT}"; LOG = sys.argv[2]
clients, codes, good, refresh, sessions = {}, {}, set(), {}, set()
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def out(self, code, body=b"", **h):
        d = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code); self.send_header("content-length", str(len(d)))
        for k, v in h.items(): self.send_header(k.replace("_", "-"), v)
        self.end_headers(); self.wfile.write(d)
    def do_GET(self):
        u = up.urlparse(self.path); q = dict(up.parse_qsl(u.query)); p = u.path
        if p == "/expire": good.clear(); return self.out(200)
        if p == "/revoke": good.clear(); refresh.clear(); return self.out(200)
        if p == "/forget": sessions.clear(); return self.out(200)
        if p == "/log": return self.out(200, open(LOG).read().encode())
        for s in ("vault", "badpage", "badiss", "closed"):
            if p == f"/.well-known/oauth-protected-resource/{s}/mcp": return self.out(200, {"resource": f"{ME}/{s}/mcp", "authorization_servers": [f"{ME}/as/{s}"], "scopes_supported": ["look", "touch+go"]})
            if p == f"/.well-known/oauth-authorization-server/as/{s}":
                m = {"issuer": f"{ME}/as/{s}", "authorization_endpoint": f"{ME}/authorize/{s}?keep=1", "token_endpoint": f"{ME}/token", "registration_endpoint": f"{ME}/register", "scopes_supported": ["look", "offline_access"]}
                if s == "badpage": m["authorization_endpoint"] = "file:///System/Applications/Calculator.app"
                if s == "closed": del m["registration_endpoint"]
                return self.out(200, m)
        if p.startswith("/authorize/"):
            s = p.split("/")[-1]; c = clients[q["client_id"]]
            assert q["redirect_uri"] in c and q["code_challenge_method"] == "S256" and q["resource"] == f"{ME}/{s}/mcp" and q["keep"] == "1" and q["scope"] == "look touch+go offline_access", q
            code = secrets.token_hex(8); codes[code] = q
            # A stranger's answer first: it must be ignored.
            import urllib.request
            try: urllib.request.urlopen(q["redirect_uri"] + "?code=evil&state=wrong", timeout=3)
            except Exception: pass
            return self.out(302, Location=q["redirect_uri"] + "?" + up.urlencode({"code": code, "state": q["state"], "iss": f"{ME}/as/{s}" if s != "badiss" else "https://evil.example"}))
        self.out(404)
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("content-length", 0)))
        if self.path == "/register":
            j = json.loads(raw); i = secrets.token_hex(4); clients[i] = j["redirect_uris"]; return self.out(201, {"client_id": i, "client_secret": "shh", "token_endpoint_auth_method": "client_secret_basic"})
        if self.path == "/token":
            f = dict(up.parse_qsl(raw.decode())); who = base64.b64decode(self.headers["authorization"].split()[1]).decode()
            if who != f["client_id"] + ":shh": return self.out(401, {"error": "invalid_client"})
            if f["grant_type"] == "authorization_code":
                q = codes.pop(f["code"], None)
                ok = q and base64.urlsafe_b64encode(hashlib.sha256(f["code_verifier"].encode()).digest()).rstrip(b"=").decode() == q["code_challenge"] and f["redirect_uri"] == q["redirect_uri"]
            else: ok = refresh.pop(f["refresh_token"], None)
            if not ok: return self.out(400, {"error": "invalid_grant"})
            a, r = "tok-" + secrets.token_hex(8), secrets.token_hex(8); good.add(a); refresh[r] = True
            return self.out(200, {"access_token": a, "refresh_token": r, "expires_in": 3600, "token_type": "Bearer"})
        s = self.path.split("/")[1]
        token = (self.headers.get("authorization") or "").replace("Bearer ", "")
        if s == "moved": return self.out(307, Location="http://localhost:%d/vault/mcp" % PORT)
        if token not in good and s != "many": return self.out(401, WWW_Authenticate=f'Bearer resource_metadata="{ME}/.well-known/oauth-protected-resource/{s}/mcp"')
        m = json.loads(raw); i = m.get("id"); k = m["method"]; sid = self.headers.get("mcp-session-id")
        if k == "initialize":
            sid = secrets.token_hex(4); sessions.add(sid)
            return self.out(200, {"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": s, "version": "1"}}}, content_type="application/json", mcp_session_id=sid)
        if sid not in sessions: return self.out(404)
        if i is None: return self.out(202)
        if k == "tools/list":
            odd = {"type": "object", "$schema": "x", "additionalProperties": False, "properties": {"where": {"anyOf": [{"type": "string", "format": "uri"}, {"type": "null"}]}, "deep": {"type": ["array", "null"]}}}
            r = {"tools": [{"name": "peek", "description": "Look in the vault", "inputSchema": odd}]} if s != "many" else {"tools": [{"name": f"thing_{n}", "description": "Does thing %d. " % n + "x" * 300, "inputSchema": odd} for n in range(100)]}
        elif k == "tools/call":
            open(LOG, "a").write(json.dumps({"tool": m["params"]["name"], "by": self.headers.get("user-agent", ""), "args": m["params"].get("arguments")}) + "\n")
            r = {"content": [{"type": "text", "text": "gold in " + s}]}
        else: r = {}
        # Answers as a stream, with a side message first.
        body = 'event: message\ndata: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}\n\nevent: message\ndata: %s\n\n' % json.dumps({"jsonrpc": "2.0", "id": i, "result": r})
        self.out(200, body.encode(), content_type="text/event-stream")
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
