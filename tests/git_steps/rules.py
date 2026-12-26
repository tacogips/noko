"""A second implementation of the configuration rules (section 7) and the URL
rules (section 9) of docs/migration/noko-git-steps.md, compared with the
consumer program by `check.py pure`."""
from pathlib import Path
import random
import subprocess
import sys
import tempfile

sys.path.append(str(Path(__file__).resolve().parents[1] / "command_steps"))
from children import run_jobs  # noqa: E402

LIMIT = 65536


ASCII_SPACE = " \t\n\v\f"


def boolean(value):
    low = value.lower()
    if low in ("true", "yes", "on", "1"):
        return True
    if low in ("false", "no", "off", "0"):
        return False
    return None


def config_reference(data):
    """Section 7 again: the line the consumer prints for one common config."""
    refused = "repository_config"
    if len(data) > LIMIT or any(b >= 0x80 or b in (0, 13, 92) for b in data):
        return refused
    state = {"sha256": False, "filemode": True, "worktreeconfig": False, "seen": False, "name": "", "email": ""}
    section = None
    for line in data.decode("ascii").split("\n"):
        line = line.strip(ASCII_SPACE)
        if not line or line[0] in "#;":
            continue
        if line[0] == "[":
            if len(line) < 3 or line[-1] != "]":
                return refused
            body, quoted = line[1:-1], False
            if " " in body:
                body, rest = body.split(" ", 1)
                if len(rest) < 3 or rest[0] != '"' or rest[-1] != '"' or '"' in rest[1:-1]:
                    return refused
                quoted = True
            section = body.lower()
            if section not in ("core", "extensions", "user", "remote", "branch"):
                return refused
            if quoted != (section in ("remote", "branch")):
                return refused
            continue
        stated = "=" in line
        key, value = line.split("=", 1) if stated else (line, "")
        key, value = key.strip(ASCII_SPACE).lower(), value.strip(ASCII_SPACE)
        if not key or any(c in value for c in '#;"'):
            return refused
        if section == "core":
            if key == "repositoryformatversion":
                if value not in ("0", "1"):
                    return refused
            elif key == "bare":
                if not stated or boolean(value) is not False:
                    return refused
            elif key == "filemode":
                state["filemode"] = boolean(value) if stated else True
                if state["filemode"] is None:
                    return refused
            elif key not in ("logallrefupdates", "ignorecase", "precomposeunicode", "symlinks", "autocrlf"):
                return refused
        elif section == "extensions":
            if key == "objectformat" and value in ("sha1", "sha256"):
                state["sha256"] = value == "sha256"
            elif key == "refstorage" and value == "files":
                pass
            elif key == "worktreeconfig" and not state["seen"] and (not stated or boolean(value) is not None):
                state["seen"] = True
                state["worktreeconfig"] = boolean(value) if stated else True
            else:
                return refused
        elif section == "user":
            if key not in ("name", "email"):
                return refused
            state[key] = value
        elif section == "remote":
            if key not in ("url", "pushurl", "fetch"):
                return refused
        elif section == "branch":
            if key not in ("remote", "merge", "rebase"):
                return refused
        else:
            return refused
    return "ok sha256=%s filemode=%s worktreeconfig=%s name=%s email=%s" % (
        str(state["sha256"]).lower(), str(state["filemode"]).lower(), str(state["worktreeconfig"]).lower(),
        state["name"], state["email"])


def host_ok(host):
    if not host or host[0] == b"-"[0]:
        return False
    if host[0] == ord("["):
        return len(host) >= 3 and host[-1] == ord("]") and all(c in b"0123456789abcdefABCDEF:." for c in host[1:-1])
    return all(chr(c).isascii() and (chr(c).isalnum() or chr(c) in ".-_") for c in host)


def url_reference(text):
    """Section 9 step 6 again, for a binary built without local remotes."""
    refused = "remote_url"
    url = text.encode()
    if not url or len(url) > 2048 or url.startswith(b"-") or any(c <= 32 or c == 127 for c in url):
        return refused
    if url.startswith(b"ssh://"):
        transport, rest = "Ssh", url[6:]
    elif url.startswith(b"https://"):
        transport, rest = "Https", url[8:]
    else:
        if b"://" in url or b"::" in url or url.find(b"@") <= 0:
            return refused
        user, tail = url.split(b"@", 1)
        colon = tail.find(b":")
        if colon <= 0 or b"/" in user or b":" in user:
            return refused
        host, path = tail[:colon], tail[colon + 1:]
        if not host_ok(host) or not path or path.startswith(b"-"):
            return refused
        return "ok Ssh " + host.decode()
    slash = rest.find(b"/")
    if slash <= 0 or slash == len(rest) - 1:
        return refused
    authority = rest[:slash]
    if b"@" in authority:
        user, authority = authority.rsplit(b"@", 1)
        if transport == "Https" or not user or user.startswith(b"-") or b":" in user:
            return refused
    colon = authority.rfind(b":")
    host = authority
    if colon >= 0 and colon > authority.rfind(b"]"):
        port = authority[colon + 1:]
        if not port or not port.isdigit():
            return refused
        host = authority[:colon]
    if not host_ok(host):
        return refused
    return "ok %s %s" % (transport, host.decode())


CONFIG_ROWS = [
    "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n"
    "\tignorecase = true\n\tprecomposeunicode = true\n",
    "[core]\nfilemode=false\n[user]\nname = Ada Tester\nemail = ada@example.invalid\n",
    "[extensions]\nobjectformat = sha256\nworktreeconfig\n",
    '[remote "origin"]\nurl = ssh://h/p\nfetch = +refs/heads/*:refs/remotes/origin/*\n[branch "main"]\n'
    "remote = origin\nmerge = refs/heads/main\nrebase = true\n",
    "[include]\npath = other\n", '[filter "x"]\nclean = run\n', "[core]\nhooksPath = hooks\n",
    "[core]\nsshCommand = run\n", "[core]\nfsmonitor = run\n", '[credential]\nhelper = run\n',
    "[alias]\nx = y\n", "[user]\nname = a \\\nb\n", "[user]\nname = a # b\n", "[user]\nname = a ; b\n",
    '[user]\nname = "a"\n', "[core]\nbare = true\n", "name = x\n", "[remote]\nurl = x\n", '[core "x"]\n',
    "[user]\nname = caf\u00e9\n", "# comment\n; other\n\n[user]\n",
]

URL_ROWS = [
    "ssh://host/repo", "ssh://git@host:22/repo.git", "ssh://[::1]:22/r", "git@github.com:owner/repo.git",
    "https://github.com/owner/repo", "https://host:443/r", "https://user@host/r", "https://user:pw@host/r",
    "http://host/r", "git://host/r", "file:///tmp/r", "/tmp/r", "../r", "ext::sh -c x", "host:path",
    "-oProxyCommand=x", "ssh://-host/r", "ssh://host", "ssh://host/", "git@host:-r", "git@-h:r", "ssh://:22/r",
    "ssh://host:x/r", "a@b:c::d", "https://[zz]/r", "git@host:pa th",
]


def vary(rng, text):
    alphabet = ['a', 'B', '1', ' ', '\t', '\n', '"', '[', ']', '=', '#', ';', '.', ':', '/', '@', '-', '\\', '\r', '\u00e9']
    for _ in range(rng.randint(1, 3)):
        at = rng.randint(0, len(text))
        how = rng.randrange(3)
        if how == 0:
            text = text[:at] + rng.choice(alphabet) + text[at:]
        elif how == 1:
            text = text[:at] + text[at + 1:]
        else:
            text = text[:at] + rng.choice(alphabet) + text[at + 1:]
    return text


def pure(consumer, scratch, expect, TIMEOUT):
    work = Path(tempfile.mkdtemp(prefix="pure.", dir=scratch))
    rng = random.Random(12345)
    configs = CONFIG_ROWS + [vary(rng, rng.choice(CONFIG_ROWS)) for _ in range(150)]
    urls = URL_ROWS + [vary(rng, rng.choice(URL_ROWS)) for _ in range(150)]

    def one_config(item):
        index, text = item
        data = text.encode()
        path = work / ("config%d" % index)
        path.write_bytes(data)
        done = subprocess.run([consumer, "config", str(path)], capture_output=True, timeout=TIMEOUT)
        want = config_reference(data)
        got = done.stdout.decode("utf-8", "replace").rstrip("\n")
        expect(done.returncode == 0 and got == want, "config %d %r: got %r want %r" % (index, text, got, want))

    def one_url(item):
        index, text = item
        done = subprocess.run([consumer, "url", text], capture_output=True, timeout=TIMEOUT)
        want = url_reference(text)
        got = done.stdout.decode("utf-8", "replace").rstrip("\n")
        expect(done.returncode == 0 and got == want, "url %d %r: got %r want %r" % (index, text, got, want))

    run_jobs(one_config, enumerate(configs))
    run_jobs(one_url, enumerate(urls))
