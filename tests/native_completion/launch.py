"""Foreground owner of one literal native completion task."""

from contextlib import ExitStack
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile

SUITE = Path("tests/native_completion")
# Isolated Python omits the script's directory. Use only our checkout helper.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from launch_custody import (
    Approval, HeldFile, Refusal, canonical, directory, directory_identity, identity,
    no_extended_acl, pin, protected_path, require,
)

ROOT = Path(__file__).resolve().parents[2]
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


class Owner:
    def __init__(self, evidence):
        self.evidence = evidence
        self.status_log = evidence / "receipt.jsonl"
        self.revision = None
        self.interrupted = None

    def stop(self, signum, _frame):
        if self.interrupted is None:
            self.interrupted = signum

    def check_signal(self):
        if self.interrupted is not None:
            raise Interrupted

    def record(self, **event):
        with self.status_log.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(event) + "\n")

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

    def command(self, label, argv, env, *, capture=False, exporter=False):
        self.check_signal()
        argv = [os.fspath(arg) for arg in argv]
        path = self.evidence / (label + ".log")
        result = None
        with path.open("xb") as stream:
            self.record(command=label, argv=argv, revision=self.revision, log=str(path))
            try:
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
                self.record(command=label, exit=result, log=str(path))
        self.check_signal()
        if result:
            raise subprocess.CalledProcessError(result, argv)
        if capture:
            return path.read_bytes()

    def revision_at(self, label, env):
        raw = self.command(label, [SANDBOX, "-p", OFFLINE, "/usr/bin/git",
                                  "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                                  "rev-parse", "--verify", "HEAD"],
                           {**env, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                            "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
                            "GIT_TERMINAL_PROMPT": "0"}, capture=True)
        require(re.fullmatch(rb"[0-9a-f]{40}\n", raw), "expected a complete checkout revision")
        return pin(raw[:-1].decode(), 40)


def modes(owner, env, release):
    mode_env = {"PATH": SYSTEM, "LC_ALL": "C"}
    if release:
        mode_env[MODE] = env[MODE]
    raw = owner.command("check-modes", ["/bin/sh", "-eu", "-c",
                        '. scripts/check-modes.sh; printf "%s\\n" "$check_noko" "$check_tool"'],
                        mode_env, capture=True)
    expected = b".raven/bin/noko\nspeed\n" if release else b".raven/check/noko\nnone\n"
    require(raw == expected, "unexpected project check modes or prepared path")
    return raw.decode("ascii").splitlines()


def hold_pair(stack, relative):
    cli = ROOT / relative
    prepared_dir = directory_identity(directory(cli.parent))

    def recheck_directory():
        require(directory_identity(directory(cli.parent)) == prepared_dir,
                "prepared pair directory changed")

    stack.callback(recheck_directory)
    pair = [HeldFile.open(stack, cli.with_name(name), executable=True)
            for name in ("noko", "noko-storage")]
    require(all(item.info.st_nlink == 1 for item in pair)
            and not os.path.samestat(pair[0].info, pair[1].info),
            "prepared pair must be distinct files without aliases")
    return pair


def record_inputs(owner, items, name):
    checked = [(item, item.digest()) for item in items]
    for item, digest in checked:
        owner.record(input=name, path=str(item.path), identity=identity(item.info), sha256=digest)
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


def private_temporary(stack, root, prefix):
    path = Path(tempfile.mkdtemp(prefix=prefix, dir=root))
    info = path.lstat()

    def cleanup():
        require(os.path.samestat(path.lstat(), info), f"owned scratch directory was replaced: {path}")
        shutil.rmtree(path)

    stack.callback(cleanup)
    directory(path, private=True)
    return path


def dispatch(owner, entry, ambient, stack):
    held_tools, search = tools(stack, ambient)
    python, odin = [item.path for item in held_tools]
    checked_tools = record_inputs(owner, held_tools, "tool")
    stack.callback(recheck_all, checked_tools)
    require(os.access(SANDBOX, os.X_OK), "native completion requires Seatbelt")
    original = placement_environment(ambient)
    raw = owner.command("placement", [python, "-IB", "scripts/odin_paths.py"], original, capture=True)
    require(raw.endswith(b"\n") and raw.count(b"\n") == 1, "invalid Odin placement output")
    placement = canonical(os.fsdecode(raw[:-1]))
    directory(placement, private=True)
    scratch = private_temporary(stack, placement, "run.")
    binaries = private_temporary(stack, owner.evidence, "bin.")
    env = scope_environment(entry, scratch, owner.evidence, placement, search)
    relative, tool_mode = modes(owner, env, entry.release)
    owner.revision = owner.revision_at("entry-head", env)
    owner.record(revision=owner.revision, scope=entry.scope, release=entry.release)
    pair = hold_pair(stack, relative)
    prepared = record_inputs(owner, pair, "prepared")
    stack.callback(recheck_all, prepared)
    if entry.scope != "rehearsal":
        check_aliases(python, odin, env["PATH"])
        ordinary = ["--ordinary"] if entry.scope == "services" else []
        owner.command(entry.scope, ["/bin/sh", SUITE / (entry.scope + ".sh"),
                                    *ordinary, *(item.path for item in pair)], env)
    if entry.approval is not None:
        recheck_all([*prepared, *checked_tools])
        delivery(owner, entry, stack, placement, original, env, scratch, binaries,
                 python, odin, tool_mode, [*prepared, *checked_tools])
    elif entry.scope == "services":
        owner.record(delivery="outstanding")
        print("Approved delivery remains outstanding.", flush=True)
    require(owner.revision_at("exit-head", env) == owner.revision, "checkout HEAD changed during scope")
    check_aliases(python, odin, env["PATH"])


def main(argv):
    owner = None
    status = 1
    mask = os.umask(0o077)
    previous = {}
    try:
        entry = Entry.read(argv, os.environ)
        require(Path.cwd() == ROOT, "run native completion from checkout root")
        output = ROOT / ".raven"
        output.mkdir(exist_ok=True)
        directory(output)
        owner = Owner(Path(tempfile.mkdtemp(prefix=f"completion-{entry.scope}.", dir=output)))
        for signum in SIGNALS:
            previous[signum] = signal.signal(signum, owner.stop)
        with ExitStack() as stack:
            dispatch(owner, entry, os.environ, stack)
        owner.check_signal()
        status = 0
    except Interrupted:
        status = 128 + owner.interrupted
    except subprocess.CalledProcessError as error:
        status = error.returncode if error.returncode > 0 else 128 - error.returncode
        print(f"native completion child exited {status}", file=sys.stderr)
    except (Refusal, OSError, ValueError) as error:
        if owner:
            owner.record(error=str(error))
        print(f"native completion: {error}", file=sys.stderr)
    finally:
        if owner:
            if owner.interrupted is not None and status == 0:
                status = 128 + owner.interrupted
            owner.record(exit=status)
            print(f"Native completion exit {status}. Complete receipt {owner.status_log}", flush=True)
        for signum, handler in previous.items():
            signal.signal(signum, handler)
        os.umask(mask)
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
