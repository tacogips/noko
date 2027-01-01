"""Foreground owner of one literal native completion task."""

from contextlib import ExitStack
from dataclasses import dataclass
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
import unicodedata

SUITE = Path("tests/native_completion")
# Isolated Python omits the script's directory. Use only our checkout helper.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch_custody import (
    Approval, HeldFile, LocalConfig, Mode, Output, Refusal, Slot, canonical, directory,
    entry_stat, external_dir, hold_dir, hold_pair, identity, new_evidence, no_extended_acl,
    pin, private_leaf, protected_path, recheck, require,
)

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes

RAVEN_PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
SCOPES = ("desktop", "productivity", "social", "services", "rehearsal")
SELECTOR = "NOKO_COMPLETION_APPROVAL_SHA256"
MODE = "ODIN_CHECK_RELEASE"
SYSTEM = "/usr/bin:/bin"
CLT = Path("/Library/Developer/CommandLineTools")
HAKO = Path("vendor/hako/.raven/libhako_sqlite.a")
TLS = Path("vendor/odin-http-client/.raven/tls")
SANDBOX = "/usr/bin/sandbox-exec"
OFFLINE = "(version 1) (allow default) (deny network*)"
SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
PRIVATE_DIRS = {
    "HOME": "home", "XDG_CONFIG_HOME": "config", "XDG_DATA_HOME": "data",
    "XDG_STATE_HOME": "state", "XDG_CACHE_HOME": "cache", "TMPDIR": "tmp",
}
VET = ("-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access",
       "-custom-attribute:raven_checked,raven_wrap")


@dataclass(frozen=True)
class Entry:
    scope: str
    release: bool
    approval: str | None

    @classmethod
    def read(cls, argv, env):
        require(len(argv) == 1 and argv[0] in SCOPES, "expected one fixed native completion scope")
        for key in env:
            require(not (key == "NOKO_SOCIAL_CASES" or key.startswith("NOKO_DELIVERY_")
                         or (key.startswith("NOKO_COMPLETION_") and key != SELECTOR)),
                    f"forbidden entry variable: {key}")
        mode = env.get(MODE, "")
        require(mode in ("", "1"), "ODIN_CHECK_RELEASE must be 1, or unset or empty")
        scope = argv[0]
        approval = None
        if scope == "rehearsal" or (scope == "services" and mode == "1"):
            approval = pin(env.get(SELECTOR, ""))
        return cls(scope, mode == "1", approval)


def placement_environment(env):
    require(Path(env.get("HOME", "")).is_absolute(), "expected an original absolute HOME")
    result = {"HOME": env["HOME"], "PATH": SYSTEM, "LC_ALL": "C"}
    if "ODIN_BUILD_ROOT" in env:
        result["ODIN_BUILD_ROOT"] = env["ODIN_BUILD_ROOT"]
    return result


def scope_environment(entry, scratch, evidence, placement, path):
    env = {"PATH": path, "LC_ALL": "C", "ODIN_BUILD_ROOT": str(placement.parent),
           "RAVEN_OUTPUT_DIR": str(evidence)}
    if entry.release:
        env[MODE] = "1"
    for variable, name in PRIVATE_DIRS.items():
        child = scratch / name
        child.mkdir()
        env[variable] = str(child)
    env["TMP"] = env["TEMP"] = env["TMPDIR"]
    return env


def tools(stack, env):
    require(sys.version_info[:3] == (3, 13, 18) and sys.flags.isolated
            and sys.dont_write_bytecode and sys.flags.optimize == 0,
            "use the mise Python 3.13.18 with -IB and assertions enabled")
    python = Path(sys.executable).resolve(strict=True)
    selected = shutil.which("odin", path=env.get("PATH", ""))
    require(selected and Path(selected).is_absolute(), "missing absolute mise Odin")
    odin = Path(selected).resolve(strict=True)
    require(odin.name == "odin", "expected Odin's physical executable spelling")
    for child in ("base", "core"):
        directory(odin.parent / child)
    held = [HeldFile.open(stack, path, executable=True) for path in (python, odin)]
    search = os.pathsep.join((str(python.parent), str(odin.parent), SYSTEM))
    check_aliases(python, odin, search)
    return held, search


def check_aliases(python, odin, search):
    for name, expected in (("python", python), ("python3", python), ("odin", odin)):
        candidate = shutil.which(name, path=search)
        require(candidate and Path(candidate).resolve(strict=True) == expected,
                f"{name} on the scope PATH differs from the captured tool")
        if expected == python:
            require(Path(candidate).parent == python.parent, f"{name} must come from mise Python")


def fingerprint(item, expected):
    require(item.digest() == expected, f"file digest changed: {item.path}")


class Interrupted(Exception):
    pass


@dataclass(frozen=True)
class Query:
    label: str
    argv: list[str]
    status: int | None
    stdout: bytes
    stderr: bytes


def open_log(parent, leaf, mode):
    append = os.O_APPEND if leaf == "receipt.jsonl" else 0
    return open(parent.path / leaf, mode, opener=lambda _, flags: os.open(
        leaf, flags | append | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=parent.fd))


def check_log(parent, stream):
    name = Path(stream.name)
    held = os.fstat(stream.fileno())
    require(stat.S_ISREG(held.st_mode) and held.st_uid == os.geteuid()
            and stat.S_IMODE(held.st_mode) == 0o600 and held.st_nlink == 1
            and identity(entry_stat(parent, name.name)) == identity(held)
            and identity(name.lstat()) == identity(held),
            f"command or receipt log changed: {name}")


class Owner:
    def __init__(self):
        self.evidence = None
        self.status_log = None
        self.receipt = None
        self.queries = []
        self.logs = {}
        self.binding = None
        self.revision = None
        self.interrupted = None

    def bind(self, stack, output, evidence):
        self.evidence = evidence
        self.binding = lambda: recheck(output, evidence, None)
        self.binding()
        self.receipt = stack.enter_context(open_log(evidence, "receipt.jsonl", "x+b"))
        self.status_log = evidence.path / "receipt.jsonl"
        for query in self.queries:
            path = evidence.path / (query.label + ".log")
            stderr = evidence.path / (query.label + ".stderr.log")
            paths = {"log": str(path), "stderr": str(stderr)}
            self.record(command=query.label, argv=query.argv, revision=None, **paths)
            for name, data in ((path.name, query.stdout), (stderr.name, query.stderr)):
                self.binding()
                with open_log(evidence, name, "xb") as stream:
                    stream.write(data)
                    stream.flush()
                    self.remember_log(stream)
            self.record(command=query.label, exit=query.status, **paths)

    def stop(self, signum, _frame):
        if self.interrupted is None:
            self.interrupted = signum

    def check_signal(self):
        if self.interrupted is not None:
            raise Interrupted

    def record(self, *, held_only=False, **event):
        if not held_only:
            self.evidence.recheck()
            check_log(self.evidence, self.receipt)
        self.receipt.write((json.dumps(event) + "\n").encode("utf-8"))
        self.receipt.flush()

    def remember_log(self, stream):
        check_log(self.evidence, stream)
        self.logs[Path(stream.name).name] = identity(os.fstat(stream.fileno()))

    def check_logs(self):
        self.evidence.recheck()
        check_log(self.evidence, self.receipt)
        for name, expected in self.logs.items():
            require(identity(entry_stat(self.evidence, name)) == expected,
                    f"completed log changed: {self.evidence.path / name}")

    @staticmethod
    def signal_group(child, signum):
        try:
            os.killpg(child.pid, signum)
            return True
        except ProcessLookupError:
            return False

    def wait(self, child, exporter):
        while self.interrupted is None:
            try:
                result = child.wait(timeout=0.2)
                if self.signal_group(child, signal.SIGKILL):
                    raise Refusal("child exited with processes still in its group")
                return result
            except subprocess.TimeoutExpired:
                continue
        # The exporter owns a separate delivery group and reaps it on TERM.
        # Its cleanup must finish before the frozen inputs can be removed.
        self.signal_group(child, signal.SIGTERM)
        if exporter:
            child.wait()
        else:
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.signal_group(child, signal.SIGKILL)
                child.wait()
        self.signal_group(child, signal.SIGKILL)
        return child.returncode

    def query(self, label, argv, env):
        self.check_signal()
        argv = [os.fspath(arg) for arg in argv]
        result = None
        stdout = stderr = b""
        deadline = time.monotonic() + 10
        try:
            with subprocess.Popen(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, process_group=0) as child:
                try:
                    while self.interrupted is None and time.monotonic() < deadline:
                        try:
                            stdout, stderr = child.communicate(timeout=0.2)
                            require(not self.signal_group(child, signal.SIGKILL),
                                    f"{label} left processes in its group")
                            break
                        except subprocess.TimeoutExpired:
                            continue
                    else:
                        self.signal_group(child, signal.SIGTERM)
                        try:
                            stdout, stderr = child.communicate(timeout=1)
                        except subprocess.TimeoutExpired:
                            self.signal_group(child, signal.SIGKILL)
                            try:
                                stdout, stderr = child.communicate(timeout=2)
                            except subprocess.TimeoutExpired as error:
                                stdout, stderr = error.output or b"", error.stderr or b""
                                self.check_signal()
                                raise Refusal(f"{label} pipes remained open after termination") from error
                        self.check_signal()
                        raise Refusal(f"{label} exceeded its preflight deadline")
                finally:
                    if child.returncode is None:
                        self.signal_group(child, signal.SIGKILL)
                        child.wait()
                    self.signal_group(child, signal.SIGKILL)
                    result = child.returncode
        finally:
            self.queries.append(Query(label, argv, result, stdout, stderr))
        self.check_signal()
        if result:
            raise subprocess.CalledProcessError(result, argv)
        return stdout

    def command(self, label, argv, env, *, capture=False, exporter=False):
        self.check_signal()
        self.binding()
        self.check_logs()
        argv = [os.fspath(arg) for arg in argv]
        path = self.evidence.path / (label + ".log")
        result = None
        with open_log(self.evidence, path.name, "x+b") as stream:
            check_log(self.evidence, stream)
            self.record(command=label, argv=argv, revision=self.revision, log=str(path))
            try:
                self.check_signal()
                self.evidence.recheck()
                check_log(self.evidence, stream)
                with subprocess.Popen(argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                                      stdout=stream, stderr=subprocess.STDOUT, process_group=0) as child:
                    try:
                        result = self.wait(child, exporter)
                    finally:
                        if child.returncode is None:
                            self.signal_group(child, signal.SIGKILL)
                            child.wait()
                        result = child.returncode
            finally:
                self.record(held_only=True, command=label, exit=result, log=str(path))
                try:
                    self.remember_log(stream)
                    self.binding()
                    self.check_logs()
                except (Refusal, OSError, ValueError) as error:
                    if self.interrupted is None and not result:
                        raise
                    self.record(held_only=True, error=str(error))
                    print(f"native completion: {error}", file=sys.stderr)
            if capture:
                stream.seek(0)
                captured = stream.read()
        self.check_signal()
        if result:
            raise subprocess.CalledProcessError(result, argv)
        if capture:
            return captured

    def revision_at(self, label, env):
        raw = self.command(label, [SANDBOX, "-p", OFFLINE, "/usr/bin/git",
                                  "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                                  "rev-parse", "--verify", "HEAD"],
                           {**env, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                            "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
                            "GIT_TERMINAL_PROMPT": "0"}, capture=True)
        require(re.fullmatch(rb"[0-9a-f]{40}\n", raw), "expected a complete checkout revision")
        return pin(raw[:-1].decode(), 40)


def path_reply(raw):
    require(raw.endswith(b"\n"), "expected a newline-terminated path from Raven")
    value = raw[:-1].decode("utf-8")
    path = Path(value)
    require(path.is_absolute() and str(path) == value and path.anchor == "/"
            and ".." not in path.parts
            and not any(unicodedata.category(char) in ("Cc", "Cs") for char in value),
            "invalid Raven placement path")
    return path


def raven_resolver(stack, checkout):
    parent = hold_dir(stack, checkout.path / "bin", checkout)
    protected_path(parent.path)
    no_extended_acl(parent.fd)
    exe = HeldFile.open(stack, parent.path / "raven", parent_fd=parent.fd, executable=True)
    receipt = HeldFile.open(stack, parent.path / ".raven-bootstrap.json", parent_fd=parent.fd)
    for item in (exe, receipt):
        require(item.info.st_uid in (0, os.geteuid()) and not item.info.st_mode & 0o022
                and item.info.st_nlink == 1, f"unsafe Raven bootstrap input: {item.path}")
        no_extended_acl(item.fd)

    def unique(pairs):
        values = dict(pairs)
        require(len(values) == len(pairs), "duplicate Raven bootstrap key")
        return values

    def invalid_constant(value):
        raise Refusal(f"invalid Raven bootstrap JSON constant: {value}")

    receipt.recheck()
    with os.fdopen(os.dup(receipt.fd), "rb") as stream:
        raw = stream.read()
    receipt.recheck()
    require(len(raw) == receipt.info.st_size, "incomplete Raven bootstrap receipt")
    receipt_digest = sha256(raw).hexdigest()
    values = json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=invalid_constant)
    executable_digest = exe.digest()
    require(isinstance(values, dict) and values.get("checkout") == str(checkout.path)
            and values.get("pin") == RAVEN_PIN and values.get("executable") == executable_digest,
            "Raven bootstrap receipt differs from this checkout, pin or executable")

    def verify():
        checkout.recheck()
        parent.recheck()
        protected_path(parent.path)
        no_extended_acl(parent.fd)
        for item, digest in ((exe, executable_digest), (receipt, receipt_digest)):
            require(identity(entry_stat(parent, item.path.name)) == identity(item.info),
                    f"Raven bootstrap input changed: {item.path}")
            no_extended_acl(item.fd)
            fingerprint(item, digest)

    return exe.path, verify


def select_output(stack, owner, ambient):
    checkout = hold_dir(stack, ROOT)
    slot = Slot.read(checkout)
    env = {key: ambient[key] for key in ("HOME", "XDG_CONFIG_HOME", "RAVEN_BUILD_ROOT")
           if key in ambient}
    require(Path(env.get("HOME", "")).is_absolute(), "expected an original absolute HOME")
    env.update(PATH=SYSTEM, LC_ALL="C")
    local = slot.info is not None and slot.target is None
    config = config_bytes = None
    if local and not env.get("RAVEN_BUILD_ROOT"):
        base = Path(env.get("XDG_CONFIG_HOME") or Path(env["HOME"]) / ".config")
        config, config_bytes = LocalConfig.read(ROOT / base / "raven/config.toml")
    resolver, verify_resolver = raven_resolver(stack, checkout)
    replies = []
    for label, args in (("raven-home", ("home",)), ("raven-builds-path", ("builds", "path"))):
        verify_resolver()
        try:
            replies.append(owner.query(label, [SANDBOX, "-p", OFFLINE, resolver, *args,
                                               "--project", ROOT], env))
        finally:
            verify_resolver()
    home, destination = map(path_reply, replies)
    configured = external_dir(stack, destination, checkout, missing=local)
    if local:
        require(home == ROOT / ".raven", "Raven home differs from the original local output")
        require(not env.get("RAVEN_BUILD_ROOT"),
                "local Raven output conflicts with explicit RAVEN_BUILD_ROOT")
        LocalConfig.require_implicit(config_bytes)
        root = hold_dir(stack, home, checkout)
    else:
        require(home == destination, "Raven home disagrees with configured output")
        root = configured
    output = Output(checkout, slot, root, config)
    output.recheck()
    if "RAVEN_OUTPUT_DIR" in ambient:
        assertion = canonical(ambient["RAVEN_OUTPUT_DIR"])
        require(assertion == root.path and os.path.samestat(assertion.lstat(), root.info),
                "RAVEN_OUTPUT_DIR differs from the prepared Raven home")
    output.recheck()
    return output


def modes(owner, env, release):
    mode_env = {"PATH": SYSTEM, "LC_ALL": "C"}
    if release:
        mode_env[MODE] = env[MODE]
    raw = owner.command("check-modes", ["/bin/sh", "-eu", "-c",
                        '. scripts/check-modes.sh; printf "%s\\n" "$check_noko" "$check_tool"'],
                        mode_env, capture=True)
    # The mode helper reads only this entry selector. Entry.read already
    # validated it and the owner has not changed the process environment.
    relative = check_modes.noko().relative_to(ROOT)
    tool = check_modes.last()
    expected = f"{relative}\n{tool}\n".encode("ascii")
    require(raw == expected, "unexpected project check modes or prepared path")
    require(relative.parts in ((".raven", "check", "noko"), (".raven", "bin", "noko"))
            and check_modes.release() == release, "invalid prepared mode")
    return Mode(relative.parts[1], tool)


def record_fingerprints(owner, checked, name):
    for item, digest in checked:
        owner.record(input=name, path=str(item.path), identity=identity(item.info), sha256=digest)


def record_inputs(owner, items, name):
    checked = [(item, item.digest()) for item in items]
    record_fingerprints(owner, checked, name)
    return checked


def recheck_all(checked):
    for item, digest in checked:
        fingerprint(item, digest)


def delivery_inputs(owner, stack):
    archive = HeldFile.open(stack, ROOT / HAKO)
    require(os.pread(archive.fd, 8, 0) == b"!<arch>\n", "missing prepared Hako SQLite archive")
    tls = ROOT / TLS
    directory(tls)
    members = sorted(tls.glob("*.odin"))
    require(members, "missing prepared HTTP TLS package")
    held = [archive, *(HeldFile.open(stack, path) for path in members)]
    checked = record_inputs(owner, held, "delivery-prepared")

    def recheck():
        directory(tls)
        require(sorted(tls.glob("*.odin")) == members, "prepared HTTP TLS membership changed")
        recheck_all(checked)

    stack.callback(recheck)
    return recheck


def delivery(owner, entry, stack, placement, placement_env, scope_env, scratch, binaries,
             python, odin, mode, reserved):
    owner.binding()
    require(sys.platform == "darwin" and os.uname().machine == "arm64",
            "delivery requires native Darwin arm64")
    approval = Approval.open(stack, placement, entry.approval)
    spec = approval.parse()
    stack.callback(approval.verified_bytes)
    require(spec["HEAD40"] == owner.revision, "approval revision differs from checkout HEAD")
    compiler_root = canonical(spec["ODIN_ROOT"])
    require(compiler_root == odin.parent, "approved ODIN_ROOT differs from the captured mise Odin")
    protected_path(compiler_root)
    sdk = canonical(spec["CLT_SDK"])
    directory(sdk)
    protected_path(sdk)
    require(sdk.parent == CLT / "SDKs" and re.fullmatch(r"MacOSX[0-9.]+\.sdk", sdk.name),
            "expected a versioned macOS SDK from Apple Command Line Tools")
    for file in ("SDKSettings.json", "SDKSettings.plist"):
        protected_path(sdk / file)

    driver_path = canonical(spec["DRIVER"])
    protected_path(driver_path)
    original = HeldFile.open(stack, driver_path, executable=True)
    require(original.arm64() and original.info.st_nlink == 1,
            "approved driver must be an unaliased arm64 executable")
    no_extended_acl(original.fd)
    require(not any(os.path.samestat(original.info, item.info) for item, _ in reserved),
            "approved driver aliases a prepared tool or ordinary executable")
    driver_digest = spec["DRIVER_SHA256"]
    fingerprint(original, driver_digest)
    stack.callback(fingerprint, original, driver_digest)
    stack.callback(protected_path, original.path)
    stack.callback(no_extended_acl, original.fd)
    staged_inputs = delivery_inputs(owner, stack)
    frozen_path = binaries / "stage-driver"
    owner.binding()
    original.copy(frozen_path)
    frozen = HeldFile.open(stack, frozen_path, executable=True)
    fingerprint(frozen, driver_digest)
    stack.callback(fingerprint, frozen, driver_digest)

    work = scratch / "delivery"
    work.mkdir()
    command, sibling = binaries / "command", binaries / "sibling"
    produced = []
    # Fixed distinct sources and outputs. These producers run once, in order,
    # and neither output is published to export before its successful capture.
    for output, package in ((command, "odin/cmd/noko-desktop-delivery"),
                            (sibling, "tests/desktop_delivery/command/sibling")):
        owner.command(output.name + "-build", [SANDBOX, "-p", OFFLINE, odin, "build",
                      package, "-o:" + mode, *VET, "-out:" + str(output)], scope_env)
        product = HeldFile.open(stack, output, executable=True)
        require(product.arm64() and product.info.st_nlink == 1
                and product.info.st_uid == os.geteuid() and not product.info.st_mode & 0o022,
                f"invalid private build output: {output.name}")
        produced.extend(record_inputs(owner, [product], "delivery-build"))
        stack.callback(fingerprint, *produced[-1])
    require(owner.revision_at("handoff-head", scope_env) == spec["HEAD40"],
            "checkout HEAD changed before delivery")
    staged_inputs()
    recheck_all([(original, driver_digest), (frozen, driver_digest), *produced, *reserved])
    approval.verified_bytes()
    service = SUITE / "services"
    owner.command("delivery-export", [
        python, "-IB", service / "export.py",
        "--revision", spec["HEAD40"], "--odin-root", compiler_root, "--sdk", sdk,
        "--stage-driver", frozen_path, "--stage-driver-digest", driver_digest,
        "--source-digest", spec["SOURCE_SHA256"], "--toolchain-digest", spec["TOOLCHAIN_SHA256"],
        "--", python, "-IB", service / "delivery.py", work, command, sibling, frozen_path,
    ], placement_env, exporter=True)


def dispatch(owner, entry, output, original, held_tools, search, checked_tools, stack):
    python, odin = [item.path for item in held_tools]
    record_fingerprints(owner, checked_tools, "tool")
    raw = owner.command("placement", [python, "-IB", "scripts/odin_paths.py"], original, capture=True)
    require(raw.endswith(b"\n") and raw.count(b"\n") == 1, "invalid Odin placement output")
    placement = canonical(os.fsdecode(raw[:-1]))
    placement_parent = hold_dir(stack, placement.parent)
    placement_dir = hold_dir(stack, placement, placement_parent)
    placement_dir.protected(private=True)
    scratch = private_leaf(stack, placement_dir, "run.", transient=True)
    binaries = private_leaf(stack, owner.evidence, "bin.", transient=True)
    env = scope_environment(entry, scratch.path, owner.evidence.path, placement, search)
    mode = modes(owner, env, entry.release)
    owner.revision = owner.revision_at("entry-head", env)
    owner.record(revision=owner.revision, scope=entry.scope, release=entry.release)
    pair = hold_pair(stack, output, mode)
    prepared = pair.inputs()
    basic_binding = owner.binding

    def binding():
        recheck(output, owner.evidence, pair)
        placement_parent.recheck()
        placement_dir.protected(private=True)
        scratch.protected(private=True)
        binaries.protected(private=True)
        recheck_all(checked_tools)
        check_aliases(python, odin, search)

    # Recheck while the pair and both private directories are still held.
    stack.callback(setattr, owner, "binding", basic_binding)
    stack.callback(binding)
    owner.binding = binding
    binding()
    record_fingerprints(owner, prepared, "prepared")
    if entry.scope != "rehearsal":
        ordinary = ["--ordinary"] if entry.scope == "services" else []
        owner.command(entry.scope, ["/bin/sh", SUITE / (entry.scope + ".sh"),
                                    *ordinary, pair.cli.path, pair.worker.path], env)
    if entry.approval is not None:
        delivery(owner, entry, stack, placement, original, env, scratch.path, binaries.path,
                 python, odin, mode.tool, [*prepared, *checked_tools])
    elif entry.scope == "services":
        owner.record(delivery="outstanding")
        print("Approved delivery remains outstanding.", flush=True)
    require(owner.revision_at("exit-head", env) == owner.revision, "checkout HEAD changed during scope")
    binding()


OWNER_ERRORS = (Interrupted, subprocess.CalledProcessError, Refusal, OSError, ValueError)


def report_error(owner, error):
    if not isinstance(error, Interrupted):
        print(f"native completion: {error}", file=sys.stderr)
    if owner.receipt is not None and not owner.receipt.closed:
        owner.record(held_only=True, error=str(error) or "interrupted")
    elif owner.status_log is None:
        for query in owner.queries:
            print(f"native completion preflight {query.label} {query.argv!r} exit={query.status!r} "
                  f"stdout={query.stdout!r} stderr={query.stderr!r}", file=sys.stderr)
    if owner.interrupted is not None:
        return 128 + owner.interrupted
    # A failing unwind also invalidates the invocation. Preserve any child
    # status when a subsequent custody check reports additional damage.
    while error is not None:
        if isinstance(error, subprocess.CalledProcessError):
            return error.returncode if error.returncode > 0 else 128 - error.returncode
        error = error.__context__
    return 1


def run(owner, argv, stack, previous):
    status = 1
    named_receipt = False
    try:
        ambient = dict(os.environ)
        entry = Entry.read(argv, ambient)
        require(Path.cwd() == ROOT, "run native completion from checkout root")
        held_tools, search = tools(stack, ambient)
        checked_tools = [(item, item.digest()) for item in held_tools]
        require(os.access(SANDBOX, os.X_OK), "native completion requires Seatbelt")
        original = placement_environment(ambient)
        for signum in SIGNALS:
            previous[signum] = signal.signal(signum, owner.stop)
        output = select_output(stack, owner, ambient)
        recheck_all(checked_tools)
        check_aliases(*(item.path for item in held_tools), search)
        owner.check_signal()
        owner.bind(stack, output, new_evidence(stack, output, entry.scope))
        with ExitStack() as work:
            dispatch(owner, entry, output, original, held_tools, search, checked_tools, work)
        owner.binding()
        recheck_all(checked_tools)
        check_aliases(*(item.path for item in held_tools), search)
        owner.check_signal()
        status = 0
    except OWNER_ERRORS as error:
        status = report_error(owner, error)
    if owner.receipt is not None:
        try:
            owner.binding()
            owner.check_logs()
            named_receipt = True
        except OWNER_ERRORS as error:
            failure = report_error(owner, error)
            status = status or failure
        if owner.interrupted is not None:
            status = 128 + owner.interrupted
        owner.record(held_only=True, exit=status)
        if named_receipt:
            try:
                owner.binding()
                owner.check_logs()
            except OWNER_ERRORS as error:
                failure = report_error(owner, error)
                status = status or failure
                owner.record(held_only=True, exit=status)
                named_receipt = False
    return status, named_receipt


def main(argv):
    owner = Owner()
    mask = os.umask(0o077)
    previous = {}
    try:
        with ExitStack() as stack:
            status, named_receipt = run(owner, argv, stack, previous)
        if owner.interrupted is not None and status != 128 + owner.interrupted:
            status = 128 + owner.interrupted
            named_receipt = False
        if named_receipt:
            print(f"Native completion exit {status}. Complete receipt {owner.status_log}", flush=True)
        return status
    except OWNER_ERRORS as error:
        return report_error(owner, error)
    finally:
        for signum, handler in previous.items():
            signal.signal(signum, handler)
        os.umask(mask)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
