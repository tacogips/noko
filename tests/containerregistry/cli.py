"""Real noko executables over private synthetic homes and recording engine doubles.

usage: cli.py NOKO CRASH_NOKO WORK_DIR

CRASH_NOKO is built with -define:CONTAINERREGISTRY_CRASH_BEFORE_RENAME=true.
No live engine, user home, network or service is touched.
"""
import hashlib
import json
import os
import pathlib
import secrets
import subprocess
import sys
import tempfile
import time

NOKO = pathlib.Path(sys.argv[1]).resolve()
CRASH = pathlib.Path(sys.argv[2]).resolve()
WORK = pathlib.Path(sys.argv[3]).resolve()
DOCKER_DEFAULT = "unix:///var/run/docker.sock"


def check(condition, detail):
    if not condition:
        raise SystemExit(f"FAIL: {detail}")


class Fixture:
    def __init__(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="cli.", dir=WORK)).resolve()
        self.home = self.base / "home"
        self.bin = self.base / "bin"
        self.custom = self.base / "custom dir"
        for path in (self.home, self.bin, self.custom, self.base / "run"):
            path.mkdir(mode=0o700)
        self.log = self.base / "calls.log"
        self.env_log = self.base / "env.log"
        self.pid_log = self.base / "pid.log"
        self.double(self.bin / "podman")
        self.double(self.bin / "docker")
        self.double(self.custom / "podman")
        self.root = self.home / ".noko"
        self.file = self.root / "containers.toml"

    def double(self, path):
        base = self.base
        path.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$0 $*\" >> '{self.log}'\n"
            f"/usr/bin/env > '{self.env_log}'\n"
            f"printf '%s' \"$$\" > '{self.pid_log}'\n"
            f"if [ -e '{base}/fail' ]; then exit 1; fi\n"
            f"if [ -e '{base}/flood' ]; then exec /usr/bin/head -c 65537 /dev/zero; fi\n"
            f"if [ -e '{base}/noisy' ]; then exec /usr/bin/head -c 65537 /dev/zero >&2; fi\n"
            f"if [ -e '{base}/full' ]; then exec /usr/bin/head -c 65536 /dev/zero; fi\n"
            f"if [ -e '{base}/hang' ]; then exec /bin/sleep 30; fi\n"
            "exit 0\n")
        path.chmod(0o755)

    def env(self, **extra):
        env = {"HOME": str(self.home), "PATH": str(self.bin), "XDG_RUNTIME_DIR": str(self.base / "run"),
               "XDG_CONFIG_HOME": str(self.base / "xdg"), "TMPDIR": str(self.base / "run"),
               "SECRET_SENTINEL": "must-not-leak", "NOKO_DEFAULT_CONTAINER_IMAGE": "ambient:ignored"}
        env.update(extra)
        return {k: v for k, v in env.items() if v is not None}

    def run(self, *args, binary=NOKO, **extra):
        return subprocess.run([str(binary), "sandbox", "container", *args], env=self.env(**extra), cwd=self.base,
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=60)

    def ok(self, *args, out=None, **extra):
        res = self.run(*args, **extra)
        check(res.returncode == 0 and res.stderr == b"", f"{args}: {res.returncode} {res.stderr!r}")
        if out is not None:
            check(res.stdout == out.encode(), f"{args}: stdout {res.stdout!r}, want {out!r}")
        return res.stdout.decode()

    def refused(self, code, message, *args, **extra):
        before = self.snapshot()
        res = self.run(*args, **extra)
        check(res.returncode == code and res.stdout == b"" and message.encode() in res.stderr,
              f"{args}: {res.returncode} {res.stdout!r} {res.stderr!r}, want {code} {message!r}")
        check(self.snapshot() == before, f"{args}: state changed on refusal")
        return res.stderr.decode()

    def snapshot(self):
        """Names, modes and digests of everything below HOME."""
        rows = []
        for path in sorted(self.home.rglob("*")):
            digest = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
            rows.append((str(path), path.lstat().st_mode, digest))
        return rows

    def calls(self):
        if not self.log.exists():
            return []
        lines = self.log.read_text().splitlines()
        self.log.unlink()
        return lines

    def config(self, text):
        path = self.root / "config.toml"
        path.write_text(text)
        path.chmod(0o600)

    def flag(self, name, on):
        path = self.base / name
        if on:
            path.touch()
        else:
            path.unlink()


def row(name, runtime, image, runner=None, default=False):
    return {"default": default, "image": image, "name": name, "runner_path": runner, "runtime": runtime}


def encode(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False) + "\n"


def text(value):
    shown = lambda v: v if isinstance(v, str) else json.dumps(v)
    return "".join(f"{key.replace('_', ' ')}: {shown(value[key])}\n" for key in sorted(value))


def empty_and_malformed():
    f = Fixture()
    f.ok("list", out="No container profiles configured.\n")
    f.ok("list", "--output", "json", out='{"containers":[]}\n')
    f.refused(1, "no default container is configured", "show")
    f.refused(1, "no default container is configured", "show", "--default", "--output=json")
    f.refused(1, "container profile unavailable", "show", "nobody")
    err = f.refused(125, "no default container is configured", "show", "--resolve")
    check("host execution" not in err.lower(), "host fallback offered")
    target = ["--runtime", "podman", "--image", "i:1"]
    usage = [[], ["run"], ["--help"], ["list", "x"], ["list", "-o", "json"], ["list", "--output", "yaml"],
             ["list", "--output"], ["list", "--output="], ["list", "--output=json", "--output=text"],
             ["register", "x"], ["register", *target], ["register", "x", *target, "--replace=yes"],
             ["register", "x", *target, "--output=json"], ["show", "x", "--default"], ["default"],
             ["default", "x", *target], ["default", "--clear", "x"], ["remove"], ["remove", "x", "--replace"],
             ["register", "x", "--runtime", "lxc", "--image", "i"]]
    for args in usage:
        f.refused(2, "", *args)
    for path in ["bin/podman", ""]:
        f.refused(2, "runner path must be absolute", "register", "x", *target, "--runner-path", path)
    for name in ["Bad", "a_b", "default", "auto", "docker", "a" * 64]:
        f.refused(1, "invalid container profile name", "register", name, *target)
    for image in ["", "a b", ".x", "a" * 513]:
        f.refused(1, "invalid container image", "register", "x", "--runtime", "docker", "--image", image)
        f.refused(1, "invalid container image", "default", "--runtime", "docker", "--image", image)
    for path in ["/a/../b", "/a//b", "/a/", "/", "/" + "p" * 4096, "/a\tb"]:
        f.refused(1, "invalid container runner path", "register", "x", *target, "--runner-path", path)
    for home in [None, "", "relative", str(f.base / "absent")]:
        res = f.run("register", "x", *target, HOME=home)
        check(res.returncode == 1 and res.stderr, f"unsafe HOME {home!r}: {res.returncode}")
    check(not (f.base / "absent").exists(), "created a missing HOME")
    check(not f.root.exists(), "a read or refusal created the application root")
    # Near routes stay on their previous path and never reach this command.
    for args in [["sandbox"], ["sandbox", "containers", "list"], ["sandboxes", "container", "list"]]:
        res = subprocess.run([str(NOKO), *args], env=f.env(), cwd=f.base, stdin=subprocess.DEVNULL,
                             capture_output=True, timeout=60)
        check(b"noko sandbox container" not in res.stderr and b"No container profiles" not in res.stdout,
              f"near route {args} was captured")
    check(f.calls() == [], "a read or refusal called an engine")


def lifecycle():
    f = Fixture()
    name, image = "p" + secrets.token_hex(5), "registry.example/" + secrets.token_hex(5) + ":1"
    other = f"sha256:{secrets.token_hex(32)}"
    runner = str(f.base / 'we "quoted" \\ é' / "podman")
    f.ok("register", name, "--runtime", "podman", "--image", image, out="")
    check(f.root.stat().st_mode & 0o7777 == 0o700 and f.file.stat().st_mode & 0o7777 == 0o600, "private modes")
    f.ok("show", name, "--output", "json", out=encode(row(name, "podman", image)))
    f.ok("show", name, out=text(row(name, "podman", image)))
    f.refused(1, "already exists", "register", name, "--runtime", "docker", "--image", other)
    f.ok("register", name, "--runtime", "docker", "--image", other, "--replace", out="")
    f.ok("show", name, "--output=json", out=encode(row(name, "docker", other)))
    f.ok("register", "0first", "--runtime=apple-container", f"--image={image}", "--runner-path", runner, out="")
    rows = [row("0first", "apple-container", image, runner), row(name, "docker", other)]
    f.ok("list", "--output", "json", out=encode({"containers": rows}))
    f.ok("list", out="".join(text(r) for r in rows))

    f.refused(1, "container profile unavailable", "default", "nobody")
    f.ok("default", name, out="")
    f.ok("show", out=f"profile: {name}\n")
    f.ok("show", "--default", "--output", "json", out=encode({"profile": name}))
    f.ok("show", name, "--output", "json", out=encode(row(name, "docker", other, default=True)))
    f.ok("register", name, "--runtime", "podman", "--image", image, "--replace")
    f.ok("show", out=f"profile: {name}\n")
    f.refused(1, "is the default", "remove", name)
    f.ok("remove", "0first")
    f.ok("show", out=f"profile: {name}\n")

    triple = {"image": other, "runner_path": None, "runtime": "docker"}
    f.ok("default", "--runtime", "docker", "--image", other, out="")
    f.ok("show", "--output", "json", out=encode(triple))
    f.ok("show", "--default", out=text(triple))
    f.ok("remove", name, out="")
    f.ok("show", "--output", "json", out=encode(triple))
    f.ok("default", "--clear", out="")
    f.ok("default", "--clear", out="")
    f.refused(1, "no default container", "show")

    f.ok("register", name, "--runtime", "podman", "--image", image)
    f.ok("register", "keep", "--runtime", "podman", "--image", image)
    f.ok("default", name)
    f.ok("remove", name, "--force", out="")
    f.refused(1, "no default container", "show")
    f.refused(1, "container profile unavailable", "show", name)
    f.refused(1, "container profile unavailable", "remove", name, "--force")
    f.ok("register", name, "--runtime", "podman", "--image", image)
    f.ok("show", name, "--output", "json", out=encode(row(name, "podman", image)))
    f.refused(1, "no default container", "show")

    other_scope = Fixture()
    other_scope.ok("list", "--output", "json", out='{"containers":[]}\n')

    read, write = os.pipe()
    os.close(read)
    res = subprocess.run([str(NOKO), "sandbox", "container", "list"], env=f.env(), stdout=write,
                         stderr=subprocess.PIPE, timeout=60)
    os.close(write)
    check(res.returncode == 1, f"closed stdout: {res.returncode}")
    check(f.calls() == [], "configuration management called an engine")


def damaged():
    f = Fixture()
    f.ok("register", "one", "--runtime", "podman", "--image", "i:1")
    good = f.file.read_bytes()
    commands = [["list"], ["show", "one"], ["register", "two", "--runtime", "podman", "--image", "i"],
                ["default", "one"], ["default", "--clear"], ["remove", "one", "--force"]]
    for damage in [b"[profiles.one]\n", good + good, b"default = 'gone'\n", b"\xff"]:
        f.file.write_bytes(damage)
        for args in commands:
            f.refused(1, "invalid container registry", *args)
        f.refused(125, "invalid container registry", "show", "one", "--resolve")
    f.file.write_bytes(good)
    f.file.chmod(0o640)
    for args in commands:
        f.refused(1, "unsafe", *args)
    f.file.chmod(0o600)
    f.ok("show", "one")
    check(f.calls() == [], "a damaged registry reached an engine")


def resolution():
    f = Fixture()
    podman, docker = str(f.bin / "podman"), str(f.bin / "docker")
    f.ok("register", "pod", "--runtime", "podman", "--image", "img:p")
    f.ok("register", "dock", "--runtime", "docker", "--image", "img:d")
    f.ok("default", "pod")
    check(f.calls() == [], "registration probed")

    def resolved(runtime, image, runner, *args, **extra):
        before = f.snapshot()
        want = {"image": image, "runner_path": runner, "runtime": runtime}
        f.ok("show", *args, "--resolve", "--output", "json", out=encode(want), **extra)
        check(f.snapshot() == before, "resolution wrote state")

    def unresolved(message, *args, code=125, calls=0, **extra):
        f.refused(code, message, "show", *args, "--resolve", **extra)
        seen = f.calls()
        check(len(seen) == calls, f"{message}: calls {seen}")

    resolved("podman", "img:p", podman)
    check(f.calls() == [f"{podman} image inspect img:p"], "podman argv")
    keys = {line.split("=", 1)[0] for line in f.env_log.read_text().splitlines() if "=" in line}
    check({"HOME", "PATH", "XDG_RUNTIME_DIR"} <= keys <= {"HOME", "PATH", "XDG_RUNTIME_DIR", "PWD", "SHLVL", "_", "OLDPWD"},
          f"probe environment {keys}")
    resolved("docker", "img:d", docker, "dock")
    check(f.calls() == [f"{docker} --host {DOCKER_DEFAULT} image inspect img:d"], "docker argv")

    def configured(body):
        f.config("[sandbox.default_container]\n" + body)

    configured("image = 'img:o'\n")
    resolved("podman", "img:o", podman)
    configured("profile = 'dock'\n")
    resolved("docker", "img:d", docker)
    resolved("podman", "img:p", podman, "pod")
    configured("profile = 'dock'\nimage = 'img:w'\n")
    resolved("docker", "img:w", docker)
    configured("runtime = 'docker'\nimage = 'img:r'\n")
    resolved("docker", "img:r", docker)
    f.calls()
    for body, message in [("runtime = 'docker'\n", "image is missing"),
                          ("profile = 'dock'\nruntime = 'podman'\n", "different runtimes"),
                          ("profile = 'gone'\n", "profile unavailable"),
                          ("runtime = 'lxc'\n", "(runtime)"),
                          ("image = '-x'\n", "(image)")]:
        configured(body)
        unresolved(message)
    for body in ["image = 1\n", "image = 'a'\nimage = 'b'\n"]:
        configured(body)
        unresolved("configuration", code=2)
        resolved("podman", "img:p", podman, "pod")
        f.calls()
    configured("")
    (f.root / "config.toml").chmod(0o644)
    unresolved("configuration", code=2)
    (f.root / "config.toml").unlink()

    local = "unix:///synthetic/local.sock"
    resolved("docker", "img:d", docker, "dock", DOCKER_HOST=local)
    check(f.calls() == [f"{docker} --host {local} image inspect img:d"], "DOCKER_HOST argv")
    resolved("podman", "img:p", podman, "pod", CONTAINER_HOST=local)
    check(f.calls() == [f"{podman} --url {local} image inspect img:p"], "CONTAINER_HOST argv")
    for remote in ["tcp://192.0.2.1:2375", "ssh://synthetic.invalid", "unix://relative"]:
        unresolved("local socket", "dock", DOCKER_HOST=remote)
        unresolved("local socket", "pod", CONTAINER_HOST=remote)
    meta = f.home / ".docker" / "contexts" / "meta" / hashlib.sha256(b"near").hexdigest()
    meta.mkdir(parents=True)
    named = "unix:///synthetic/context.sock"
    (meta / "meta.json").write_text(json.dumps({"Name": "near", "Endpoints": {"docker": {"Host": named}}}))
    resolved("docker", "img:d", docker, "dock", DOCKER_CONTEXT="near")
    check(f.calls() == [f"{docker} --host {named} image inspect img:d"], "context argv")
    resolved("docker", "img:d", docker, "dock", DOCKER_CONTEXT="near", DOCKER_HOST=local)
    check(f.calls() == [f"{docker} --host {local} image inspect img:d"], "host precedes context")
    unresolved("DOCKER_CONTEXT", "dock", DOCKER_CONTEXT="absent")
    (meta / "meta.json").write_text("{")
    unresolved("DOCKER_CONTEXT", "dock", DOCKER_CONTEXT="near")

    custom = str(f.custom / "podman")
    f.ok("register", "custom", "--runtime", "podman", "--image", "img:c", "--runner-path", custom)
    resolved("podman", "img:c", custom, "custom")
    check(f.calls() == [f"{custom} image inspect img:c"], "explicit runner argv")
    f.ok("register", "gone", "--runtime", "podman", "--image", "img:c", "--runner-path", str(f.base / "nothing"))
    unresolved("runner is unavailable", "gone")
    unresolved("runner is unavailable", "pod", PATH="")
    unresolved("runner is unavailable", "pod", PATH="bin:.")
    f.ok("register", "apple", "--runtime", "apple-container", "--image", "img:a", "--runner-path", custom)
    unresolved("not admitted", "apple")
    unresolved("profile unavailable", "nobody")

    f.flag("fail", True)
    unresolved("image is unavailable", "pod", calls=1)
    f.flag("fail", False)
    f.flag("flood", True)
    unresolved("image is unavailable", "pod", calls=1)
    f.flag("flood", False)
    f.flag("noisy", True)
    unresolved("image is unavailable", "pod", calls=1)
    f.flag("noisy", False)
    # Output of exactly the stream bound is still admitted.
    f.flag("full", True)
    resolved("podman", "img:p", podman, "pod")
    check(f.calls() == [f"{podman} image inspect img:p"], "stream bound argv")
    f.flag("full", False)
    f.flag("hang", True)
    started = time.monotonic()
    unresolved("image is unavailable", "pod", calls=1)
    check(4.5 <= time.monotonic() - started < 25, "deadline")
    pid = int(f.pid_log.read_text())
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        pass
    else:
        check(False, "the timed out engine double survived")
    f.flag("hang", False)
    resolved("podman", "img:p", podman, "pod")
    f.calls()

    # The explicit default request and a concrete default resolve the same way.
    resolved("podman", "img:p", podman, "--default")
    f.ok("default", "--runtime", "docker", "--image", "img:k", out="")
    resolved("docker", "img:k", docker)
    check(f.calls() == [f"{podman} image inspect img:p", f"{docker} --host {DOCKER_DEFAULT} image inspect img:k"],
          "default request argv")

    for args in [["list"], ["show", "pod"], ["show"], ["default", "dock"], ["remove", "gone"],
                 ["register", "late", "--runtime", "docker", "--image", "i"]]:
        f.ok(*args)
    check(f.calls() == [], "a plain operation called an engine")


def interrupted():
    f = Fixture()
    f.ok("register", "one", "--runtime", "podman", "--image", "i:1")
    before = f.file.read_bytes()
    res = f.run("register", "two", "--runtime", "podman", "--image", "i:2", binary=CRASH)
    check(res.returncode == 70, f"crash build: {res.returncode} {res.stderr!r}")
    check(f.file.read_bytes() == before, "interrupted write changed the registry")
    leftovers = sorted(p.name for p in f.root.glob(".containers.*.tmp"))
    check(len(leftovers) == 1, f"leftovers {leftovers}")
    f.ok("list", "--output", "json", out=encode({"containers": [row("one", "podman", "i:1")]}))
    f.ok("register", "two", "--runtime", "podman", "--image", "i:2")
    rows = [row("one", "podman", "i:1"), row("two", "podman", "i:2")]
    f.ok("list", "--output", "json", out=encode({"containers": rows}))
    check(sorted(p.name for p in f.root.glob(".containers.*.tmp")) == leftovers, "removed a foreign scratch file")


def concurrent():
    f = Fixture()

    def start(name, image):
        return subprocess.Popen([str(NOKO), "sandbox", "container", "register", name, "--runtime", "podman",
                                 "--image", image], env=f.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def finish(children):
        results = []
        for child in children:
            out, err = child.communicate(timeout=60)
            results.append((child.returncode, out, err))
        return results

    names = [f"w{i}" for i in range(12)]
    for code, _, err in finish([start(name, "i:" + name) for name in names]):
        check(code == 0, f"distinct writer failed: {err!r}")
    shown = json.loads(f.ok("list", "--output", "json"))["containers"]
    check([r["name"] for r in shown] == sorted(names), f"lost update: {shown}")
    for attempt in range(8):
        name = f"d{attempt}"
        results = finish([start(name, "first:1"), start(name, "second:1")])
        check(sorted(r[0] for r in results) == [0, 1], f"duplicate winners: {results}")
        winner = "first:1" if results[0][0] == 0 else "second:1"
        check(json.loads(f.ok("show", name, "--output", "json"))["image"] == winner, "loser overwrote the winner")


for case in (empty_and_malformed, lifecycle, damaged, resolution, interrupted, concurrent):
    case()
    print(f"ok: {case.__name__}")
