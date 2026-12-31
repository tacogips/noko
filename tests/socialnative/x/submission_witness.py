"""Foreground offline Darwin comparison of the two real submission primitives."""

import argparse
from contextlib import ExitStack
import ctypes
import errno
import json
import mmap
import os
from pathlib import Path
import platform
import secrets
import shutil
import signal
import struct
import subprocess
import sys
from time import monotonic, monotonic_ns

from submission_witness_io import (
    DIRECTORY, FRAME, INSPECT, NOFOLLOW, STAGES, WAIT, Darwin, Image, expect_eof,
    inventory, meta, new_file, pinned_directory, pipe, quiet, read_exact,
    receive_frame, send_frame,
)
from submission_witness_reader import (
    AuditError, Binding, FILE_SIZE, HEADER, diagnostic, prove_pair, read, require,
)

ROLES = (1, 2)
MODES = ((1, False), (1, True), (2, False), (2, True))
REFUSALS = ("symlink", "mode", "nonempty", "hardlink", "fifo", "directory")
VET = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]
HOOK_FLAGS = ["-dynamiclib", "-Wall", "-Wextra", "-Werror"]
PACKAGE = "tests/socialnative/x/lockprobe"


def helper_flags(grammar, audited):
    flags = ["-o:none", *VET]
    if grammar == 2:
        flags.append("-define:X_LOCK_CANDIDATE=true")
    if audited:
        flags.append("-define:NOKO_X_RACE_AUDIT=true")
    return flags


def plans():
    for grammar, audited in MODES:
        for fixture in ("absent", "existing"):
            yield grammar, audited, fixture, "pair", 0
            for actor in ROLES:
                yield grammar, audited, fixture, "forced", actor
        for fixture in REFUSALS:
            yield grammar, audited, fixture, "pair", 0
        if (grammar, audited) == (2, True):
            for actor in ROLES:
                yield grammar, audited, "absent", "reverse", actor
                yield grammar, audited, "existing", "disappear", actor


def make_fixture(stack, directory, target, leaf, kind):
    files = {}
    if kind in ("absent", "directory"):
        return files
    if kind == "symlink":
        files["sentinel"] = new_file(stack, directory, "sentinel", b"protected synthetic sentinel")
        os.symlink("sentinel", leaf, dir_fd=directory)
    elif kind == "fifo":
        # Darwin does not provide mkfifoat. The caller pins this private
        # target before and after creation and inventories through the held FD.
        os.mkfifo(target / leaf, 0o600)
    else:
        fd = new_file(stack, directory, leaf, b"nonempty" if kind == "nonempty" else b"")
        files[leaf] = fd
        if kind == "mode":
            os.fchmod(fd, 0o644)
        if kind == "hardlink":
            os.link(leaf, "second-link", src_dir_fd=directory, dst_dir_fd=directory,
                    follow_symlinks=False)
            files["second-link"] = fd
    return files


class Child:
    def __init__(self, trial, role):
        self.trial, self.role = trial, role
        self.invocation = secrets.token_bytes(32)
        self.keys = {stage: secrets.token_bytes(16) for stage in STAGES}
        self.sent, self.received = bytearray(), bytearray()
        self.process = self.binding = None
        self.command = self.output = self.event = None
        self.result = None

    def launch(self):
        trial = self.trial
        trial.pin()
        trial.image.check()
        gap = 0
        if trial.schedule == "reverse" and self.role == trial.actor:
            gap = 1
        if trial.schedule == "disappear":
            gap = 2
        if gap:
            trial.hook.check()

        child_input, self.command = pipe(trial.pipes)
        self.output, child_output = pipe(trial.pipes)
        fds = (trial.directory, child_input, child_output)
        if trial.audited:
            header = HEADER.pack(b"NXRAUD01", 1, self.role, trial.nonce, self.invocation,
                                 trial.image.digest, *trial.identity, 0, 0, 0, bytes(40))
            self.event = new_file(trial.stack, trial.evidence, f"event-{self.role}.bin",
                                  header + bytes(FILE_SIZE - len(header)))
            trial.evidence_pins[self.event] = meta(os.fstat(self.event))
            fds += (self.event, trial.ticket_fd)
        require(len(set(fds)) == len(fds) and min(fds) >= 3, "aliased inherited capabilities")
        self.binding = Binding(self.role, trial.nonce, self.invocation, trial.image.digest,
                               trial.identity, trial.directory, fds, trial.grammar, trial.leaf,
                               os.geteuid())
        args = [str(trial.image.path), *map(str, fds)]
        if not trial.audited:
            args.extend(("-", "-"))
        args.extend((*map(str, (self.role, gap, *trial.identity)), trial.nonce.hex(),
                     self.invocation.hex(), "".join(key.hex() for key in self.keys.values()),
                     trial.intent.hex()))
        env = {name: str(trial.home) for name in ("HOME", "TMPDIR", "TMP", "TEMP")}
        env.update(X_LOCKPROBE_TARGET=str(trial.target), LC_ALL="C")
        if gap:
            env["DYLD_INSERT_LIBRARIES"] = str(trial.hook.path)
        log = new_file(trial.stack, trial.evidence, f"child-{self.role}.log", b"")
        self.process = subprocess.Popen(
            args, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            cwd=trial.home, env=env, close_fds=True, pass_fds=fds,
        )
        trial.record["launches"][self.role] = {
            "pid": self.process.pid, "argv": args, "env": env, "pass_fds": fds,
            "parent_pipe_ends": (self.command, self.output),
        }
        trial.close_pipe(child_input)
        trial.close_pipe(child_output)
        trial.image.check()
        if gap:
            trial.hook.check()

    def frame(self, stage):
        t = self.trial
        return (b"NXLOCK01", t.nonce, self.invocation, self.keys[stage], self.role,
                STAGES.index(stage), t.grammar - 1, int(t.audited))

    def grant(self, stage):
        if stage == "start":
            quiet(self.output)
        data = FRAME.pack(*self.frame(stage), 0, 0, 0, 0, 0)
        self.trial.mark(self.role, stage, (0, 0, 0, 0))
        self.sent.extend(data)
        send_frame(self.command, data, self.trial.deadline)
        if stage == "finish":
            self.trial.close_pipe(self.command)
            self.command = None

    def observe(self, stage):
        fields = FRAME.unpack(receive_frame(self.output, self.received, self.trial.deadline))
        require(fields[:8] == self.frame(stage) and fields[10] == 0,
                "invalid child frame binding")
        values = (*fields[8:10], *fields[11:])
        self.trial.mark(self.role, stage, values)
        quiet_checks = ("ready", "gap", "outcome")
        if stage in quiet_checks:
            quiet(self.output)
        if stage == "outcome":
            self.result = values
            fd, error, device, inode = values
            require(error == 0 and ((fd == -1 and (device, inode) == (0, 0)) or
                    (fd >= 3 and fd not in self.binding.capabilities and inode > 0)),
                    "invalid primitive outcome")
        elif stage in ("ready", "cleanup"):
            require(values == (0, 0, 0, 0), f"{stage} failure")
        return values

    def reap(self):
        if self.process is None:
            return
        left = max(0, self.trial.deadline - monotonic())
        code = self.process.wait(timeout=min(WAIT, left))
        self.trial.record["exits"][self.role] = code
        require(code == 0, f"role {self.role} exited {code}")


class Trial:
    def __init__(self, root, images, hook, darwin, plan):
        self.grammar, self.audited, self.fixture, self.schedule, self.actor = plan
        self.image = images[self.grammar, self.audited]
        self.hook, self.darwin = hook, darwin
        self.root = root
        self.nonce, self.intent = secrets.token_bytes(32), secrets.token_bytes(16)
        self.leaf = f"social-v1-{self.intent.hex()}-7"
        self.protocol, self.calls, self.evidence_pins = {}, {}, {}
        self.fixture_files = {}
        self.pipes = set()
        self.counter = self.inspector = self.directory = None
        self.children = {role: Child(self, role) for role in ROLES}
        self.record = {"plan": plan, "leaf": self.leaf, "digest": self.image.digest.hex(),
                       "launches": {}, "exits": {}, "errors": [], "ledgers": {}, "diagnostics": {},
                       "parent_calls": self.calls}

    def ticket(self):
        if self.counter is None:
            return None
        word = ctypes.c_int64.from_buffer(self.counter)
        return self.darwin.increment(ctypes.byref(word))

    def call(self, name, operands, function, *, native=False):
        entry = self.calls[name] = {"args": operands, "begin": self.ticket()}
        try:
            result = function()
            error = ctypes.get_errno() if native and result == -1 else 0
        except OSError as exc:
            result, error = -1, exc.errno
        entry.update(result=0 if result is None else result, errno=error, end=self.ticket())
        return entry["result"], error

    def mark(self, role, stage, values):
        require((role, stage) not in self.protocol, "duplicate protocol stage")
        self.protocol[role, stage] = {"role": role, "stage": stage, "values": values,
                                      "ticket": self.ticket(), "ns": monotonic_ns()}

    def close_pipe(self, fd):
        self.pipes.remove(fd)
        os.close(fd)

    def pin(self):
        held = os.fstat(self.directory)
        with ExitStack() as stack:
            opened = os.open("target", DIRECTORY, dir_fd=self.fixture_root)
            stack.callback(os.close, opened)
            require(meta(held) == meta(os.fstat(opened)) == meta(self.target.lstat()) and
                    meta(held)[:2] == self.identity and held.st_uid == os.geteuid() and
                    held.st_mode == (0o40755 if self.fixture == "directory" else 0o40700) and
                    self.darwin.no_acl(self.directory) and self.darwin.no_acl(opened),
                    "target directory lost custody")
        return meta(held)

    def setup(self):
        self.root.mkdir(mode=0o700)
        self.evidence = pinned_directory(self.stack, self.root)
        disposable = self.root / "disposable"
        disposable.mkdir(mode=0o700)
        self.disposable = disposable
        self.fixture_root = pinned_directory(self.stack, disposable)
        self.home, self.target = disposable / "home", disposable / "target"
        self.home.mkdir(mode=0o700)
        self.target.mkdir(mode=0o755 if self.fixture == "directory" else 0o700)
        if self.fixture == "directory":
            self.target.chmod(0o755)
        self.directory = os.open("target", DIRECTORY, dir_fd=self.fixture_root)
        self.stack.callback(os.close, self.directory)
        self.identity = meta(os.fstat(self.directory))[:2]
        self.pin()
        self.fixture_files = make_fixture(self.stack, self.directory, self.target,
                                          self.leaf, self.fixture)
        self.record["directory"] = self.pin()
        self.record["initial"] = self.snapshot()
        if self.audited:
            self.ticket_fd = new_file(self.stack, self.evidence, "ticket.bin", bytes(8))
            self.evidence_pins[self.ticket_fd] = meta(os.fstat(self.ticket_fd))
            self.counter = mmap.mmap(self.ticket_fd, 8, access=mmap.ACCESS_WRITE)
            self.stack.callback(self.counter.close)

    def run_pair(self):
        self.deadline = monotonic() + 20
        for child in self.children.values():
            child.launch()
        for child in self.children.values():
            child.observe("ready")
        self.pin()
        require(self.snapshot() == self.record["initial"], "fixture changed before start")
        if self.schedule == "pair":
            for child in self.children.values():
                child.grant("start")
        else:
            actor, peer = self.children[self.actor], self.children[3 - self.actor]
            actor.grant("start")
            if self.schedule == "forced":
                actor.observe("outcome")
                if actor.result[0] < 3:
                    self.error("forced holder", "designated holder refused before peer entry")
                peer.grant("start")
            elif self.schedule == "reverse":
                fd, error, device, inode = actor.observe("gap")
                require(fd >= 3 and (error, device, inode) == (0, 0, 0), "creator checkpoint")
                self.pin()
                self.record["checkpoint"] = self.snapshot()
                self.safe_file(self.record["checkpoint"])
                peer.grant("start")
                peer.observe("outcome")
                require(peer.result[0] >= 3, "lookup child failed to hold")
                actor.grant("resume")
            else:
                require(actor.observe("gap") == (-1, 17, 0, 0), "actor missing real EEXIST")
                peer.grant("start")
                require(peer.observe("gap") == (-1, 17, 0, 0), "peer missing real EEXIST")
                self.remove_unheld()
                for child in (actor, peer):
                    child.grant("resume")
        for child in self.children.values():
            if child.result is None:
                child.observe("outcome")
        self.pin()
        self.record["held_inventory"] = self.snapshot()
        # Preserve a valid release exchange even when the behavioral comparison fails.
        try:
            self.inspect_held()
        except (AuditError, OSError) as error:
            self.error("held inspection", error)
        for child in self.children.values():
            child.grant("finish")
        for child in self.children.values():
            child.observe("cleanup")
            expect_eof(child.output, child.received, self.deadline)
        for child in self.children.values():
            child.reap()
        if self.inspector is not None:
            self.flock("reacquire", (0, 0))
            self.inspect_inode("reacquire-stat", self.safe_file(self.record["held_inventory"]))
            self.close_inspector()

    def remove_unheld(self):
        self.pin()
        self.record["checkpoint"] = self.snapshot()
        require(self.record["checkpoint"] == self.record["initial"], "disappearance fixture changed")
        self.open_inspector(self.safe_file(self.record["checkpoint"]))
        self.flock("unheld", (0, 0))
        self.close_inspector()
        require(self.call("unlink", (self.directory, self.leaf),
                          lambda: os.unlink(self.leaf, dir_fd=self.directory)) == (0, 0),
                "real disappearance unlink failed")

    def safe_file(self, snapshot):
        require(set(snapshot) == {self.leaf}, "unexpected safe lock inventory")
        entry = snapshot[self.leaf]
        require(entry["stat"][2:] == (0o100600, os.geteuid(), 1, 0) and entry["bytes"] == "",
                "inspected inode is not safe and empty")
        return entry["stat"]

    def open_inspector(self, expected):
        fd, error = self.call("inspect-open", (self.directory, self.leaf, INSPECT),
                              lambda: os.open(self.leaf, INSPECT, dir_fd=self.directory))
        require(fd >= 3 and error == 0, "parent no-create open failed")
        self.inspector = fd
        self.inspect_inode("inspect-stat", expected)
        require(self.darwin.no_acl(fd), "parent found extended lock ACL")

    def inspect_inode(self, name, expected):
        info, error = self.call(name, (self.inspector,), lambda: meta(os.fstat(self.inspector)))
        require(error == 0 and info == expected, "independent descriptor inode mismatch")

    def flock(self, name, expected):
        fd = self.inspector
        require(self.call(name, (fd, 6), lambda: self.darwin.flock(fd, 6), native=True) == expected,
                f"parent {name} flock mismatch")

    def close_inspector(self):
        fd, self.inspector = self.inspector, None
        require(self.call("inspect-close", (fd,), lambda: os.close(fd)) == (0, 0),
                "independent descriptor close failed")

    def inspect_held(self):
        holders = [c for c in self.children.values() if c.result[0] >= 0]
        current = self.record["held_inventory"]
        if self.fixture in REFUSALS or self.schedule == "disappear":
            expected = {} if self.schedule == "disappear" else self.record["initial"]
            require(not holders and current == expected, "refusal changed fixture or granted a lock")
            return
        require(len(holders) == 1, "expected exactly one holder and one refusal")
        expected = self.safe_file(current)
        require(holders[0].result[2:] == expected[:2], "child holder pin mismatch")
        if self.schedule == "forced":
            require(holders[0].role == self.actor, "wrong forced holder")
        if self.schedule == "reverse":
            require(holders[0].role != self.actor and self.record["checkpoint"] == current,
                    "reversed creator and holder mismatch")
        if self.fixture == "existing":
            require(current == self.record["initial"], "preexisting safe inode changed")
        self.open_inspector(expected)
        self.flock("conflict", (-1, errno.EWOULDBLOCK))
        self.inspect_inode("conflict-stat", expected)

    def error(self, phase, error):
        self.record["errors"].append({"phase": phase, "detail": str(error)})

    def cleanup_children(self):
        # EOF unblocks children at any grant. Kill only processes still owned and live
        # after a bounded grace period, then reap before reading either ledger.
        for child in self.children.values():
            if child.command in self.pipes:
                try:
                    self.close_pipe(child.command)
                except OSError as error:
                    self.error("command close", error)
        grace = monotonic() + 0.5
        for child in self.children.values():
            proc = child.process
            if proc is None:
                continue
            try:
                proc.wait(timeout=max(0, grace - monotonic()))
            except subprocess.TimeoutExpired as error:
                self.error("child forced teardown", error)
                try:
                    proc.kill()
                except ProcessLookupError:
                    pass
                proc.wait()
            self.record["exits"][child.role] = proc.returncode
            if proc.returncode:
                self.error("child exit", f"role {child.role}: {proc.returncode}")
            if child.output in self.pipes:
                try:
                    # Seven-frame protocol, with one extra byte to detect overflow.
                    limit = (len(STAGES) + 1) * FRAME.size + 1
                    while len(child.received) < limit:
                        trailing = os.read(child.output, limit - len(child.received))
                        if not trailing:
                            break
                        child.received.extend(trailing)
                    require(len(child.received) < limit, "child output overflow")
                except (OSError, AuditError) as error:
                    self.error("child output drain", error)
        for fd in sorted(self.pipes):
            try:
                self.close_pipe(fd)
            except OSError as error:
                self.error("pipe close", error)
        if self.inspector is not None:
            try:
                self.close_inspector()
            except (OSError, AuditError) as error:
                self.error("parent release", error)

    def collect(self):
        self.record["protocol"] = list(self.protocol.values())
        self.image.check()
        if self.schedule in ("reverse", "disappear"):
            self.hook.check()
        directory_info = self.pin()
        observed_directories = (self.record["directory"], directory_info)
        final = self.record["final"] = self.snapshot()
        if "held_inventory" in self.record and final != self.record["held_inventory"]:
            self.error("final inventory", "inventory changed after the children reported outcomes")
        if not self.audited:
            self.record["observation"] = "ordinary descriptor outcomes only"
            return
        for fd, pin in self.evidence_pins.items():
            require(meta(os.fstat(fd)) == pin, "evidence file custody changed")
        total, = struct.unpack("<Q", read_exact(self.ticket_fd, 8))
        self.record["ticket_total"] = total
        ledgers = {}
        expected_file = final.get(self.leaf, {}).get("stat")
        for role, child in self.children.items():
            if child.event is None:
                self.error("primitive ledger", f"missing role {role} area")
                continue
            raw = read_exact(child.event, FILE_SIZE)
            self.record["diagnostics"][role] = diagnostic(raw, child.binding)
            try:
                require(child.result is not None, "missing primitive outcome")
                evidence = read(raw, child.binding, observed_directories, expected_file, child.result)
                self.record["ledgers"][role] = evidence.record()
                ledgers[role] = evidence
            except AuditError as error:
                self.error(f"role {role} ledger", error)
        if set(ledgers) == set(ROLES) and not self.record["errors"]:
            prove_pair(ledgers, self.protocol, self.calls, total,
                       self.fixture, self.schedule, self.actor)
            self.record["observation"] = "sealed audited primitive pair"

    def snapshot(self):
        return inventory(self.directory, self.fixture_files)

    def execute(self):
        before = len(os.listdir("/dev/fd"))
        with ExitStack() as stack:
            self.stack = stack
            try:
                self.setup()
                self.run_pair()
            except (AuditError, OSError, subprocess.SubprocessError) as error:
                self.error("trial", error)
            finally:
                self.cleanup_children()
                if "directory" in self.record:
                    try:
                        self.collect()
                    except (AuditError, OSError) as error:
                        self.error("evidence collection", error)
                for child in self.children.values():
                    if child.process is not None:
                        try:
                            (self.root / f"pipe-{child.role}-sent.bin").write_bytes(child.sent)
                            (self.root / f"pipe-{child.role}-received.bin").write_bytes(child.received)
                        except OSError as error:
                            self.error("transcript write", error)
                try:
                    stack.close()
                except OSError as error:
                    self.error("descriptor or mapping close", error)
        if hasattr(self, "disposable"):
            try:
                shutil.rmtree(self.disposable)
            except OSError as error:
                self.error("disposable fixture cleanup", error)
        after = len(os.listdir("/dev/fd"))
        self.record["parent_fd_counts"] = (before, after)
        if before != after:
            self.error("descriptor leak", "parent live descriptor count changed")
        self.record["passed"] = not self.record["errors"]
        return self.record


def load_builds(stack, manifest, root, root_fd):
    require(manifest["package"] == PACKAGE and manifest["revision"] and manifest["odin"] and
            manifest["clang"], "incomplete coordinator build record")
    builds = {}
    records = manifest["helpers"]
    require(len(records) == len(MODES), "expected four independently pinned helper builds")
    for record in records:
        grammar, audited = record["grammar"], record["audited"]
        require(type(grammar) is int and type(audited) is bool and
                (grammar, audited) in MODES and (grammar, audited) not in builds and
                record["class"] == "primitive" and record["flags"] == helper_flags(grammar, audited),
                "unexpected primitive build binding")
        image = Image(stack, root, root_fd, record)
        require(image.pin[2] & 0o100, "helper image is not executable")
        builds[grammar, audited] = image
    hook_record = manifest["hook"]
    require(hook_record["class"] == "primitive-open-boundary" and
            hook_record["source"] == PACKAGE + "/open_boundary.c" and
            hook_record["flags"] == HOOK_FLAGS, "unexpected hook build binding")
    hook = Image(stack, root, root_fd, hook_record)
    require(len({image.digest for image in (*builds.values(), hook)}) == len(MODES) + 1 and
            len({image.pin[:2] for image in (*builds.values(), hook)}) == len(MODES) + 1,
            "ambiguous primitive image bindings")
    return builds, hook


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    require(sys.platform == "darwin" and sys.byteorder == "little", "requires native little-endian Darwin")
    darwin = Darwin()
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    os.umask(0o077)
    manifest_path = args.manifest.absolute()
    output = args.output.absolute()
    private = manifest_path.parent
    require(output.parent == private and output.name not in (".", ".."),
            "output must be a fresh child of the private build directory")
    trial_plan = tuple(plans())
    with ExitStack() as stack:
        root_fd = pinned_directory(stack, private)
        info = os.fstat(root_fd)
        require(info.st_mode == 0o40700 and info.st_uid == os.geteuid() and darwin.no_acl(root_fd),
                "unsafe build/evidence directory")
        manifest_fd = os.open(manifest_path.name, os.O_RDONLY | NOFOLLOW, dir_fd=root_fd)
        stack.callback(os.close, manifest_fd)
        info = os.fstat(manifest_fd)
        require(meta(info)[2:5] == (0o100600, os.geteuid(), 1) and 0 < info.st_size <= 65536,
                "unsafe build manifest")
        manifest = json.loads(read_exact(manifest_fd, info.st_size))
        builds, hook = load_builds(stack, manifest, private, root_fd)
        os.mkdir(output.name, 0o700, dir_fd=root_fd)
        evidence = {"platform": platform.platform(), "machine": platform.machine(),
                    "python": sys.version, "build_record": manifest, "plan": trial_plan,
                    "trials": []}
        (output / "plan.json").write_text(json.dumps(evidence, indent=2) + "\n")
        for index, plan in enumerate(trial_plan, 1):
            trial = Trial(output / f"trial-{index:03}", builds, hook, darwin, plan)
            record = trial.execute()
            (trial.root / "trial.json").write_text(json.dumps(record, indent=2) + "\n")
            evidence["trials"].append(record)
            print(f"trial {index:03} {plan} {'pass' if record['passed'] else 'fail'}", flush=True)
        all_passed = all(record["passed"] for record in evidence["trials"])
        evidence["terminal_exit"] = 0 if all_passed else 1
        (output / "result.json").write_text(json.dumps(evidence, indent=2) + "\n")
    return evidence["terminal_exit"]


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (AuditError, OSError, ValueError, KeyError, TypeError) as error:
        print(f"lockprobe: {error}", file=sys.stderr)
        sys.exit(1)
