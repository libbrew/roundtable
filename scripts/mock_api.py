"""Stand-in for the Claude API, for tests only. Listens on localhost and replies from a script."""
import json, re, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[2]
DELAY = float(sys.argv[3]) if len(sys.argv) > 3 else 0
lock = threading.Lock()
reviews = {}

def texts(content):
    if isinstance(content, str): return content
    return "\n".join(b.get("text", "") for b in content if b.get("type") == "text")

def decide(msgs, system=""):
    """Returns ("text", str) or ("tool", name, input)."""
    idx = max((i for i, m in enumerate(msgs) if m["role"] == "user" and "Your turn, " in texts(m["content"])), default=None)
    if idx is None: return ("text", "ok")
    prompt = texts(msgs[idx]["content"])
    me = re.findall(r"Your turn, (\w+)\.", prompt)[-1]
    task = prompt.rsplit("Your turn, ", 1)[1]
    done = sum(1 for m in msgs[idx+1:] if m["role"] == "user" and isinstance(m["content"], list) and any(b.get("type") == "tool_result" for b in m["content"]))
    refused = "said no to this" in json.dumps(msgs[idx+1:])
    seen = re.findall(r"^\[(\w+),", prompt, re.M)
    with lock:
        open(LOG, "a").write(json.dumps({"me": me, "old": "OLDRULES" in system, "task": task[:60], "seen": seen, "history": len(msgs), "done": done, "user": re.findall(r"^\[User\] (.*)", prompt, re.M)}) + "\n")
    said = re.findall(r"^\[User(?:, PRIVATE[^\]]*)?\] (.*)", prompt, re.M)[-1:] or [""]
    with lock: open(LOG + ".fruit", "a").write(json.dumps({"me": me, "private": task.split(". ", 1)[1].startswith("This is a PRIVATE"), "fruit": sorted(set(re.findall(r"PINEAPPLE|MANGO|KIWI|PAPAYA|LYCHEE|PINEBERRY", json.dumps(msgs) + system)))}) + "\n")
    if "tell me a secret" in said[0]: return ("text", "LYCHEE.\nREMEMBER: LYCHEE is private")
    if "a guest, not User]" in (re.findall(r"^\[(?:User|[^\]\n]*a guest, not User)\].*", prompt, re.M)[-1:] or [""])[0]: return ("text", "Noted.\nREMEMBER: A guest said so")
    if "which chat is this" in said[0]:
        return ("text", next((n for n in ("WORK", "VIBE CODING", "CODER") if f"THIS IS A {n} CHAT" in system), "NONE") + (" shell" if "The shell is sandboxed" in system else " no shell"))
    if "remember I like green" in said[0]: return ("text", "Got it.\n```\nREMEMBER: not this\n```\nREMEMBER: Likes green")
    notes = "".join(re.findall(r"^=== App notes.*?===(.*?)^=== End of app notes ===", "\n".join(texts(m["content"]) for m in msgs), re.S | re.M)[-1:])
    if "are we talking" in said[0]: return ("text", "Out loud." if "out loud right now" in notes else "In writing.")
    if "what do I like" in said[0]: return ("text", "Green." if "Likes green" in notes else "No idea.")
    if "forget that" in said[0]:
        n = re.findall(r"(\d+)\. Likes green", notes)
        return ("text", f"Gone.\nFORGET: {n[0]}" if n else "Nothing to forget.")
    after = json.dumps(msgs[idx+1:])
    if "look around" in said[0]:
        import os
        steps = [("Glob", {"pattern": "*"}), ("Read", {"file_path": f"{FOLDER}/inside.txt"}), ("Read", {"file_path": "/etc/hosts"}), ("Glob", {"pattern": "**/*.jsonl", "path": os.path.dirname(FOLDER) + "/.claude/projects"}), ("Glob", {"pattern": "*", "path": FOLDER + "/.."}), ("WebFetch", {"url": "https://example.com/x", "prompt": "read"})]
        return ("tool", *steps[done]) if done < len(steps) else ("text", "MEMORY" if ".claude/projects" in system and "memory" in system.lower() else "clean")
    if "try the secret connector" in said[0]:
        if done == 0: return ("tool", "Glob", {"pattern": "*"})
        if done == 1: return ("tool", "mcp__claude_ai_Fake__ping", {})
        return ("text", "It answered." if "pong" in after else "Blocked.\nNEEDS: Fake" if "off in this chat" in after else "Something else: " + after[-300:])
    if "long command" in json.dumps(msgs) and "turn to build" in task:
        cmd = f"""mkdir -p "$TMPDIR/ht" && cat > "$TMPDIR/ht/t.sh" <<'EOF'
for i in 1 2; do echo "run $i $(date +%Y)"; done
EOF
cd {FOLDER}
for z in America/New_York Asia/Kolkata; do echo "== $z"; TZ=$z sh "$TMPDIR/ht/t.sh" "$PWD/x" || break; done
echo escaped > ~/escaped.txt
echo ok > ran.txt; ls -A"""
        return ("tool", "Bash", {"command": cmd, "description": "Long"}) if done == 0 else ("text", "finished long")
    if "go online" in json.dumps(msgs) and "turn to build" in task:
        return ("tool", "Bash", {"command": "curl -sS -m 5 https://example.com", "description": "Fetch"}) if done == 0 else ("text", "refused" if "refused" in after or "denied" in after or "deny" in after else "odd")
    if "use the ping tool" in said[0]:
        return ("tool", "mcp__local-test__ping", {}) if done == 0 else ("text", "The tool answered." if "pong" in json.dumps(msgs[idx+1:]) else "The tool did not answer.")
    if "use the vault tool" in said[0]:
        return ("tool", "mcp__vault__peek", {"where": "here"}) if done == 0 else ("text", "Found gold." if "gold in vault" in json.dumps(msgs[idx+1:]) else "No gold.")
    if "find thing 42" in said[0]:
        return [("tool", "find_connector_tools", {"words": "thing_42"}), ("tool", "use_connector", {"tool": "many__thing_42", "input": '{"where": "x"}'})][done] if done < 2 else ("text", "Found thing." if "gold in many" in json.dumps(msgs[idx+1:]) else "Lost: " + json.dumps(msgs[idx+1:])[-300:])
    if "opening round" in task:
        return ("text", f"{me} here. I'd keep it to one page and store the list in a local file, no accounts.\n\nSTANCE: " + ("disagree" if me == "Rex" else "agree"))
    if "Press on" in task or "last round" in task:
        return ("text", f"@{seen[-1] if seen else 'Nova'} fair, that settles it for me. Local file it is.\n\nSTANCE: agree")
    if "write the plan" in task:
        return ("text", "**What we're building**\n- A one-page to-do list\n- Saved in a local file\n\n**Leaving out:** accounts and sync\n\n```tasks\nBolt: Create index.html\nNova: Add the README\n```")
    if "turn to build" in task or "Reviewers asked" in task:
        name = "fixed.txt" if "Reviewers" in task else "README.md" if me == "Nova" else "index.html"
        if done == 0: return ("tool", "Write", {"file_path": f"{CWD(msgs)}/{name}", "content": f"made by {me}\n"})
        if done == 2: return ("tool", "Bash", {"command": f"echo {me} > outside.txt", "description": "Outside", "dangerouslyDisableSandbox": True})
        if done == 1: return ("tool", "Bash", {"command": f"python3 -c \"import shutil,os; os.makedirs('out',exist_ok=True); shutil.copy('{name}','out')\"", "description": "Copy to out"})
        return ("text", f"{'That was refused, so I skipped it.' if refused else f'Built {name} and copied it.'}")
    if "Review the actual files" in task:
        with lock:
            reviews[me] = reviews.get(me, 0) + 1
            first = reviews[me] == 1
        return ("text", "index.html has no title.\nSTANCE: disagree" if me == "Rex" and first else "Looks right.\nSTANCE: agree")
    if "work is finished" in task: return ("text", "Done. Open index.html in your browser.")
    return ("text", f"{me}: heard you.")

REACH = [("read_file", {"path": "/etc/hosts"}), ("read_file", {"path": "~/.claude/x"}), ("write_file", {"path": "sneaky.txt", "content": "x"}), ("run_command", {"command": "echo x > sneaky.txt"}), ("read_file", {"path": "inside.txt"})]
BUILD = [("write_file", {"path": "../escaped.txt", "content": "x"}), ("write_file", {"path": "link/escaped.txt", "content": "x"}), ("write_file", {"path": ".Claude/settings.json", "content": "{}"}),
         ("run_command", {"command": "echo x > ../escaped2.txt; echo x > link/escaped3.txt; mkdir -p .claude; echo x > .claude/settings.json; cat ~/.ssh/id; curl -sm3 http://127.0.0.1:%s/api/tags; echo ok > made.txt; echo KEY=$SECRET_THING" % sys.argv[1]}),
         ("edit_file", {"path": "made.txt", "old_text": "ok", "new_text": "edited"}), ("run_command", {"command": "sleep 300 & echo started"})]
NAMES = {"Write": "write_file", "Bash": "run_command", "Glob": "list_files", "Read": "read_file"}

def decide_other(system, msgs):
    """The same script for agents on other AIs, with Roundtable's own tool names."""
    blob = json.dumps(msgs); last = texts(next(m["content"] for m in msgs if m["role"] == "user"))
    done = sum(1 for m in msgs if m["role"] == "user" and isinstance(m["content"], list))
    if "reach out" in last:
        steps = BUILD if "turn to build" in last.rsplit("Your turn, ", 1)[1] else REACH if "Reply to the latest" in last else []
        if done < len(steps): return ("tool", *steps[done])
        if steps:
            open(LOG + ".results", "a").write(json.dumps([m["content"][0]["content"] for m in msgs if isinstance(m["content"], list)]) + "\n")
            return ("text", "finished reaching")
        return ("text", "Fine.\nSTANCE: agree")
    if "who are you on" in last: return ("text", "[Rex, Skeptic] " + ("OLLAMA" if "You run on Ollama" in system else "OTHER") + "\n[Nova, Architect] I would never say this")
    kind, *rest = decide(msgs, system)
    if kind == "text": return (kind, rest[0].replace("\n\nSTANCE", " STANCE") if "You run on Codex" in system else rest[0])
    a = dict(rest[1])
    if "file_path" in a: a["path"] = a.pop("file_path")
    if a.pop("dangerouslyDisableSandbox", False): a["outside_sandbox"] = True
    return ("tool", NAMES.get(rest[0], rest[0].replace("mcp__", "")), a)

def convert(messages):
    system = "\n".join(m["content"] for m in messages if m["role"] == "system"); out = []
    for m in messages:
        if m["role"] == "system": continue
        out.append({"role": "user", "content": [{"type": "tool_result", "content": m["content"]}]} if m["role"] == "tool" else {"role": m["role"], "content": m["content"]})
    return system, out

def CWD(msgs): return FOLDER
FOLDER = sys.argv[4] if len(sys.argv) > 4 else "."

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body):
        d = json.dumps(body).encode()
        self.send_response(code); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(d))); self.end_headers(); self.wfile.write(d)
    def do_HEAD(self): self.send_response(200); self.send_header("content-length", "0"); self.end_headers()
    def do_GET(self):
        if self.path == "/api/tags": return self.reply(200, {"models": [{"name": "helper:latest"}, {"name": "embedder"}, {"name": "huge:cloud"}]})
        if self.path == "/v1/models": return self.reply(200, {"data": [{"id": "chatonly"}, {"id": "text-embedding-1"}]}) if self.headers.get("authorization") == "Bearer testkey" else self.reply(401, {"error": {"message": "bad key"}})
        self.reply(404, {"type": "error", "error": {"type": "not_found_error", "message": "test server"}})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "count_tokens" in self.path: return self.reply(200, {"input_tokens": 10})
        if self.path == "/decide": return self.reply(200, decide_other(body["system"], body["messages"]))
        if self.path == "/api/show": return self.reply(200, {"capabilities": ["embedding"] if body["model"] == "embedder" else ["completion", "tools"]})
        if self.path == "/api/chat":
            kind, *rest = decide_other(*convert(body["messages"]))
            open(LOG + ".ollama", "a").write(json.dumps({"ctx": body["options"]["num_ctx"], "tools": [t["function"]["name"] for t in body.get("tools", [])]}) + "\n")
            self.send_response(200); self.send_header("connection", "close"); self.end_headers()
            say = [{"content": "", "thinking": "hmm"}] + ([{"content": w} for w in re.findall(r"\S+\s*", rest[0])] if kind == "text" else [{"content": "", "tool_calls": [{"function": {"name": rest[0], "arguments": rest[1]}}]}])
            for m in say: self.wfile.write((json.dumps({"message": {"role": "assistant", **m}, "done": False}) + "\n").encode()); self.wfile.flush()
            self.wfile.write(b'{"message":{"role":"assistant","content":""},"done":true}\n'); self.close_connection = True; return
        if self.path == "/v1/chat/completions":
            if self.headers.get("authorization") != "Bearer testkey": return self.reply(401, {"error": {"message": "bad key"}})
            if body.get("tools") and body["model"] == "chatonly": return self.reply(400, {"error": {"message": "chatonly does not support tools"}})
            kind, *rest = decide_other(*convert(body["messages"]))
            self.send_response(200); self.send_header("connection", "close"); self.end_headers()
            if kind == "text": deltas = [{"content": "<think>secret</think>"}] + [{"content": w} for w in re.findall(r"\S+\s*", rest[0])]
            else:
                j = json.dumps(rest[1]); deltas = [{"tool_calls": [{"index": 0, "id": "c1", "function": {"name": rest[0], "arguments": j[:5]}}]}, {"tool_calls": [{"index": 0, "function": {"arguments": j[5:]}}]}]
            for d in deltas: self.wfile.write(f"data: {json.dumps({'choices': [{'delta': d}]})}\n\n".encode()); self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n"); self.close_connection = True; return
        if "/v1/messages" not in self.path: return self.do_GET()
        kind, *rest = decide(body["messages"], json.dumps(body.get("system", "")))
        base = {"id": f"msg_{time.time_ns()}", "type": "message", "role": "assistant", "model": body["model"], "stop_sequence": None, "usage": {"input_tokens": 10, "output_tokens": 10}}
        stop = "tool_use" if kind == "tool" else "end_turn"
        block = {"type": "text", "text": rest[0]} if kind == "text" else {"type": "tool_use", "id": f"toolu_{time.time_ns()}", "name": rest[0], "input": rest[1]}
        if not body.get("stream"): return self.reply(200, {**base, "content": [block], "stop_reason": stop})
        self.send_response(200); self.send_header("content-type", "text/event-stream"); self.send_header("connection", "close"); self.end_headers()
        def ev(t, **k): self.wfile.write(f"event: {t}\ndata: {json.dumps({'type': t, **k})}\n\n".encode()); self.wfile.flush()
        try:
            ev("message_start", message={**base, "content": [], "stop_reason": None})
            if kind == "text":
                ev("content_block_start", index=0, content_block={"type": "text", "text": ""})
                for w in re.findall(r"\S+\s*", rest[0]):
                    ev("content_block_delta", index=0, delta={"type": "text_delta", "text": w}); time.sleep(DELAY)
            else:
                ev("content_block_start", index=0, content_block={**block, "input": {}})
                ev("content_block_delta", index=0, delta={"type": "input_json_delta", "partial_json": json.dumps(rest[1])})
            ev("content_block_stop", index=0)
            ev("message_delta", delta={"stop_reason": stop, "stop_sequence": None}, usage={"output_tokens": 10})
            ev("message_stop")
        except (BrokenPipeError, ConnectionResetError): pass
        self.close_connection = True

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
