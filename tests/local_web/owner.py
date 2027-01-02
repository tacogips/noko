"""Synthetic configuration roots driven through the real shared owner.

Every commit is one authenticated `noko workflow serve --configuration` request
on private loopback. Each child is owned, bounded and reaped, and a reply counts
only from a server that also ended cleanly. Its body is bounded, has exactly the
declared length and names every field once. Importing by file path works.
"""
import http.client
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import time

sys.path.append(str(Path(__file__).resolve().parents[1]))
from owned_server import Owned  # noqa: E402
from workflow_process import PROCESS_LIMIT  # noqa: E402

BEARER = "0123456789abcdef" * 4
APPEARANCE = ("updateAppearanceConfiguration", "UpdateAppearanceConfigurationInput")
HTTP = ("updateHTTPServerConfiguration", "UpdateHTTPServerConfigurationInput")
CREATE = ("createProfileConfiguration", "ProfileConfigurationInput")
SWITCH = ("switchProfileConfiguration", "ProfileConfigurationInput")
CONFLICT = "CONFIGURATION_CONFLICT"
CONFLICT_MESSAGE = "configuration revision or profile changed"
ANNOUNCEMENT_BYTES = 64
# No configuration reply of these mutations comes near this.
REPLY_BYTES = 64 * 1024


def announced_port(fd, suffix=b"", seconds=PROCESS_LIMIT, ready=select.select, read=os.read, clock=time.monotonic):
    """The port of the one line `http://127.0.0.1:PORT`, `suffix` and a newline
    that a server writes to `fd`. At most ANNOUNCEMENT_BYTES are read before one
    deadline. A stalled or early ended line, bytes read after it, another shape
    or a port outside 1..65535 are refused."""
    deadline, line = clock() + seconds, bytearray()
    while b"\n" not in line:
        left = deadline - clock()
        if left <= 0 or not ready([fd], [], [], left)[0]:
            raise AssertionError("no readiness line")
        chunk = read(fd, ANNOUNCEMENT_BYTES + 1 - len(line))
        if not chunk:
            raise AssertionError("the readiness line ended early")
        line += chunk
        if len(line) > ANNOUNCEMENT_BYTES:
            raise AssertionError("the readiness line is too long")
    match = re.fullmatch(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})" + re.escape(suffix) + rb"\n", bytes(line))
    if not match or int(match.group(1)) > 65535:
        raise AssertionError("readiness line shape")
    return int(match.group(1))


def read_reply(response, limit=REPLY_BYTES):
    """The whole body: a declared length of at most `limit` bytes, and exactly
    that many, without a transfer encoding. No read asks for more than one byte
    past the limit."""
    if response.getheader("Transfer-Encoding") is not None:
        raise AssertionError("configuration reply declares a transfer encoding")
    declared = response.getheader("Content-Length")
    if declared is None or not re.fullmatch(r"[0-9]{1,9}", declared) or int(declared) > limit:
        raise AssertionError("configuration reply declares no length within the limit")
    data = bytearray()
    while len(data) <= limit:
        chunk = response.read(limit + 1 - len(data))
        if not chunk:
            break
        data += chunk
    if len(data) != int(declared):
        raise AssertionError("configuration reply differs from its declared length")
    return bytes(data)


def decode_reply(data):
    """One JSON document in which no object, at any depth, repeats a field and no
    value is one of the constants that JSON does not have."""
    def unique(pairs):
        made = dict(pairs)
        if len(made) != len(pairs):
            raise AssertionError("configuration reply repeats a field")
        return made

    def constant(_name):
        raise ValueError("not a JSON constant")

    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=constant)
    except (ValueError, RecursionError):
        raise AssertionError("configuration reply is not one JSON document") from None


def accept_process(status, code, rest, errors):
    """A configuration reply counts only from a server that answered 200, wrote
    nothing more and exited zero. No output byte is quoted."""
    if status != 200 or code != 0 or rest or errors:
        raise AssertionError(f"configuration server outcome: status {status}, exit {code}, {len(rest)} more "
                             f"stdout bytes, {len(errors)} stderr bytes")


def committed(field, revision, reply):
    """Exactly `field` at the integer `revision`, without errors. A boolean or a
    float that compares equal is refused."""
    return (reply == {"data": {field: {"revision": revision}}}
            and type(reply["data"][field]["revision"]) is int)


def conflicted(field, reply):
    """The server's one conflict refusal of the unaliased mutation `field`: null
    data and one error, whose path, if present, names that field."""
    if not (isinstance(reply, dict) and set(reply) == {"data", "errors"} and reply["data"] is None):
        return False
    errors = reply["errors"]
    if not (isinstance(errors, list) and len(errors) == 1 and isinstance(errors[0], dict)):
        return False
    error, extensions = errors[0], errors[0].get("extensions")
    return (set(error) <= {"message", "path", "extensions"} and error.get("message") == CONFLICT_MESSAGE
            and isinstance(extensions, dict) and extensions.get("code") == CONFLICT
            and error.get("path", [field]) == [field])


class Owner:
    """One initialized private ROOT. The first commit adopts it."""

    popen = staticmethod(subprocess.Popen)
    connection = http.client.HTTPConnection

    def __init__(self, binary, parent, env):
        self.binary, self.env = str(binary), env
        self.root = Path(tempfile.mkdtemp(prefix="config.", dir=parent)).resolve(strict=True)
        done = subprocess.run([self.binary, "config", "init", "--profile-dir", str(self.root), "--profile",
                               "default", "--output", "json"], env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=PROCESS_LIMIT)
        if done.returncode != 0:
            raise AssertionError(f"config init exit {done.returncode}")
        self.revision = 1
        self.active = "default"

    def request(self, operation, values):
        """One mutation, sent once."""
        field, kind = operation
        process = self.popen([self.binary, "workflow", "serve", "--configuration", "--profiles",
                              "--profile-dir", str(self.root), "--allow", field, "--once"],
                             env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        owned = Owned(process, "configuration server")
        try:
            process.stdin.write((BEARER + "\n").encode())
            process.stdin.close()
            process.stdin = None
            port = announced_port(process.stdout.fileno(), b"/graphql")
            query = f"mutation M($in: {kind}!) {{ {field}(input: $in) {{ revision }} }}"
            connection = self.connection("127.0.0.1", port, timeout=PROCESS_LIMIT)
            try:
                connection.request("POST", "/graphql", json.dumps({"query": query, "variables": {"in": values}}),
                                   {"Authorization": f"Bearer {BEARER}", "Content-Type": "application/json"})
                response = connection.getresponse()
                try:
                    status, reply = response.status, decode_reply(read_reply(response))
                finally:
                    response.close()
            finally:
                connection.close()
            rest, errors = process.communicate(timeout=PROCESS_LIMIT)
            accept_process(status, process.returncode, rest, errors)
        except BaseException as error:
            owned.release(error)
            raise
        owned.release()
        return reply

    def commit(self, operation, values):
        reply = self.request(operation, values)
        if not committed(operation[0], self.revision + 1, reply):
            raise AssertionError("commit reply is not the next revision")
        self.revision += 1

    def adopt(self):
        """Adopt without ever setting the HTTP port or enabled flag."""
        self.commit(APPEARANCE, {"expectedRevision": self.revision, "expectedProfile": self.active,
                                 "colorScheme": "dark"})

    def http(self, **values):
        self.commit(HTTP, {"expectedRevision": self.revision, **values})

    def stale_http(self, **values):
        reply = self.request(HTTP, {"expectedRevision": self.revision - 1, **values})
        if not conflicted(HTTP[0], reply):
            raise AssertionError("stale update was not refused")

    def create_profile(self, name):
        self.commit(CREATE, {"expectedRevision": self.revision, "expectedProfile": self.active, "name": name})

    def switch_profile(self, name):
        self.commit(SWITCH, {"expectedRevision": self.revision, "expectedProfile": self.active, "name": name})
        self.active = name
