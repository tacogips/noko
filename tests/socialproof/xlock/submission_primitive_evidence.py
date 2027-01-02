"""Retain the approved parent's output and revalidate its primitive evidence."""

from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import struct
import sys
from time import monotonic_ns

# The witness publishes scripts, rather than a package. Import only from this
# checkout, independently of the evidence directory.
NATIVE = Path(__file__).resolve().parents[2] / "socialnative" / "x"
sys.path.insert(0, str(NATIVE))
from submission_witness import Child, Trial  # noqa: E402
from submission_witness_io import (  # noqa: E402
    FRAME, INSPECT, NOFOLLOW, STAGES, meta, new_file, pinned_directory, read_exact,
)
from submission_witness_reader import (  # noqa: E402
    Binding, FILE_SIZE, diagnostic, prove_pair, read,
)

from submission_itf import sha256
from submission_itf_types import integer, members, read_json, require


ROLE_KEYS = ("1", "2")
PAIR = ("ready", "start", "outcome", "finish", "cleanup")
PAYLOADS = {"binding.json": 16384, "trial.json": 131072, "timeline.json": 32768,
            "ticket.bin": 8}
for role in ROLE_KEYS:
    PAYLOADS.update({f"event-{role}.bin": FILE_SIZE, f"child-{role}.log": 4096,
                     f"pipe-{role}-sent.bin": FRAME.size * 3,
                     f"pipe-{role}-received.bin": FRAME.size * 4})


def encode(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)
            + "\n").encode("ascii")


def hex_bytes(value, size):
    require(type(value) is str and re.fullmatch(rf"[0-9a-f]{{{size * 2}}}", value),
            "primitive commitment format")
    data = bytes.fromhex(value)
    require(any(data), "zero primitive commitment")
    return data


def private_directory(stack, path, darwin=None):
    fd = pinned_directory(stack, path)
    info = os.fstat(fd)
    require(info.st_mode == 0o40700 and info.st_uid == os.geteuid()
            and (darwin is None or darwin.no_acl(fd)), "primitive private directory custody")
    return fd


def private_read(directory, name, limit):
    fd = os.open(name, os.O_RDONLY | os.O_NONBLOCK | NOFOLLOW, dir_fd=directory)
    try:
        before = os.fstat(fd)
        require(meta(before)[2:5] == (0o100600, os.geteuid(), 1)
                and 0 <= before.st_size <= limit, "primitive private file custody or extent")
        data = read_exact(fd, before.st_size)
        after = os.fstat(fd)
        entry = os.stat(name, dir_fd=directory, follow_symlinks=False)
        def identity(info):
            return meta(info), info.st_mtime_ns, info.st_ctime_ns
        require(identity(before) == identity(after) == identity(entry),
                "primitive evidence replaced during read")
        return data
    finally:
        os.close(fd)


def seal_file(directory, name, value):
    data = encode(value)
    with ExitStack() as stack:
        fd = new_file(stack, directory, name, data)
        os.fsync(fd)
        os.fsync(directory)
    return sha256(data)


class CapturedChild(Child):
    def launch(self):
        super().launch()
        self.trial.note("launch", self.role, self.process.pid)

    def reap(self):
        super().reap()
        self.trial.note("reap", self.role, self.process.pid, self.process.returncode)


class Capture(Trial):
    """Add parent attestations around the unchanged Trial execution."""

    def __init__(self, root, images, hook, darwin, trial, plan_digest, roles):
        super().__init__(root, images, hook, darwin, trial)
        self.children = {role: CapturedChild(self, role) for role in (1, 2)}
        self.plan_digest = plan_digest
        self.roles = roles
        self.timeline = []
        self.evidence_pin = None

    def note(self, kind, *values):
        self.timeline.append([kind, monotonic_ns(), *values])

    def setup(self):
        self.note("preflight")
        try:
            super().setup()
        finally:
            if hasattr(self, "evidence"):
                info = os.fstat(self.evidence)
                self.evidence_pin = (info.st_dev, info.st_ino)
        binding = {"plan": self.plan_digest, "nonce": self.nonce.hex(),
                   "intent": self.intent.hex(), "directory": self.record["directory"],
                   "directoryFd": self.directory, "ticketFd": self.ticket_fd,
                   "invocations": [
                       {"role": role, "actor": self.roles[role - 1], "generation": 1,
                        "id": child.invocation.hex(),
                        "keys": [child.keys[stage].hex() for stage in STAGES]}
                       for role, child in self.children.items()]}
        digest = seal_file(self.evidence, "binding.json", binding)
        self.note("bound", digest)
        print(f"binding_sha256={digest}", flush=True)

    def mark(self, role, stage, values):
        super().mark(role, stage, values)
        self.note("frame", role, stage)

    def call(self, name, operands, function, *, native=False):
        self.note("call-begin", name)
        result = super().call(name, operands, function, native=native)
        self.note("call-end", name)
        return result

    def collect(self):
        self.note("collection-pin", list(self.pin()))
        super().collect()

    def snapshot(self):
        result = super().snapshot()
        self.note("inventory", sha256(encode(result)))
        return result


def retain(directory, capture, record):
    seal_file(directory, "trial.json", record)
    seal_file(directory, "timeline.json", capture.timeline)
    # Failed trials keep all available artifacts. The verifier requires the
    # exact complete set before inspecting them.
    files = {}
    for name in os.listdir(directory):
        require(name in PAYLOADS, "unexpected primitive capture entry")
        data = private_read(directory, name, PAYLOADS[name])
        files[name] = sha256(data)
    return seal_file(directory, "evidence.json", {"plan": capture.plan_digest, "files": files})


def retained(directory, plan_digest, binding_digest, seal_digest):
    seal = private_read(directory, "evidence.json", 8192)
    hex_bytes(seal_digest, 32)
    hex_bytes(binding_digest, 32)
    require(sha256(seal) == seal_digest, "primitive retained seal digest")
    index = members(read_json(seal), "plan files", "primitive evidence index")
    files = index["files"]
    require(index["plan"] == plan_digest and type(files) is dict
            and set(files) == set(PAYLOADS)
            and set(os.listdir(directory)) == {*files, "evidence.json"}
            and files["binding.json"] == binding_digest, "primitive retained inventory or binding")
    blobs = {}
    for name, digest in files.items():
        blob = private_read(directory, name, PAYLOADS[name])
        require(sha256(blob) == digest, "primitive retained file digest")
        blobs[name] = blob
    return blobs


def gap_kind(trial, role):
    schedule, actor = trial[3:]
    if schedule == "reverse" and role == actor:
        return 1
    return 2 if schedule == "disappear" else 0


def frames(blobs, trial, role, entry, nonce, invocation, keys):
    special = gap_kind(trial, role)
    sequences = (("sent", ("start", "resume", "finish") if special else ("start", "finish")),
                 ("received", ("ready", "gap", "outcome", "cleanup") if special else
                  ("ready", "outcome", "cleanup")))
    for channel, stages in sequences:
        data = blobs[f"pipe-{role}-{channel}.bin"]
        require(len(data) == len(stages) * FRAME.size, "primitive transcript extent")
        for stage, fields in zip(stages, FRAME.iter_unpack(data)):
            require(fields[:8] == (b"NXLOCK01", nonce, invocation, keys[STAGES.index(stage)],
                                   role, STAGES.index(stage), 1, 1) and fields[10] == 0,
                    "primitive transcript binding")
            values = (*fields[8:10], *fields[11:])
            require(list(values) == entry[role, stage]["values"], "primitive frame differs from parent")
            if stage not in ("outcome", "gap"):
                require(values == (0, 0, 0, 0), "primitive frame nonzero reserved values")


def stat_tuple(value):
    require(type(value) is list and len(value) == 6, "primitive metadata shape")
    bounds = (2**32 - 1, 2**64 - 1, 0o177777, 2**32 - 1, 2**32 - 1, 2**63 - 1)
    return tuple(integer(item, int(i == 1), bound, "primitive metadata scalar")
                 for i, (item, bound) in enumerate(zip(value, bounds)))


def inventories(record, trial, leaf, uid):
    fixture, schedule = trial[2:4]
    initial, held, final = (record[k] for k in ("initial", "held_inventory", "final"))
    require(held == final, "primitive teardown inventory changed")

    def regular(entry, mode, length, payload):
        members(entry, "stat bytes", "primitive regular inventory")
        info = stat_tuple(entry["stat"])
        require(info[2:] == (mode, uid, 1, length) and entry["bytes"] == payload,
                "primitive regular inventory metadata")
        return info

    if schedule == "reverse":
        require(initial == {} and held == record["checkpoint"] and set(held) == {leaf},
                "primitive creation inventory")
        return regular(held[leaf], 0o100600, 0, "")
    if schedule == "disappear":
        require(initial == record["checkpoint"] and set(initial) == {leaf} and final == {},
                "primitive disappearance inventory")
        return regular(initial[leaf], 0o100600, 0, "")
    require(final == initial, "primitive refusal inventory changed")
    if fixture == "symlink":
        require(set(initial) == {leaf, "sentinel"}, "primitive symlink inventory")
        entry = members(initial[leaf], "stat target", "primitive symlink entry")
        info = stat_tuple(entry["stat"])
        require(info[2] & 0o170000 == 0o120000 and info[3:] == (uid, 1, len("sentinel"))
                and entry["target"] == "sentinel", "primitive symlink metadata")
        sentinel = b"protected synthetic sentinel"
        regular(initial["sentinel"], 0o100600, len(sentinel), sentinel.hex())
        return None
    require(fixture == "mode" and set(initial) == {leaf}, "primitive unsafe inventory")
    return regular(initial[leaf], 0o100644, 0, "")


def parent_calls(record, trial, directory_fd, leaf, file_pin):
    calls = record["parent_calls"]
    schedule = trial[3]
    basic = {"inspect-open", "inspect-stat", "inspect-close"}
    extra = {"conflict", "conflict-stat", "reacquire", "reacquire-stat"} if schedule == "reverse" else {
        "unheld", "unlink"}
    require(type(calls) is dict and set(calls) == (basic | extra if schedule != "pair" else set()),
            "primitive parent syscall set")
    if not calls:
        return calls
    fd = integer(calls["inspect-open"]["result"], 3, 2**31 - 1, "primitive inspector descriptor")
    require(fd != directory_fd, "primitive inspector capability alias")
    expected = {
        "inspect-open": ((directory_fd, leaf, INSPECT), fd, 0),
        "inspect-stat": ((fd,), file_pin, 0), "inspect-close": ((fd,), 0, 0),
        "unheld": ((fd, 6), 0, 0), "unlink": ((directory_fd, leaf), 0, 0),
        "conflict": ((fd, 6), -1, 35), "conflict-stat": ((fd,), file_pin, 0),
        "reacquire": ((fd, 6), 0, 0), "reacquire-stat": ((fd,), file_pin, 0),
    }
    for name, call in calls.items():
        members(call, "args result errno begin end", "primitive parent syscall members")
        args, result, error = expected[name]
        require(encode([call["args"], call["result"], call["errno"]])
                == encode([args, result, error]), "primitive parent syscall operands or result")
        begin = integer(call["begin"], 1, record["ticket_total"], "primitive parent begin ticket")
        integer(call["end"], begin + 1, record["ticket_total"], "primitive parent end ticket")
        call["args"] = args
    return calls


def collection_pin(before, after, schedule):
    # The Darwin directory's link count changes by the audited entry delta.
    # inventories() has already validated the exact before and after names.
    # A creator adds one, disappear unlinks one, both refusals retain all.
    initial, final = stat_tuple(before), stat_tuple(after)
    delta = 1 if schedule == "reverse" else -1 if schedule == "disappear" else 0
    require(initial[:4] == final[:4] and initial[4] > 0 and final[4] > 0
            and final[4] == initial[4] + delta, "primitive directory changed custody")
    return final


def timeline_order(trial, record, protocol, calls, binding_digest, timeline):
    schedule, actor = trial[3:]
    def frame(role, stage):
        return ["frame", role, stage]
    def inventory(key):
        return ["inventory", sha256(encode(record[key]))]
    def call(name):
        return [["call-begin", name], ["call-end", name]]
    def process(kind, role):
        pid = record["launches"][str(role)]["pid"]
        return [kind, role, pid, 0] if kind == "reap" else [kind, role, pid]

    expected = [["preflight"], inventory("initial"), ["bound", binding_digest],
                process("launch", 1), process("launch", 2),
                frame(1, "ready"), frame(2, "ready"), inventory("initial")]
    if schedule == "pair":
        expected += [frame(1, "start"), frame(2, "start")]
        outcomes = [1, 2]
    else:
        peer = 3 - actor
        expected += [frame(actor, "start"), frame(actor, "gap")]
        if schedule == "reverse":
            expected += [inventory("checkpoint"), frame(peer, "start"), frame(peer, "outcome"),
                         frame(actor, "resume")]
            outcomes = [actor]
        else:
            expected += [frame(peer, "start"), frame(peer, "gap"), inventory("checkpoint")]
            for name in ("inspect-open", "inspect-stat", "unheld", "inspect-close", "unlink"):
                expected += call(name)
            expected += [frame(actor, "resume"), frame(peer, "resume")]
            outcomes = [1, 2]
    expected += [frame(role, "outcome") for role in outcomes]
    expected.append(inventory("held_inventory"))
    if schedule == "reverse":
        for name in ("inspect-open", "inspect-stat", "conflict", "conflict-stat"):
            expected += call(name)
    for stage in ("finish", "cleanup"):
        expected += [frame(role, stage) for role in (1, 2)]
    expected += [process("reap", 1), process("reap", 2)]
    if schedule == "reverse":
        for name in ("reacquire", "reacquire-stat", "inspect-close"):
            expected += call(name)
    require(type(timeline) is list and len(timeline) == len(expected) + 2,
            "primitive parent timeline extent")
    pin = timeline[-2]
    require(type(pin) is list and len(pin) == 3 and pin[0] == "collection-pin",
            "primitive missing directory collection pin")
    final_directory = collection_pin(record["directory"], pin[2], schedule)
    expected += [["collection-pin", final_directory], inventory("final")]
    last_ns = last_ticket = 0
    for entry, wanted in zip(timeline, expected):
        kind = wanted[0]
        require(type(entry) is list and len(entry) == len(wanted) + 1
                and encode(entry[:1] + entry[2:]) == encode(wanted), "primitive parent timeline order")
        last_ns = integer(entry[1], last_ns, 2**63 - 1, "primitive parent monotonic order")
        ticket = None
        if kind == "frame":
            p = protocol[wanted[1], wanted[2]]
            require(p["ns"] <= last_ns, "primitive frame time anchor")
            ticket = p["ticket"]
        elif kind in ("call-begin", "call-end"):
            ticket = calls[wanted[1]][kind.removeprefix("call-")]
        if ticket is not None:
            last_ticket = integer(ticket, last_ticket + 1, record["ticket_total"],
                                  "primitive parent ticket order")
    return final_directory


def protocol_records(record, trial):
    protocol = {}
    for entry in record["protocol"]:
        members(entry, "role stage values ticket ns", "primitive protocol members")
        role = integer(entry["role"], 1, 2, "primitive protocol role")
        stage = entry["stage"]
        key = role, stage
        require(stage in STAGES and key not in protocol and type(entry["values"]) is list
                and len(entry["values"]) == 4
                and all(type(v) is int for v in entry["values"]), "primitive protocol stage or values")
        integer(entry["ticket"], 1, record["ticket_total"], "primitive protocol ticket")
        integer(entry["ns"], 1, 2**63 - 1, "primitive protocol time")
        protocol[key] = entry
    wanted = {(role, stage) for role in (1, 2)
              for stage in PAIR + (("gap", "resume") if gap_kind(trial, role) else ())}
    require(set(protocol) == wanted, "primitive protocol stage set")
    return protocol


def ledgers(blobs, record, binding, trial, protocol, image, hook, root, file_pin, final_directory):
    directory = stat_tuple(binding["directory"])
    directory_fd = integer(binding["directoryFd"], 3, 2**31 - 1, "primitive directory descriptor")
    ticket_fd = integer(binding["ticketFd"], 3, 2**31 - 1, "primitive ticket descriptor")
    nonce = hex_bytes(binding["nonce"], 32)
    intent = hex_bytes(binding["intent"], 16)
    leaf = f"social-v1-{intent.hex()}-7"
    digest = hex_bytes(record["digest"], 32)
    require(record["leaf"] == leaf and digest == image.digest and
            stat_tuple(record["directory"]) == directory and
            directory[2:4] == (0o40700, os.geteuid()), "primitive pinned identity differs")
    require(type(binding["invocations"]) is list and len(binding["invocations"]) == 2,
            "primitive invocation count")
    held, used, all_keys, pids = {}, {nonce}, set(), set()
    for role, invocation in enumerate(binding["invocations"], 1):
        members(invocation, "role actor generation id keys", "primitive invocation members")
        ident = hex_bytes(invocation["id"], 32)
        require(ident not in used, "primitive repeated invocation")
        used.add(ident)
        keys = [hex_bytes(key, 16) for key in invocation["keys"]]
        require(len(keys) == len(STAGES) and len(set(keys)) == len(STAGES)
                and not all_keys.intersection(keys), "primitive challenge reuse")
        all_keys.update(keys)
        launch = members(record["launches"][str(role)], "pid argv env pass_fds parent_pipe_ends",
                         "primitive launch members")
        fds, ends = launch["pass_fds"], launch["parent_pipe_ends"]
        require(type(fds) is list and len(fds) == 5 and type(ends) is list and len(ends) == 2
                and all(type(fd) is int and 3 <= fd <= 2**31 - 1 for fd in fds + ends)
                and len(set(fds + ends)) == 7 and fds[0] == directory_fd and fds[4] == ticket_fd,
                "primitive inherited capabilities")
        pid = integer(launch["pid"], 1, 2**31 - 1, "primitive launch process")
        require(pid not in pids, "primitive process reuse")
        pids.add(pid)
        gap = gap_kind(trial, role)
        home = str(root / "disposable" / "home")
        env = dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), home)
        env.update(X_LOCKPROBE_TARGET=str(root / "disposable" / "target"), LC_ALL="C")
        if gap:
            env["DYLD_INSERT_LIBRARIES"] = str(hook.path)
        args = [str(image.path), *map(str, fds), *map(str, (role, gap, *directory[:2])),
                nonce.hex(), ident.hex(), b"".join(keys).hex(), intent.hex()]
        require(launch["argv"] == args and launch["env"] == env, "primitive launch binding")
        frames(blobs, trial, role, protocol, nonce, ident, keys)
        require(blobs[f"child-{role}.log"] == b"", "primitive extra child output")
        bind = Binding(role, nonce, ident, digest, directory[:2], directory_fd,
                       tuple(fds), 2, leaf, directory[3])
        raw = blobs[f"event-{role}.bin"]
        # A disappeared entry must have no successfully opened file, even
        # though the inspector retained the old inode before the unlink.
        metadata = None if trial[3] == "disappear" else file_pin
        ledger = read(raw, bind, (directory, final_directory), metadata,
                      protocol[role, "outcome"]["values"])
        require(encode(ledger.record()) == encode(record["ledgers"][str(role)]) and
                encode(diagnostic(raw, bind)) == encode(record["diagnostics"][str(role)]),
                "primitive decoded record differs from raw evidence")
        held[role] = ledger
    return held


def verify_capture(blobs, plan, plan_digest, binding_digest, image, hook, root):
    """Decode independent observations only after retained evidence agrees."""
    binding = members(read_json(blobs["binding.json"]),
                      "plan nonce intent directory directoryFd ticketFd invocations",
                      "primitive prelaunch binding")
    require(binding["plan"] == plan_digest and sha256(blobs["binding.json"]) == binding_digest,
            "primitive foreign prelaunch binding")
    for index, inv in enumerate(binding["invocations"], 1):
        require(encode([inv["role"], inv["actor"], inv["generation"]])
                == encode([index, plan["roles"][index - 1], 1]), "primitive predeclared role mapping")
    trial = plan["trial"]
    extra = " checkpoint" if trial[3] != "pair" else ""
    record = members(read_json(blobs["trial.json"]), (
        "plan leaf digest launches exits errors ledgers diagnostics parent_calls directory initial"
        " protocol final held_inventory ticket_total observation parent_fd_counts passed" + extra),
        "primitive trial record members")
    require(encode(record["plan"]) == encode(trial) and record["errors"] == []
            and record["passed"] is True and record["observation"] == "sealed audited primitive pair",
            "primitive trial unsuccessful or foreign")
    for key in ("launches", "exits", "ledgers", "diagnostics"):
        members(record[key], "1 2", "primitive role set")
    require(encode(record["exits"]) == encode({"1": 0, "2": 0}),
            "primitive component exit")
    counts = record["parent_fd_counts"]
    require(type(counts) is list and len(counts) == 2 and type(counts[0]) is int
            and counts[0] >= 3 and encode(counts[0]) == encode(counts[1]), "primitive parent fd leak")
    require(len(blobs["ticket.bin"]) == 8, "primitive ticket file extent")
    total, = struct.unpack("<Q", blobs["ticket.bin"])
    integer(record["ticket_total"], total, total, "primitive counter differs from raw")
    leaf = f"social-v1-{hex_bytes(binding['intent'], 16).hex()}-7"
    file_pin = inventories(record, trial, leaf, os.geteuid())
    protocol = protocol_records(record, trial)
    calls = parent_calls(record, trial, binding["directoryFd"], leaf, file_pin)
    final_directory = timeline_order(
        trial, record, protocol, calls, binding_digest, read_json(blobs["timeline.json"]))
    decoded = ledgers(blobs, record, binding, trial, protocol, image, hook, root,
                      file_pin, final_directory)
    prove_pair(decoded, protocol, calls, total, *trial[2:])
    return decoded, protocol, calls
