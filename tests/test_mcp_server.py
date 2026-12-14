#!/usr/bin/env python3
"""Protocol tests for DebbieV2's MCP server (app/mcp-server.ps1 -MockTools).

If pwsh is on PATH this spawns the real PowerShell server and tests it end
to end over stdio, plus the HTTP token gate via Invoke-McpHttpPayload.

If pwsh is NOT available (e.g. the staging VM), it runs the same assertions
against a small Python mock that implements the same framing, and does
static checks on the PowerShell sources. That validates the test harness
and the wire format only - it does NOT prove the PowerShell code runs.
The output says which mode was used; do not quote a mock pass as a
PowerShell pass.

Usage: python3 tests/test_mcp_server.py [--require-pwsh]
Exit code 0 = all checks passed.
"""
import json
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
STAGING = os.path.dirname(HERE)
PS1 = os.path.join(STAGING, "app", "mcp-server.ps1")
PSM1 = os.path.join(STAGING, "app", "mcp-server.psm1")

FAILURES = []


def check(label, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + label + ((" :: " + str(detail)) if detail and not cond else ""))
    if not cond:
        FAILURES.append(label)


class StdioClient:
    """Newline-delimited JSON-RPC, mirroring mcp-client.psm1's framing."""

    def __init__(self, argv, env=None):
        self.proc = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, env=env)
        self.seq = 0

    def send_raw(self, line):
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()

    def request(self, method, params=None):
        self.seq += 1
        msg = {"jsonrpc": "2.0", "id": self.seq, "method": method}
        if params is not None:
            msg["params"] = params
        self.send_raw(json.dumps(msg))
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.poll() is not None else ""
            raise RuntimeError(f"server closed stdout on {method}: {err}")
        return json.loads(line)

    def notify(self, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        self.send_raw(json.dumps(msg))

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=10)
        except Exception:
            self.proc.kill()


def run_protocol_assertions(client, label):
    init = client.request("initialize", {
        "protocolVersion": "2024-11-05",
        "capabilities": {},
        "clientInfo": {"name": "test", "version": "0"},
    })
    result = init.get("result", {})
    check(f"{label}: initialize protocolVersion",
          result.get("protocolVersion") == "2024-11-05", init)
    check(f"{label}: initialize serverInfo",
          result.get("serverInfo", {}).get("name") == "debbiev2", init)
    check(f"{label}: initialize capabilities.tools",
          "tools" in result.get("capabilities", {}), init)

    # A notification must produce no response: the next line read back must
    # be the ping reply, with the ping's id.
    client.notify("notifications/initialized")
    ping = client.request("ping")
    check(f"{label}: notification silent + ping result",
          ping.get("result") == {} and ping.get("id") == client.seq, ping)

    listing = client.request("tools/list", {})
    tools = listing.get("result", {}).get("tools", [])
    names = [t.get("name") for t in tools]
    check(f"{label}: tools/list exposes echo only (ask + deny-listed hidden)",
          names == ["echo"], names)
    if tools:
        check(f"{label}: inputSchema is an object schema",
              tools[0].get("inputSchema", {}).get("type") == "object", tools[0])

    call = client.request("tools/call", {"name": "echo", "arguments": {"text": "hi"}})
    content = call.get("result", {}).get("content", [])
    check(f"{label}: tools/call echo",
          content and content[0].get("type") == "text"
          and content[0].get("text") == "echo: hi"
          and call["result"].get("isError") is False, call)

    refused = client.request("tools/call", {"name": "shell", "arguments": {}})
    check(f"{label}: tools/call ask tool refused -32602",
          refused.get("error", {}).get("code") == -32602, refused)

    unknown = client.request("resources/list", {})
    check(f"{label}: unknown method -32601",
          unknown.get("error", {}).get("code") == -32601, unknown)

    client.send_raw("{not json")
    parse = json.loads(client.proc.stdout.readline())
    check(f"{label}: parse error -32700 id null",
          parse.get("error", {}).get("code") == -32700 and parse.get("id") is None, parse)

    client.seq += 1
    batch_id = client.seq
    client.send_raw(json.dumps([
        {"jsonrpc": "2.0", "id": batch_id, "method": "ping"},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
    ]))
    batch = json.loads(client.proc.stdout.readline())
    check(f"{label}: batch -> one response",
          isinstance(batch, list) and len(batch) == 1
          and batch[0].get("id") == batch_id, batch)


# --- Python mock: same wire behaviour, for pwsh-less environments only ---
MOCK_SERVER = r"""
import json, sys
TOOLS = [{"name": "echo", "description": "Echo the text argument back (mock tool).",
          "inputSchema": {"type": "object",
                          "properties": {"text": {"type": "string"}},
                          "required": ["text"]}}]
def handle(m):
    if "id" not in m:
        return None
    method, mid, params = m.get("method"), m.get("id"), m.get("params") or {}
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": "debbiev2", "version": "0.1.0"}}}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": mid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}}
    if method == "tools/call":
        if params.get("name") != "echo":
            return {"jsonrpc": "2.0", "id": mid, "error": {
                "code": -32602, "message": "Unknown or unexposed tool"}}
        text = (params.get("arguments") or {}).get("text", "")
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "content": [{"type": "text", "text": "echo: " + text}],
            "isError": False}}
    return {"jsonrpc": "2.0", "id": mid,
            "error": {"code": -32601, "message": "Method not found"}}
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        parsed = json.loads(line)
    except Exception:
        print(json.dumps({"jsonrpc": "2.0", "id": None,
                          "error": {"code": -32700, "message": "Parse error"}}), flush=True)
        continue
    if isinstance(parsed, list):
        out = [r for r in (handle(m) for m in parsed) if r is not None]
        if out:
            print(json.dumps(out), flush=True)
    else:
        r = handle(parsed)
        if r is not None:
            print(json.dumps(r), flush=True)
"""


def static_checks():
    psm1 = open(PSM1, encoding="utf-8").read()
    ps1 = open(PS1, encoding="utf-8").read()
    for needle in ["'initialize'", "'ping'", "'tools/list'", "'tools/call'",
                   "2024-11-05", "PA_MCP_TOKEN", "PA_MCP_TOOLS",
                   "Invoke-AgentTool", "Get-EffectiveToolPolicy",
                   "MCP_NOT_EXPOSED", "-32601", "-32602", "-32700"]:
        check(f"static: psm1 contains {needle}", needle in psm1)
    def code_lines(text):
        return "\n".join(l for l in text.splitlines()
                         if not l.strip().startswith("#"))
    check("static: no Write-Host in psm1 code (stdout is the protocol)",
          "Write-Host" not in code_lines(psm1))
    check("static: no Write-Host in ps1 code", "Write-Host" not in code_lines(ps1))
    check("static: ps1 has -MockTools mode", "MockTools" in ps1)
    for name, text in [("psm1", psm1), ("ps1", ps1)]:
        check(f"static: {name} braces balanced (naive count)",
              text.count("{") == text.count("}"),
              (text.count("{"), text.count("}")))


def http_token_checks(pwsh):
    """Exercise Invoke-McpHttpPayload's fail-closed token gate under pwsh."""
    script = (
        f"Import-Module '{PSM1}' -Force -DisableNameChecking; "
        "$lt = { return @() }; $ct = { param($n,$a) return 'x' }; "
        "$body = '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}'; "
        "Remove-Item Env:PA_MCP_TOKEN -ErrorAction SilentlyContinue; "
        "$r1 = Invoke-McpHttpPayload -Text $body -AuthorizationHeader '' -ListTools $lt -CallTool $ct; "
        "$env:PA_MCP_TOKEN = 'test-token'; "
        "$r2 = Invoke-McpHttpPayload -Text $body -AuthorizationHeader 'Bearer wrong' -ListTools $lt -CallTool $ct; "
        "$r3 = Invoke-McpHttpPayload -Text $body -AuthorizationHeader 'Bearer test-token' -ListTools $lt -CallTool $ct; "
        "\"$($r1.status) $($r2.status) $($r3.status)\""
    )
    out = subprocess.run([pwsh, "-NoProfile", "-Command", script],
                         capture_output=True, text=True, timeout=60)
    check("pwsh http: no token=503, wrong=401, right=200",
          out.stdout.strip().endswith("503 401 200"),
          out.stdout + out.stderr)


def main():
    require_pwsh = "--require-pwsh" in sys.argv
    static_checks()
    pwsh = shutil.which("pwsh") or shutil.which("powershell")
    if pwsh:
        print(f"MODE: real PowerShell server via {pwsh}")
        client = StdioClient([pwsh, "-NoProfile", "-File", PS1, "-MockTools"])
        try:
            run_protocol_assertions(client, "pwsh")
        finally:
            client.close()
        http_token_checks(pwsh)
    else:
        print("MODE: pwsh NOT found - Python mock + static checks only. "
              "This does not prove the PowerShell code runs.")
        if require_pwsh:
            print("FAIL --require-pwsh given but pwsh is unavailable")
            return 1
        client = StdioClient([sys.executable, "-c", MOCK_SERVER])
        try:
            run_protocol_assertions(client, "mock")
        finally:
            client.close()
    print(f"\n{len(FAILURES)} failure(s)" if FAILURES else "\nALL CHECKS PASSED")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
