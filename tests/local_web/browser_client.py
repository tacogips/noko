#!/usr/bin/env python3
"""Serve the production browser console and a scripted loopback fixture.

Run in the coordinator's foreground with an explicit timeout. Open the printed
URL in an isolated offline headless browser and wait for #result[data-status]
to become pass or fail. The browser driver is in browser_client.html.
"""

import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


HERE = Path(__file__).resolve().parent
ASSET = HERE.parents[1] / "odin/webcli/browser.html"
PROFILE = "browser-fixture"
BOOT = "/api/v1/bootstrap"
OVERVIEW = "/overview"
SOURCES = "/api/v1/workflows/sources"
RUNS = "/api/v1/instances/fixture/executions"
GLOBAL = "/api/v1/executions/17"
ROW = {"sessionId": "17", "sessionRevision": "3", "status": "succeeded"}


def steps(port):
    envelope = {"profile": PROFILE, "revision": 2}
    boot = (BOOT, 200, {"apiVersion": "v1", "capabilities": ["workflows"],
                        "csrfToken": "1" * 64, "hostKind": "server", "profile": PROFILE,
                        "revision": 0, "server": {"boundPort": port, "configuredPort": port,
                        "isEnabled": True, "restartRequired": False, "revision": 0, "state": "running"}})
    overview = (OVERVIEW, 200, {"activeInstances": 0, "instances": 0, "serviceName": "noko"})
    sources = (SOURCES, 200, {**envelope, "directories": [], "projectDirectories": [],
                             "repositories": [], "discovered": [{"sourceId": "demo", "workflowId": "demo"}]})
    executions = (RUNS, 200, {**envelope, "identity": "fixture", "executions": [ROW]})
    detail = {**envelope, "identity": "fixture", "workflowId": "demo", **ROW}
    connect = [boot, overview, boot, boot, sources, boot]
    select = [boot, executions, boot, boot, (RUNS + "/17", 200, detail), boot]
    cross = [boot, (GLOBAL, 200, detail), boot]
    missing = ("/api/v1/instances/missing/executions", 404, {})
    refused_bootstraps = [step for status in (400, 404, 409, 413, 503)
                          for step in [*connect, *select, boot, missing, (BOOT, status, {})]]
    return [
        *refused_bootstraps,
        *connect, *select, *cross, boot, (GLOBAL, 503, {}), boot, *cross,
        boot, (GLOBAL, 409, {}), boot, *select,
        # Invalid lookups send nothing. Refresh after them is a home observation.
        *connect, *select,
    ]


class Fixture(BaseHTTPRequestHandler):
    def reply(self, status, body, content_type="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def json(self, status, data):
        self.reply(status, json.dumps(data).encode())

    def do_GET(self):
        server = self.server
        if self.path == "/favicon.ico":
            self.reply(404, b"")
            return
        if self.path in ("/", "/checks"):
            path = ASSET if self.path == "/" else HERE / "browser_client.html"
            self.reply(200, path.read_bytes(), "text/html; charset=utf-8")
            return
        if self.path == "/requests":
            self.json(200, {"errors": server.errors, "remaining": len(server.steps) - server.index})
            return
        if server.index < len(server.steps):
            path, status, data = server.steps[server.index]
            profile = [] if path in (BOOT, OVERVIEW) else [PROFILE]
            if self.path == path and (self.headers.get_all("X-Noko-Profile") or []) == profile:
                server.index += 1
                self.json(status, data)
                return
        server.errors.append(f"Unexpected request at step {server.index + 1}: {self.path}")
        self.json(500, {})


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.steps = steps(server.server_port)
        server.errors = []
        server.index = 0
        print(f"http://127.0.0.1:{server.server_port}/checks", flush=True)
        server.serve_forever()
