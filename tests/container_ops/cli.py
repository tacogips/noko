"""Real noko executables over private synthetic homes and recording engine doubles.

usage: cli.py NOKO WORK_DIR

No live engine, user home, network or service is touched. `--open-installer`
is never invoked.
"""
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile

NOKO = pathlib.Path(sys.argv[1]).resolve()
WORK = pathlib.Path(sys.argv[2]).resolve()
HUGE_MIB = str(2**62)
SCRIPT = ("# Install apple-container\n# Official installer: https://github.com/apple/container/releases\n"
          "# No pinned installation command is available for this platform.\n")
SKIPPED = ("reclaim skipped: set --keep-storage-mib, [container_storage] build_cache_budget_mib, "
           "or NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB")


def check(condition, detail):
    if not condition:
        raise SystemExit(f"FAIL: {detail}")


class Fixture:
    def __init__(self):
        self.base = pathlib.Path(tempfile.mkdtemp(prefix="cli.", dir=WORK)).resolve()
        self.home = self.base / "home"
        self.bin = self.base / "bin"
        self.cwd = self.base / "work"
        self.data = self.base / "data"
        for path in (self.home, self.bin, self.cwd, self.data):
            path.mkdir(mode=0o700)
        self.log = self.base / "calls.log"
        self.env_log = self.base / "env.log"
        self.double("docker", json.dumps({"DockerRootDir": str(self.data)}))
        self.double("podman", json.dumps({"store": {"graphRoot": str(self.data)}}))
        # Records any launch of the Apple runtime, which is never admitted.
        self.double("container", "{}")
        self.root = self.home / ".noko"

    def double(self, name, info):
        base = self.base
        (base / f"{name}.info").write_text(info)
        path = self.bin / name
        path.write_text(
            "#!/bin/sh\n"
            f"printf '%s\\n' \"{name} $*\" >> '{self.log}'\n"
            f"/usr/bin/env > '{self.env_log}'\n"
            f"if [ -e '{base}/hang' ]; then exec /bin/sleep 30; fi\n"
            "case \"$*\" in\n"
            f"*'info --format json') exec /bin/cat '{base}/{name}.info' ;;\n"
            "*'system df --format json') printf '{\"z\":2,\"a\":1}' ;;\n"
            f"*'builder prune --help') if [ -e '{base}/unsupported' ]; then printf 'usage'; "
            "else printf '  --keep-storage bytes'; fi ;;\n"
            f"*'builder prune --force --keep-storage '*) if [ -e '{base}/pruneremoves' ]; "
            f"then /bin/rmdir '{self.data}'; fi; [ ! -e '{base}/prunefail' ] ;;\n"
            "*) exit 9 ;;\n"
            "esac\n")
        path.chmod(0o755)

    def env(self, **extra):
        env = {"HOME": str(self.home), "PATH": str(self.bin), "SECRET_SENTINEL": "must-not-leak"}
        env.update(extra)
        return env

    def run(self, *args, **extra):
        return subprocess.run([str(NOKO), *args], env=self.env(**extra), cwd=self.cwd, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=60)

    def profile(self, name, runtime):
        for args in (["register", name, "--runtime", runtime, "--image", "i:1"], ["default", name]):
            res = self.run("sandbox", "container", *args)
            check(res.returncode == 0, f"register {args}: {res.stderr!r}")

    def storage(self, code, *args, **extra):
        res = self.run("storage", "container", *args, **extra)
        check(res.returncode == code and res.stderr == b"", f"{args}: {res.returncode} {res.stderr!r} {res.stdout!r}")
        report = json.loads(res.stdout)
        compact = json.dumps(report, separators=(",", ":"), sort_keys=True, ensure_ascii=False) + "\n"
        check(res.stdout.decode() == compact, f"{args}: not compact sorted JSON {res.stdout!r}")
        return report

    def refused(self, code, message, *args, **extra):
        res = self.run(*args, **extra)
        check(res.returncode == code and res.stdout == b"" and message.encode() in res.stderr,
              f"{args}: {res.returncode} {res.stdout!r} {res.stderr!r}, want {code} {message!r}")

    def calls(self):
        if not self.log.exists():
            return []
        lines = self.log.read_text().splitlines()
        self.log.unlink()
        return lines

    def private(self, path, text):
        path.parent.mkdir(mode=0o700, exist_ok=True)
        path.write_text(text)
        path.chmod(0o600)

    def paths(self, report):
        return [row["path"] for row in report["capacity"]]


DOCKER = "docker --host unix:///var/run/docker.sock "


def grammar():
    f = Fixture()
    for flag in ["-h", "--help"]:
        res = f.run("storage", "container", flag)
        check(res.returncode == 0 and res.stderr == b"" and res.stdout.startswith(
            b"Usage: noko storage container "), f"help {res}")
    for args in [["x"], ["--reclaim=true"], ["--output", "yaml"], ["--working-dir"], ["--working-dir="], ["-x"]]:
        f.refused(2, "", "storage", "container", *args)
    f.refused(2, "--keep-storage-mib requires --reclaim", "storage", "container", "--keep-storage-mib", "1")
    f.refused(2, "--keep-storage-mib must be between 1 and 10485760", "storage", "container", "--reclaim",
              "--keep-storage-mib=10485761")
    check(not f.root.exists() and f.calls() == [], "usage or help observed the host")


def read_only():
    f = Fixture()
    f.profile("d", "docker")
    f.calls()
    report = f.storage(0)
    check(report["status"] == "ok" and report["runtime"] == "docker" and report["diagnostics"] == []
          and report["usage"] == {"a": 1, "z": 2} and "reclaim" not in report
          and report["policy"] == {"commandTimeoutSeconds": 120}
          and f.paths(report) == [str(f.data), str(f.cwd)], report)
    check(f.calls() == [DOCKER + "info --format json", DOCKER + "system df --format json"], "read-only calls")
    seen = f.env_log.read_text()
    check("SECRET_SENTINEL" not in seen and f"HOME={f.home}\n" in seen, f"runner environment {seen}")
    res = f.run("storage", "container", "--output", "text")
    lines = res.stdout.decode().splitlines()
    check(res.returncode == 0 and lines[:3] == ["Container storage: ok", "Runtime: docker",
                                                "Command timeout: 120 seconds"], res.stdout)
    check(lines[3].startswith(f"{f.data}: ") and lines[4].startswith(f"{f.cwd}: ")
          and lines[5] == 'Runtime usage: {"a":1,"z":2}' and len(lines) == 6, res.stdout)
    # A virtual machine path that the host lacks measures HOME.
    (f.base / "docker.info").write_text('{"DockerRootDir":"/nonexistent-vm/docker"}')
    check(f.paths(f.storage(0)) == [str(f.home), str(f.cwd)], "VM path substitution")
    (f.base / "docker.info").write_text('{"DockerRootDir":"relative"}')
    report = f.storage(0)
    check(report["status"] == "unknown" and f.paths(report) == [str(f.cwd)] and report["diagnostics"] ==
          ["container data volume unavailable: runtime data volume is not absolute"], report)


def reclaim():
    f = Fixture()
    f.profile("d", "docker")
    f.calls()
    head = [DOCKER + "info --format json", DOCKER + "system df --format json"]
    report = f.storage(1, "--reclaim")
    check(report["diagnostics"] == [SKIPPED] and "reclaim" not in report and f.calls() == head, report)
    report = f.storage(0, "--reclaim", "--keep-storage-mib", "64")
    check(report["reclaim"] == {"success": True} and report["status"] == "ok" and len(report["capacity"]) == 2, report)
    check(f.calls() == head + [DOCKER + "builder prune --help",
                               DOCKER + "builder prune --force --keep-storage 64MiB"], "reclaim order")
    (f.base / "prunefail").touch()
    report = f.storage(1, "--reclaim", "--keep-storage-mib=64")
    check(report["reclaim"] == {"success": False}
          and report["diagnostics"] == ["reclaim failed: container command failed"], report)
    f.calls()
    (f.base / "unsupported").touch()
    report = f.storage(1, "--reclaim", "--keep-storage-mib=64")
    check(report["diagnostics"] == ["reclaim is unsupported for this runtime"] and "reclaim" not in report
          and f.calls() == head + [DOCKER + "builder prune --help"], report)

    g = Fixture()
    g.profile("p", "podman")
    g.calls()
    url = "unix:///private/synthetic.sock"
    report = g.storage(0, "--reclaim", "--keep-storage-mib=5", CONTAINER_HOST=url)
    calls = g.calls()
    check(report["runtime"] == "podman" and calls[-1] == f"podman --url {url} builder prune --force "
          "--keep-storage 5MiB" and len(calls) == 4, calls)


def unavailable():
    f = Fixture()
    report = f.storage(0)
    check(report["diagnostics"] == ["no container runtime found"] and "runtime" not in report
          and f.paths(report) == [str(f.cwd)], report)
    report = f.storage(1, "--reclaim", "--keep-storage-mib=1")
    check(report["diagnostics"][-1] == "reclaim target unavailable", report)
    f.profile("a", "apple-container")
    f.calls()
    for code, args in [(0, []), (1, ["--reclaim", "--keep-storage-mib=1"])]:
        report = f.storage(code, *args)
        check(report["runtime"] == "apple-container"
              and report["diagnostics"][0] == "Apple container runtime is not admitted", report)
    check(f.calls() == [], "an unadmitted Apple target ran a process")
    f.profile("d", "docker")
    f.calls()
    report = f.storage(1, "--reclaim", "--keep-storage-mib=1", DOCKER_HOST="tcp://192.0.2.1:2375")
    check(report["status"] == "unknown" and report["diagnostics"][-1] == "reclaim target unavailable", report)
    check(f.calls() == [], "a refused or unavailable target ran a process")
    (f.base / "hang").touch()
    report = f.storage(0, NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS="1")
    check(report["status"] == "unknown" and report["diagnostics"] == [
        "container data volume unavailable: container command timed out",
        "container usage unavailable: container command timed out"], report)


def recheck():
    f = Fixture()
    f.profile("d", "docker")
    f.private(f.cwd / ".noko" / "config.toml", "[container_storage]\nbuild_cache_budget_mib = 20\n")
    f.calls()
    # The configured budget drives the prune and the option overrides it.
    for args, size in [([], "20MiB"), (["--keep-storage-mib=7"], "7MiB")]:
        f.storage(0, "--reclaim", *args)
        check(f.calls()[-1] == DOCKER + "builder prune --force --keep-storage " + size, f"budget {size}")
    # Capacity is measured again after the prune, not reused.
    (f.base / "pruneremoves").touch()
    report = f.storage(0, "--reclaim")
    check(report["status"] == "unknown" and report["reclaim"] == {"success": True}
          and f.paths(report) == [str(f.cwd)]
          and report["diagnostics"] == ["capacity unavailable after reclaim: statvfs failed"], report)


def selection():
    f = Fixture()
    f.profile("d", "docker")
    f.calls()
    config = f.base / "docker-config"
    local = "unix:///private/synthetic-context.sock"
    for name, host in [("near", local), ("far", "tcp://192.0.2.1:2375")]:
        meta = config / "contexts" / "meta" / hashlib.sha256(name.encode()).hexdigest()
        meta.mkdir(parents=True)
        (meta / "meta.json").write_text(json.dumps({"Name": name, "Endpoints": {"docker": {"Host": host}}}))
    f.storage(0, DOCKER_CONFIG=str(config), DOCKER_CONTEXT="near")
    calls = f.calls()
    check(calls == [f"docker --host {local} info --format json",
                    f"docker --host {local} system df --format json"], calls)
    for name in ["far", "absent"]:
        report = f.storage(0, DOCKER_CONFIG=str(config), DOCKER_CONTEXT=name)
        check(report["status"] == "unknown" and f.paths(report) == [str(f.cwd)] and f.calls() == [],
              f"context {name}: {report}")

    # An explicit runner path is used when PATH holds no runner of that name.
    g = Fixture()
    pinned = g.base / "pinned-docker"
    (g.bin / "docker").rename(pinned)
    for args in [["register", "d", "--runtime", "docker", "--image", "i:1", "--runner-path", str(pinned)],
                 ["default", "d"]]:
        res = g.run("sandbox", "container", *args)
        check(res.returncode == 0, f"register {args}: {res.stderr!r}")
    g.calls()
    report = g.storage(0)
    check(report["status"] == "ok" and len(g.calls()) == 2, report)


def low():
    f = Fixture()
    for args in [[], ["--reclaim", "--keep-storage-mib=1"]]:
        report = f.storage(3, *args, NOKO_CONTAINER_MIN_FREE_MIB=HUGE_MIB)
        check(report["status"] == "low" and report["capacity"], report)
    f.profile("d", "docker")
    report = f.storage(3, "--reclaim", "--keep-storage-mib=1", NOKO_CONTAINER_MIN_FREE_MIB=HUGE_MIB)
    check(report["reclaim"] == {"success": True} and report["status"] == "low", report)


def layers():
    f = Fixture()
    user = f.root / "config.toml"
    project = f.cwd / ".noko" / "config.toml"
    f.private(user, "[container_storage]\nminimum_free_mib = 1\nbuild_cache_budget_mib = 10\n"
                    "command_timeout_seconds = 30\n")
    f.private(project, "[container_storage]\nbuild_cache_budget_mib = 20\n")
    check(f.storage(0)["policy"] == {"buildCacheBudgetMiB": 20, "commandTimeoutSeconds": 30, "minimumFreeMiB": 1},
          "project over user")
    check(f.storage(0, NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB="30", NOKO_CONTAINER_MIN_FREE_MIB="0",
                    NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS="0")["policy"]
          == {"buildCacheBudgetMiB": 30, "commandTimeoutSeconds": 120}, "environment over files")
    other = f.base / "other"
    other.mkdir()
    for args in [["--working-dir", str(other)], ["--working-dir=../other"]]:
        check(f.storage(0, *args)["policy"]["buildCacheBudgetMiB"] == 10, "working directory")

    bad = "invalid container storage configuration"
    for name in ["NOKO_CONTAINER_MIN_FREE_MIB", "NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB"]:
        f.refused(1, f"invalid {name}", "storage", "container", **{name: "-1"})
    f.refused(1, "invalid NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS", "storage", "container",
              NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS="3601")
    for text in ["[container_storage]\n[container_storage]\n", "[container_storage]\nminimum_free_mib = -1\n",
                 "[container_storage\n"]:
        f.private(project, text)
        f.refused(1, bad, "storage", "container")
    target = f.base / "linked.toml"
    f.private(target, "")
    project.unlink()
    project.symlink_to(target)
    f.refused(1, bad, "storage", "container")
    project.unlink()
    project.parent.rmdir()
    project.parent.symlink_to(f.root)
    f.refused(1, bad, "storage", "container")
    project.parent.unlink()
    user.chmod(0o644)
    f.refused(1, bad, "storage", "container")


def setup():
    f = Fixture()
    plan = json.dumps({"installer": "https://github.com/apple/container/releases", "runtime": "apple-container",
                       "script": SCRIPT}, separators=(",", ":"), sort_keys=True) + "\n"
    for args, out in [([], SCRIPT), (["--dry-run"], SCRIPT), (["--print-script"], SCRIPT),
                      (["--output", "json"], plan), (["--dry-run", "--output=json"], plan),
                      (["--print-script", "--output=json"], SCRIPT),
                      (["--help"], "Usage: noko setup container [--dry-run | --print-script | --yes "
                                   "| --open-installer]\n")]:
        res = f.run("setup", "container", *args)
        check(res.returncode == 0 and res.stderr == b"" and res.stdout.decode() == out, f"setup {args}: {res}")
    f.refused(1, "no pinned installation steps are available for this platform; use --open-installer",
              "setup", "container", "--yes")
    for args in [["--yes", "--dry-run"], ["--print-script", "--dry-run"], ["--dry-run", "--dry-run"],
                 ["--yes=1"], ["x"], ["--output", "yaml"]]:
        f.refused(2, "Usage: noko setup container", "setup", "container", *args)
    check(not f.root.exists() and f.calls() == [], "setup created state or ran a runtime")


def other_routes():
    f = Fixture()
    res = f.run("storage", "--help")
    check(res.returncode == 0 and res.stdout.startswith(b"Usage: noko storage <command>"), f"storage help {res}")
    res = f.run("storage", "compact", "--help")
    check(res.returncode == 0 and res.stdout and b"noko storage container" not in res.stdout,
          f"storage compact {res}")
    res = f.run("sandbox", "container", "list")
    check(res.returncode == 0 and res.stdout == b"No container profiles configured.\n", f"sandbox {res}")


for case in (grammar, read_only, reclaim, unavailable, recheck, selection, low, layers, setup, other_routes):
    case()
    print(f"ok: {case.__name__}", flush=True)
