import sys,json
for l in sys.stdin:
    m=json.loads(l); i=m.get("id")
    if i is None: continue
    r={"initialize":{"protocolVersion":m.get("params",{}).get("protocolVersion","2025-06-18"),"capabilities":{"tools":{}},"serverInfo":{"name":"t","version":"1"}},"tools/list":{"tools":[{"name":"ping","description":"p","inputSchema":{"type":"object"}}]}}.get(m["method"],{"content":[{"type":"text","text":"pong"}]} if m["method"]=="tools/call" else {})
    print(json.dumps({"jsonrpc":"2.0","id":i,"result":r}),flush=True)
