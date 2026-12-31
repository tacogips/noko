"""Offline mixed command/plugin fixture and durable Gather witnesses."""
import hashlib
import importlib.util
import json
import os
import shutil
from pathlib import Path
import subprocess
import time

HERE = Path(__file__).resolve().parent
PLUGIN = HERE.parent / "plugin_steps" / "check.py"
spec = importlib.util.spec_from_file_location("mixed_plugins", PLUGIN)
plugins = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugins)


# The offline plugin uses its writable state directory for both barriers.
PLUGIN_WORKER = r'''root="$NOKO_PLUGIN_STATE_DIR"
input=$(/bin/cat) || exit 90
test "$input" = '[{"deps":[],"id":"a"}]' || exit 91
attempt=1
until (set -C; printf '{"pid":%d,"input":%s}\n' "$$" "$input" > "$root/start-plugin-$attempt"); do
    test -f "$root/start-plugin-$attempt" && test "$attempt" -lt 3 || exit 92
    attempt=$((attempt + 1))
done
n=0
while test ! -e "$root/release-plugin-$attempt"; do
    test "$n" -lt 450 || exit 98
    n=$((n + 1))
    /bin/sleep 0.1
done
if test -e "$root/empty-plugin"; then
    printf '{"ids":[]}'
else
    printf '{"ids":["a"]}'
fi
'''


class Fixture:
    def __init__(self, helper, binary, scratch, plugin_worker=PLUGIN_WORKER):
        self.df = helper
        self.home = helper.cs.Home(binary, scratch, "mixed")
        h = self.home
        self.events = h.root / "events"
        self.defs = h.root / "definitions"
        self.defs.mkdir(mode=0o700)
        self.user = h.root / "home"
        self.worker = HERE / "mixed_worker.py"
        self.plugin_events = plugins.store_of(self.user) / "state" / "mixed-fixture"
        plugins.install(self.user, "mixed-fixture", plugin_worker)
        record, = plugins.records_of(plugins.store_of(self.user))
        child = {
            "format": "noko-plan-2", "id": "offline", "entryStepId": "seed",
            "parameters": [{"name": "batch", "type": "text"}],
            "nodes": [helper.literal("seed", {"param": "batch"}),
                      plugins.node("p", "mixed-fixture", inputAs="json",
                                   version="1.0.0", integrityDigest=record["manifest_digest"])],
            "steps": [{"id": step, "nodeId": step} for step in ("seed", "p")],
            "transitions": [helper.local("seed", "p")],
        }
        self.callee = self.defs / "offline.json"
        self.callee.write_text(helper.canonical(child))
        self.items = [{"id": "z", "deps": []}, {"id": "a", "deps": []}]
        nodes = [
            helper.literal("seed", "{}"),
            helper.data("s", "noko/array-batch",
                        {"items": self.items, "size": 1, "bindItems": True, "uniqueBy": "id"}),
            helper.command("w", [helper.cs.PYTHON, str(self.worker), str(h.root), "command"], repeatable=True),
            {"id": "e", "kind": "workflow",
             "workflow": {"id": "offline", "inputAs": "text", "parameter": "batch"}},
            helper.data("j", "noko/array-gather", {"groupId": "s", "selectedIdsFrom": "/ids"}),
        ]
        wave = {"kind": "fanout", "joinStepId": "j", "indexTargets": [
            {"targetStepId": "w", "retryFailed": True},
            {"targetStepId": "e", "calleeDigest": hashlib.sha256(self.callee.read_bytes()).hexdigest()}],
            "fanoutDecl": {"itemsFrom": "/items", "dependencies": {
                "branchIdFrom": "/0/id", "dependsOnFrom": "/0/deps"},
                "failurePolicy": "collect-all", "concurrency": 2,
                "writeOwnership": {"mode": "shared-workspace"}}}
        self.plan = helper.write_plan(h, nodes, [helper.local("seed", "s"), {"fromStepId": "s", "target": wave}])
        self.command = ["--commands", str(h.work)]
        self.plugin = ["--plugins", str(h.work)]
        self.workflow = ["--workflows", str(self.defs)]
        self.consent = ["--authorize-launch"]
        self.resume_flags = self.command + self.plugin + self.consent
        self.run_flags = self.resume_flags + self.workflow
        self.driver = Path(binary).name != "noko"

    def event_rows(self):
        if not self.events.exists():
            return []
        return [line.split() for line in self.events.read_text().splitlines() if len(line.split()) == 12]

    def start(self, verb, flags, crash=None, child_cut=None):
        env = {"RH_MIXED_EVENTS": str(self.events)}
        if (self.home.root / "fail-first").exists():
            env["RH_MIXED_STALE"] = str(self.home.root / "old-envelope")
        if crash:
            env["RH_CRASH_POINT"] = crash
        if child_cut:
            env["RH_CUT_EXIT"] = child_cut
        args = [*flags, self.plan] if verb == "run" else flags
        return subprocess.Popen(self.home.argv(verb, args), cwd=self.home.root, env=self.home.env(env),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def wait(self, child, read):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            value = read()
            if value:
                return value
            if child.poll() is not None:
                out, err = child.communicate()
                raise AssertionError(f"mixed child exited {child.returncode}: {out} {err}")
            time.sleep(0.02)
        raise AssertionError("mixed event did not arrive")

    def event_root(self, route):
        return self.plugin_events if route == "plugin" else self.home.root

    def starts(self):
        return sorted(p.name for root in (self.home.root, self.plugin_events) for p in root.glob("start-*"))

    def observe_start(self, child, route, number):
        path = self.event_root(route) / f"start-{route}-{number}"

        def read():
            try:
                return json.loads(path.read_text())
            except (FileNotFoundError, json.JSONDecodeError):
                return None

        return self.wait(child, read)

    def release(self, route, number):
        root = self.event_root(route)
        if root.is_dir():
            (root / f"release-{route}-{number}").touch()

    def finish(self, child):
        out, err = child.communicate(timeout=self.df.TIMEOUT)
        return subprocess.CompletedProcess(child.args, child.returncode, out, err)

    def reap(self, child):
        for route, generation in (("command", 1), ("command", 2), ("plugin", 1), ("plugin", 2), ("plugin", 3)):
            self.release(route, generation)
        assert self.df.cs.reap(child), "mixed coordinator did not reap"

    def assert_denied(self, verb, flags):
        h = self.home
        before = h.snapshot()
        done = h.call(verb, *flags, *([self.plan] if verb == "run" else []))
        assert done.returncode != 0 and h.snapshot() == before, self.df.describe(done)
        assert not self.event_rows()


def admission(df, binary, scratch):
    f = Fixture(df, binary, scratch)
    grants = (f.command, f.plugin, f.workflow, f.consent)
    for missing in range(len(grants)):
        flags = [flag for j, grant in enumerate(grants) if j != missing for flag in grant]
        f.assert_denied("run", flags)
    # The executable and the compiled definition are separately pinned.
    frozen = f.callee.read_bytes()
    try:
        f.callee.write_bytes(frozen + b"\n")
        f.release("command", 1)
        f.plugin_events.mkdir(mode=0o700, exist_ok=True)
        f.release("plugin", 1)
        f.assert_denied("run", f.run_flags)
    finally:
        f.callee.write_bytes(frozen)
    assert not f.starts()
    plan_path = Path(f.plan)
    plan_bytes = plan_path.read_bytes()
    for old, new in ((b'"version":"1.0.0"', b'"version":"2.0.0"'),
                     (b'"inputAs":"json"', b'"inputAs":"text"'),
                     (b'"text":{"param":"batch"}', b'"text":"[]"')):
        edited = frozen.replace(old, new, 1)
        assert edited != frozen
        pinpointed = plan_bytes.replace(hashlib.sha256(frozen).hexdigest().encode(),
                                        hashlib.sha256(edited).hexdigest().encode(), 1)
        try:
            f.callee.write_bytes(edited)
            plan_path.write_bytes(pinpointed)
            f.assert_denied("run", f.run_flags)
        finally:
            f.callee.write_bytes(frozen)
            plan_path.write_bytes(plan_bytes)
    binary_path = plugins.store_of(f.user) / "installed" / "mixed-fixture" / "run.sh"
    binary_bytes = binary_path.read_bytes()
    try:
        binary_path.write_bytes(binary_bytes + b"\n")
        f.assert_denied("run", f.run_flags)
    finally:
        binary_path.write_bytes(binary_bytes)
    assert not f.starts()


def journey(df, binary, scratch, restart, empty=False):
    f = Fixture(df, binary, scratch)
    h = f.home
    if restart:
        (h.root / "fail-first").touch()
    if empty:
        f.plugin_events.mkdir(mode=0o700, exist_ok=True)
        (f.plugin_events / "empty-plugin").touch()
    child = f.start("run", f.run_flags, "after_receipt_commit:4" if restart else None)
    try:
        first = f.observe_start(child, "command", 1)
        external = f.observe_start(child, "plugin", 1)
        assert first["input"] == f.items[:1] and external["input"] == f.items[1:]
        f.release("plugin", 1)
        if f.driver:
            f.wait(child, lambda: any(row[0] == "accepted" and row[6] == "1" for row in f.event_rows()))
        else:
            df.wait_dependency_accept(h, child, 4)
        f.release("command", 1)
        done = f.finish(child)
    finally:
        f.reap(child)
    if restart:
        last = df.dependency_history(h)[-1]
        assert done.returncode == 42 and last["op"] == "complete" and last["key"].serial == 3, df.describe(done)
        assert last["outcome"] == 2 and last["cause"] == 0
        before = h.snapshot()
        assert_child_requires_parent(f)
        check_child_evidence(f)
        check_parent_history(f)
        for flags in (f.command + f.consent, f.plugin + f.consent, f.command + f.plugin):
            refused = h.call("resume", *flags)
            assert refused.returncode != 0 and h.snapshot() == before, df.describe(refused)
        f.callee.unlink()
        f.defs.rmdir()
        child = f.start("resume", f.resume_flags)
        try:
            new = f.observe_start(child, "command", 2)
            assert new["input"] == first["input"]
            f.release("command", 2)
            done = f.finish(child)
        finally:
            f.reap(child)
    selected = f.items[:1] if empty else f.items
    want = df.canonical({"context": None, "itemCount": 2, "items": selected,
                         "selectedCount": len(selected)}).encode()
    assert df.cause(done) == "succeeded" and df.sink(done) == df.ref(want), df.describe(done)
    assert want in h.snapshot().values()
    assertions = [(k.serial, k.wave, k.item, k.step) for row in df.dependency_history(h) for k in row["issued"]]
    expected = [(1, 0, 0, 0), (2, 0, 0, 1), (3, 2, 0, 2), (4, 2, 1, 3)]
    if restart:
        expected.append((5, 2, 0, 2))
    expected.append((6 if restart else 5, 0, 0, 4))
    assert assertions == expected, assertions
    seen = f.event_rows()
    if f.driver:
        assert [row[0] for row in seen] == ["batch", "accepted", *(["stale"] if restart else []),
                                            "accepted", "gather"], seen
        accepted = [row for row in seen if row[0] == "accepted"]
        assert [(r[6], r[8]) for r in accepted] == [("1", "1"), ("0", "2" if restart else "1")]
        outputs = [b'{"ids":[]}' if empty else b'{"ids":["a"]}', b'{"ids":["z"]}']
        assert [(r[10], r[11]) for r in accepted] == [(str(len(b)), hashlib.sha256(b).hexdigest()) for b in outputs]
        assert (accepted[0][1] != accepted[1][1]) == restart
    starts = f.starts()
    assert starts == ["start-command-1", *(["start-command-2"] if restart else []), "start-plugin-1"]
    before = h.snapshot()
    for _ in range(2):
        reopened = h.call("resume", *f.resume_flags, env={"RH_MIXED_EVENTS": str(f.events)})
        assert df.sink(reopened) == df.ref(want) and h.snapshot() == before and f.event_rows() == seen, df.describe(reopened)
        assert f.starts() == starts


def child_location(f):
    calls = f.home.store / "h-0000000000000007" / "calls"
    child, = calls.glob("c-*")
    host, = child.glob("h-*")
    return child, host, str(int(host.name[2:], 16))


def assert_child_requires_parent(f):
    h = f.home
    child, _, identity = child_location(f)
    before = h.snapshot()
    command = [h.binary, *h.prefix, "resume", "--store", str(child), "--run-id", identity,
               *f.plugin, *f.consent]
    done = subprocess.run(command, cwd=h.root, env=h.env(None), stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=f.df.TIMEOUT)
    assert done.returncode != 0 and h.snapshot() == before, f.df.describe(done)


def check_child_evidence(f):
    h = f.home
    child, host, _ = child_location(f)
    record, = child.parent.glob("r-*")
    result, = host.glob("r-*")
    for path, offset in ((record, 36), (host / "receipt", 280), (result, 0)):
        intact = path.read_bytes()
        changed = bytearray(intact)
        changed[offset] ^= 1
        if path != result:
            name = bytes.fromhex(path.name[2:]) if path == record else b""
            changed[-32:] = hashlib.sha256(name + changed[:-32]).digest()
        try:
            path.write_bytes(changed)
            before = h.snapshot()
            refused = h.call("resume", *f.resume_flags)
            assert refused.returncode != 0 and h.snapshot() == before, f.df.describe(refused)
        finally:
            path.write_bytes(intact)


def check_parent_history(f):
    """Change canonical event data and rebuild all outer checksums."""
    h = f.home
    codec = f.df.cs.journal_decoder()
    journal = h.store / f.df.cs.RUN_JOURNAL
    receipt = h.store / f.df.cs.HOST_DIR / "receipt"
    original = journal.read_bytes()
    acknowledged = receipt.read_bytes()
    _, records = f.df.cs.bound_records(codec, original)

    def vertex(op, serial):
        for i, record in enumerate(records):
            keys = record["issued"] if op == "reserve" else [record["key"]]
            if record["op"] == op and any(key.serial == serial for key in keys):
                return codec.HEADER_BYTES + i * codec.FRAME_BYTES + 14
        raise AssertionError((op, serial))

    def reseal(image):
        chain = image[112:144]
        stop = len(image) - codec.SEAL_BYTES
        for off in range(codec.HEADER_BYTES, stop, codec.FRAME_BYTES):
            edge = off + codec.FRAME_BYTES - 32
            chain = hashlib.sha256(chain + image[off:edge]).digest()
            image[edge:edge + 32] = chain
        image[stop + 16:stop + 48] = chain
        image[stop + 48:] = hashlib.sha256(image[stop:stop + 48]).digest()
        ack = bytearray(acknowledged)
        ack[248:280] = chain
        ack[-32:] = hashlib.sha256(ack[:-32]).digest()
        f.df.cs.bound_records(codec, image)
        return image, ack

    issued, dispatched = vertex("reserve", 4), vertex("dispatch", 4)
    for offset, value in ((issued + 203 + 84, 2), (dispatched + 97 + 92, 0),
                          (dispatched + 97 + 96, 3)):
        corrupted = bytearray(original)
        corrupted[offset] = value
        image, ack = reseal(corrupted)
        try:
            journal.write_bytes(image)
            receipt.write_bytes(ack)
            before = h.snapshot()
            denied = h.call("resume", *f.resume_flags)
            assert denied.returncode != 0 and h.snapshot() == before, f.df.describe(denied)
        finally:
            journal.write_bytes(original)
            receipt.write_bytes(acknowledged)

    accepted, = [record for record in records if record["op"] == "complete" and record["key"].serial == 4]
    result_body = vertex("complete", 4)
    original_ref = accepted["closed"][0]["output"]
    foreign = b'{"ids":["z"]}' if original_ref[0] == 13 else b'{"ids":42}'
    assert len(foreign) == original_ref[0] and hashlib.sha256(foreign).digest() != original_ref[1]
    key = accepted["key"].raw
    size = len(foreign).to_bytes(4, "little")
    digest = hashlib.sha256(foreign).digest()
    ref_at = result_body + 415 + 41
    corrupted = bytearray(original)
    corrupted[ref_at:ref_at + 36] = size + digest
    image, ack = reseal(corrupted)
    name = "r-" + hashlib.sha256(key + size + digest).hexdigest()
    added = receipt.parent / name
    try:
        added.write_bytes(foreign)
        added.chmod(0o600)
        journal.write_bytes(image)
        receipt.write_bytes(ack)
        before = h.snapshot()
        denied = h.call("resume", *f.resume_flags)
        assert denied.returncode != 0 and h.snapshot() == before, f.df.describe(denied)
    finally:
        added.unlink(missing_ok=True)
        journal.write_bytes(original)
        receipt.write_bytes(acknowledged)


def transplant(df, binary, scratch):
    f = Fixture(df, binary, scratch)
    h = f.home
    (h.root / "fail-first").touch()
    original = h.store
    donor = h.root / "donor"
    donor.mkdir(mode=0o700)

    def cut(store):
        h.store = store
        for route in ("command", "plugin"):
            (f.event_root(route) / f"start-{route}-1").unlink(missing_ok=True)
            (f.event_root(route) / f"release-{route}-1").unlink(missing_ok=True)
        (h.root / "old-envelope").unlink(missing_ok=True)
        f.events.unlink(missing_ok=True)
        process = f.start("run", f.run_flags, "after_receipt_commit:4")
        try:
            f.observe_start(process, "command", 1)
            f.observe_start(process, "plugin", 1)
            f.release("plugin", 1)
            f.wait(process, lambda: any(row[0] == "accepted" for row in f.event_rows()))
            f.release("command", 1)
            done = f.finish(process)
            assert done.returncode == 42, df.describe(done)
        finally:
            f.reap(process)
        return child_location(f)[0]

    live_child = cut(original)
    donor_child = cut(donor)
    assert live_child.name == donor_child.name
    h.store = original
    saved = h.root / "original-child"
    live_child.rename(saved)
    try:
        shutil.copytree(donor_child, live_child)
        before = h.snapshot()
        denied = h.call("resume", *f.resume_flags)
        assert denied.returncode != 0 and h.snapshot() == before, df.describe(denied)
        assert f.starts() == ["start-command-1", "start-plugin-1"]
    finally:
        if live_child.exists():
            shutil.rmtree(live_child)
        saved.rename(live_child)
    (h.root / "release-command-2").touch()
    restored = h.call("resume", *f.resume_flags)
    assert df.cause(restored) == "succeeded", df.describe(restored)


def uncertain(df, binary, scratch, route, child_cut=None):
    f = Fixture(df, binary, scratch)
    h = f.home
    # Cut after a root result was staged, before the Complete can publish.
    # The first result sync is Batch. The released worker is the next sync.
    child = f.start("run", f.run_flags, None if child_cut else "after_result_sync:2", child_cut)
    try:
        command = f.observe_start(child, "command", 1)
        plugin = f.observe_start(child, "plugin", 1)
        f.release(route, 1)
        done = f.finish(child)
        assert done.returncode == 42, df.describe(done)
    finally:
        f.reap(child)
    # The outstanding native worker belongs to its original parent process.
    # Wait for the release/death path to finish before attempting any reopen.
    deadline = time.monotonic() + 10
    for row in (command, plugin):
        while True:
            try:
                os.kill(row["pid"], 0)
            except ProcessLookupError:
                break
            assert time.monotonic() < deadline, f"worker still present {row['pid']}"
            time.sleep(0.02)
    assert_child_requires_parent(f)
    starts = f.starts()
    stopped = h.call("resume", *f.resume_flags)
    assert df.cause(stopped) == "ambiguous", df.describe(stopped)
    assert not [row for row in f.event_rows() if row[0] in ("accepted", "gather")]
    before = h.snapshot()
    reopened = h.call("resume", *f.resume_flags)
    assert df.cause(reopened) == "ambiguous" and h.snapshot() == before and f.starts() == starts, df.describe(reopened)


def cancel_both(df, binary, scratch):
    f = Fixture(df, binary, scratch)
    h = f.home
    process = f.start("run", f.run_flags)
    try:
        command = f.observe_start(process, "command", 1)
        plugin = f.observe_start(process, "plugin", 1)
        requested = h.call("cancel")
        assert requested.returncode in (0, 1), df.describe(requested)
        ended = f.finish(process)
        assert df.cause(ended) == "cancelled", df.describe(ended)
    finally:
        f.reap(process)
    for row in (command, plugin):
        try:
            os.kill(row["pid"], 0)
        except ProcessLookupError:
            continue
        raise AssertionError(f"cancel left worker {row['pid']}")
    assert not [r for r in f.event_rows() if r[0] in ("accepted", "gather")]


def partial_start(df, binary, scratch):
    f = Fixture(df, binary, scratch)
    # Resolution uses the manifest and executable. The child reaches its
    # committed startup and then cannot create the private plugin state.
    f.plugin_events.write_text("occupied")
    f.plugin_events.chmod(0o600)
    child = f.start("run", f.run_flags)
    h = f.home
    try:
        first = f.observe_start(child, "command", 1)
        assert first["input"] == f.items[:1]

        def external_failed():
            try:
                rows = df.dependency_history(h)
            except FileNotFoundError:
                return False
            return any(r["op"] == "complete" and r["key"].serial == 4 and r["outcome"] == 2 for r in rows)

        f.wait(child, external_failed)
        f.release("command", 1)
        ended = f.finish(child)
    finally:
        f.reap(child)
    assert df.cause(ended) == "failed" and df.sink(ended) is None, df.describe(ended)
    assert f.starts() == ["start-command-1"]
    assert [r[0] for r in f.event_rows()] == ["batch", "accepted"]
    before = h.snapshot()
    again = h.call("resume", *f.resume_flags)
    assert df.cause(again) == "failed" and h.snapshot() == before, df.describe(again)


def witness(df, binary, scratch):
    admission(df, binary, scratch)
    journey(df, binary, scratch, restart=False)
    driver = Path(binary).name != "noko"
    journey(df, binary, scratch, restart=driver, empty=True)
    if driver:
        uncertain(df, binary, scratch, "command")
        uncertain(df, binary, scratch, "plugin")
        uncertain(df, binary, scratch, "plugin", child_cut="mixed_child_joined")
        cancel_both(df, binary, scratch)
        partial_start(df, binary, scratch)
