#!/usr/bin/env python3
"""Stand-in for `codex`, for tests only. Speaks enough of its app-server protocol and takes its lines from mock_api.py."""
import json, os, sys, urllib.request
a = sys.argv[1:]
if a[:1] == ["login"]: sys.exit(0)
if "mcp" in a: print(json.dumps([{"name": "users-own"}])); sys.exit(0)
assert a[0] == "app-server" and "mcp_servers.users-own.enabled=false" in a and "shell_tool" in a, a
def send(o): print(json.dumps(o), flush=True)
def read(): return json.loads(sys.stdin.readline() or "null") or sys.exit(0)
def decide(system, msgs):
    r = urllib.request.Request(os.environ["ROUNDTABLE_TEST_BASE_URL"] + "/decide", json.dumps({"system": system, "messages": msgs}).encode())
    return json.load(urllib.request.urlopen(r))
start = {}
while True:
    m = read(); k = m.get("method"); i = m.get("id")
    if k == "initialize": send({"id": i, "result": {}})
    elif k == "model/list": send({"id": i, "result": {"data": [{"model": "small", "displayName": "Small", "isDefault": False}, {"model": "main", "displayName": "Main", "isDefault": True}]}})
    elif k == "thread/start":
        start = m["params"]; assert start["environments"] == [] and start["sandbox"] == "read-only" and start["model"] == "main" and start["ephemeral"], start
        send({"id": i, "result": {"thread": {"id": "t"}}})
    elif k == "turn/start":
        send({"id": i, "result": {}})
        msgs = [{"role": "user", "content": m["params"]["input"][-1]["text"]}]; n = 0
        while True:
            kind, *rest = decide(start["developerInstructions"], msgs); n += 1
            if kind == "text":
                send({"method": "item/agentMessage/delta", "params": {"itemId": "c", "delta": "Let me see."}})
                send({"method": "item/completed", "params": {"item": {"type": "agentMessage", "id": "c", "text": "Let me see.", "phase": "commentary"}}})
                for w in rest[0].split(" "): send({"method": "item/agentMessage/delta", "params": {"itemId": "f", "delta": w + " "}})
                send({"method": "item/completed", "params": {"item": {"type": "agentMessage", "id": "f", "text": rest[0], "phase": "final_answer"}}})
                send({"method": "turn/completed", "params": {"turn": {"status": "completed"}}}); break
            send({"id": 900 + n, "method": "item/tool/call", "params": {"tool": rest[0], "arguments": rest[1]}})
            out = read()["result"]["contentItems"][0]["text"]
            msgs += [{"role": "assistant", "content": "x"}, {"role": "user", "content": [{"type": "tool_result", "content": out}]}]
