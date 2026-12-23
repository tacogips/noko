"""Synthetic configuration roots driven through the real shared owner.

Every commit is one authenticated `noko workflow serve --configuration` request
on private loopback. Each child is owned, bounded and reaped.
"""
import http.client
import json
from pathlib import Path
import re
import select
import subprocess
import tempfile

BEARER = "0123456789abcdef" * 4
APPEARANCE = ("updateAppearanceConfiguration", "UpdateAppearanceConfigurationInput")
HTTP = ("updateHTTPServerConfiguration", "UpdateHTTPServerConfigurationInput")
CREATE = ("createProfileConfiguration", "ProfileConfigurationInput")
SWITCH = ("switchProfileConfiguration", "ProfileConfigurationInput")
CONFLICT = "CONFIGURATION_CONFLICT"


class Owner:
    """One initialized private ROOT. The first commit adopts it."""

    def __init__(self, binary, parent, env):
        self.binary, self.env = str(binary), env
        self.root = Path(tempfile.mkdtemp(prefix="config.", dir=parent)).resolve(strict=True)
        done = subprocess.run([self.binary, "config", "init", "--profile-dir", str(self.root), "--profile",
                               "default", "--output", "json"], env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=60)
        if done.returncode != 0:
            raise AssertionError(f"config init exit {done.returncode}")
        self.revision = 1
        self.active = "default"

    def request(self, operation, values):
        field, kind = operation
        process = subprocess.Popen([self.binary, "workflow", "serve", "--configuration", "--profiles",
                                    "--profile-dir", str(self.root), "--allow", field, "--once"],
                                   env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE)
        try:
            process.stdin.write((BEARER + "\n").encode())
            process.stdin.close()
            process.stdin = None
            if not select.select([process.stdout], [], [], 30)[0]:
                raise AssertionError("the configuration server did not start")
            ready = re.fullmatch(rb"http://127\.0\.0\.1:([0-9]+)/graphql\n", process.stdout.readline())
            if not ready:
                raise AssertionError("configuration readiness line")
            query = f"mutation M($in: {kind}!) {{ {field}(input: $in) {{ revision }} }}"
            connection = http.client.HTTPConnection("127.0.0.1", int(ready.group(1)), timeout=30)
            try:
                connection.request("POST", "/graphql", json.dumps({"query": query, "variables": {"in": values}}),
                                   {"Authorization": f"Bearer {BEARER}", "Content-Type": "application/json"})
                reply = json.loads(connection.getresponse().read())
            finally:
                connection.close()
            process.communicate(timeout=60)
            return reply
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()

    def commit(self, operation, values):
        reply = self.request(operation, values)
        wanted = {"data": {operation[0]: {"revision": self.revision + 1}}}
        if reply != wanted:
            raise AssertionError(f"commit {operation[0]}: {reply}")
        self.revision += 1

    def adopt(self):
        """Adopt without ever setting the HTTP port or enabled flag."""
        self.commit(APPEARANCE, {"expectedRevision": self.revision, "expectedProfile": self.active,
                                 "colorScheme": "dark"})

    def http(self, **values):
        self.commit(HTTP, {"expectedRevision": self.revision, **values})

    def stale_http(self, **values):
        reply = self.request(HTTP, {"expectedRevision": self.revision - 1, **values})
        codes = [error.get("extensions", {}).get("code") for error in reply.get("errors", [])]
        if codes != [CONFLICT]:
            raise AssertionError(f"stale update was not refused: {reply}")

    def create_profile(self, name):
        self.commit(CREATE, {"expectedRevision": self.revision, "expectedProfile": self.active, "name": name})

    def switch_profile(self, name):
        self.commit(SWITCH, {"expectedRevision": self.revision, "expectedProfile": self.active, "name": name})
        self.active = name
