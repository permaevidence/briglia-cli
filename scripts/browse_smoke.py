#!/usr/bin/env python3
"""Browse smoke test for a pinned browser (toolchain plan §12 M5a, §31.7; r4-6 pin acceptance): drives
@playwright/mcp over stdio — navigate, snapshot, click, snapshot — against a page served on 127.0.0.1, and
records the browser's real command lines (`ps`) to prove `--no-sandbox` is absent.

usage: browse_smoke.py <node> <cli.js> <user-data-dir> <out.json>
The PLAYWRIGHT_MCP_* variables (executable, browser, sandbox) come from the environment, as Briglia's
spawn sets them. Exit 0 only when the click took effect and no browser process ran with --no-sandbox.
"""
import http.server, json, re, subprocess, sys, threading, time

node, cli, udd, out = sys.argv[1:5]
PAGE = b"""<html><head><title>Briglia smoke</title></head><body>
<h1>Briglia Browse smoke</h1><button id=b onclick="document.getElementById('r').textContent='CLICKED-7731'">Press me</button>
<p id=r>not yet</p></body></html>"""


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(PAGE)

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), H)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
p = subprocess.Popen([node, cli, "--user-data-dir", udd], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
res = {"port": port, "steps": []}
nid = [0]


def call(method, params=None, notify=False):
    msg = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        msg["params"] = params
    if not notify:
        nid[0] += 1; msg["id"] = nid[0]
    p.stdin.write((json.dumps(msg) + "\n").encode()); p.stdin.flush()
    if notify:
        return None
    while True:
        line = p.stdout.readline()
        if not line:
            raise RuntimeError("mcp closed: " + p.stderr.read().decode()[-2000:])
        m = json.loads(line)
        if m.get("id") == nid[0]:
            return m


def text(r):
    return "\n".join(c.get("text", "") for c in r.get("result", {}).get("content", []) if c.get("type") == "text")


cmdlines = []


def watch():
    while p.poll() is None:
        try:
            ps = subprocess.run(["ps", "-e", "-ww", "-o", "pid=,args="], capture_output=True, text=True).stdout
        except Exception:
            break
        for line in ps.splitlines():
            parts = line.strip().split(None, 2)
            # Only the browser itself: its program is a chrome binary (never a
            # shell or this script whose own command line names the folder).
            if len(parts) == 3 and parts[1].lower().endswith("chrome") and udd in parts[2] and "--type=" not in parts[2]:
                cmdlines.append(line.strip())
        time.sleep(0.3)


threading.Thread(target=watch, daemon=True).start()
t = ""
try:
    r = call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "briglia-smoke", "version": "0"}})
    res["server"] = r.get("result", {}).get("serverInfo")
    call("notifications/initialized", notify=True)
    tools = call("tools/list")
    res["tools_n"] = len(tools["result"]["tools"])
    r = call("tools/call", {"name": "browser_navigate", "arguments": {"url": f"http://127.0.0.1:{port}/"}})
    res["steps"].append(["navigate", "Briglia smoke" in text(r), r.get("result", {}).get("isError")])
    r = call("tools/call", {"name": "browser_snapshot", "arguments": {}})
    m = re.search(r'button "Press me" \[ref=(e\d+)\]', text(r))
    res["steps"].append(["snapshot", bool(m), r.get("result", {}).get("isError")])
    r = call("tools/call", {"name": "browser_click", "arguments": {"element": "Press me button", "target": m.group(1) if m else "e0"}})
    res["steps"].append(["click", r.get("result", {}).get("isError")])
    r = call("tools/call", {"name": "browser_snapshot", "arguments": {}})
    t = text(r)
    res["steps"].append(["after_click_snapshot", "CLICKED-7731" in t])
    time.sleep(0.5)
    res["ok"] = "CLICKED-7731" in t and res["steps"][1][1] is True
except Exception as e:
    res["error"] = repr(e)
finally:
    try:
        call("tools/call", {"name": "browser_close", "arguments": {}})
    except Exception:
        pass
    p.terminate()
    try:
        p.wait(10)
    except Exception:
        p.kill()
res["browser_cmdlines"] = sorted(set(cmdlines))[:5]
res["no_sandbox_flag_present"] = any("--no-sandbox" in c for c in cmdlines)
res["stderr_tail"] = p.stderr.read().decode(errors="replace")[-800:]
json.dump(res, open(out, "w"), indent=1)
print(json.dumps({k: res.get(k) for k in ("server", "tools_n", "steps", "ok", "error", "no_sandbox_flag_present")}))
print("cmdline:", (res["browser_cmdlines"] or ["<none seen>"])[0][:600])
sys.exit(0 if res.get("ok") and cmdlines and not res["no_sandbox_flag_present"] else 1)
