#!/usr/bin/env python3
"""Stored Gmail admission and journal recovery. No OAuth or mailbox peer."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/catalog"))
from fixture_fds import fd_env, fixture_fds
sys.path.insert(0, str(ROOT / "tests/catalog_durable"))
from process_check import full_inventory

COLLECT = ("--authorize-launch", "--connector-grant", "gmail.collect@reader")
CONTINUE = ("--authorize-launch", "--connector-grant", "gmail.resume@reader")
DRAFT = ("--authorize-launch", "--connector-grant", "gmail.draft_create@drafter",
         "--connector-apply", "01" * 16, "--connector-confirm", "ab" * 32)
READ_RESULT = {"ok": True, "data": {"pages": 2, "messages": 3, "complete": True}}
DRAFT_RESULT = {"ok": True, "data": {"id": "d-fixture", "status": "created"}}


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def definition(name, *operations):
    nodes = [{"id": "start", "kind": "literal", "text": "ready"}]
    for i, operation in enumerate(operations):
        nodes.append({"id": "mail" if i == 0 else f"extra-{i}", "kind": "native", "native": operation})
    nodes.append({"id": "finish", "kind": "literal", "text": "after mail"})
    return (json.dumps({
        "format": "noko-plan-2", "id": name, "entryStepId": "start", "nodes": nodes,
        "steps": [{"id": node["id"], "nodeId": node["id"]} for node in nodes],
        "transitions": [{"fromStepId": a["id"], "target": {"kind": "local", "toStepId": b["id"]}}
                        for a, b in zip(nodes, nodes[1:])],
    }, separators=(",", ":"), ensure_ascii=False) + "\n").encode()


def read_op(op="gmail.collect", **overrides):
    return {"op": op, "account": "reader", "q": "in:inbox", "first": 2, **overrides}


class Fixture:
    def __init__(self, args):
        self.noko, self.native = args.noko.resolve(strict=True), args.native.resolve(strict=True)
        self.root = args.work.resolve()
        self.root.mkdir(mode=0o700)
        for name in ("config", "store", "project", "home", "runs", "tmp", "logs"):
            (self.root / name).mkdir(mode=0o700)
        self.runs = self.root / "runs"
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.root / "home"),
                    **dict.fromkeys(("TMPDIR", "TMP", "TEMP"), str(self.root / "tmp"))}
        self.count = 0

    def call(self, binary, *args, expected=0, cut=None):
        self.count += 1
        log = self.root / "logs" / f"{self.count:03}.log"
        env = self.env.copy()
        if cut:
            env["RH_CRASH_POINT"] = cut
        with fixture_fds(self.root) as fds:
            if binary == self.noko:
                fd_env(env, fds)
            try:
                child = subprocess.run([binary, *map(str, args)], cwd=self.root, env=env,
                                       stdin=subprocess.DEVNULL, capture_output=True, timeout=30,
                                       pass_fds=fds if binary == self.noko else ())
            except subprocess.TimeoutExpired as error:
                log.write_bytes(b"timeout (child killed and reaped)\n" + (error.stdout or b"") + (error.stderr or b""))
                raise
        log.write_bytes(f"exit={child.returncode}\n".encode() + child.stdout + child.stderr)
        require(child.returncode == expected, f"{args[:2]} exit {child.returncode}, wanted {expected}: {log}")
        return child.stdout, child.stderr

    def workflow(self, *args, expected=0):
        return self.call(self.noko, "workflow", *args, expected=expected)[0]

    def save(self, name, data):
        path = self.root / "project" / f"{name}.json"
        path.write_bytes(data)
        path.chmod(0o600)
        return path

    def register(self, name, data, overwrite=False):
        path = self.save(name, data)
        self.workflow("register", path.name, *(("--overwrite",) if overwrite else ()))
        info = json.loads(self.workflow("catalog", "show", name))
        exported = self.workflow("catalog", "export", name)
        require(info["revision"] == hashlib.sha256(data).hexdigest() and exported == data, "catalog changed definition bytes")
        return info["snapshot"], path

    def durable(self, verb, run_id, *tail, source="-", login="A", mode="-", cut=None, expected=0):
        return self.call(self.native, source, mode, login, verb, "--store", self.runs, "--run-id", run_id,
                         *tail, cut=cut, expected=expected)

    def start(self, run_id, pinned, grant, **kwargs):
        token, source = pinned
        return self.durable("run", run_id, "--catalog-snapshot", token, *grant, source=source, **kwargs)

    def results(self, run_id):
        run = self.runs / f"h-{run_id:016x}"
        return {p.name: p.read_bytes() for p in run.glob("r-*")}

    def status(self, run_id):
        return json.loads(self.workflow("status", "--store", self.runs, "--run-id", run_id))

    def refused_result(self, run_id):
        before = full_inventory(self.runs)
        out, err = self.call(self.noko, "session", "result", run_id, "--store", self.runs, expected=1)
        require((out, err) == (b"", b"noko session: error: result unavailable\n"),
                "session result must refuse with empty stdout")
        require(full_inventory(self.runs) == before, "refused result changed the runstore")


def require_effects(stderr, *want):
    names = (b"fixture-collect", b"fixture-resume", b"fixture-draft")
    observed = [line for line in stderr.splitlines() if line in names]
    require(observed == [b"fixture-" + name.encode() for name in want], f"effect count/order differs: {observed}")


def schemas_and_grants(f):
    f.workflow("catalog", "init")
    for verb in ("run", "resume"):
        help_tail = ("--store", "--help") if verb == "run" else ("--help",)
        help_text = f.workflow(verb, *help_tail)
        require(all(g.encode() in help_text for g in ("gmail.collect@", "gmail.resume@", "gmail.draft_create@")),
                "Gmail help is missing selectors")

    for name, operands in (
        ("bad-account", [read_op(account="reader@example")]),
        ("empty-account", [read_op(account="")]),
        ("missing-account", [{k: v for k, v in read_op().items() if k != "account"}]),
        ("bad-first", [read_op(first=101)]),
        ("zero-first", [read_op(first=0)]),
        ("decimal-first", [read_op(first=2.0)]),
        ("bad-query", [read_op(q="a\x00b")]),
        ("empty-query", [read_op(q="")]),
        ("large-query", [read_op(q="é" * 2049)]),
        ("cursor", [read_op(cursor="secret")]),
        ("read-hash", [read_op(mailSha256="aa" * 32)]),
        ("double-native", [read_op(), read_op("gmail.resume")]),
        ("public-native", [read_op(), {"op": "public.page", "url": "https://example.org/"}]),
        ("service-native", [read_op(), {"op": "google-service.projects.list", "account": "demo"}]),
        ("draft-query", [{"op": "gmail.draft_create", "account": "drafter", "q": "x", "mailSha256": "aa" * 32}]),
        ("draft-upper", [{"op": "gmail.draft_create", "account": "drafter", "mailSha256": "AA" * 32}]),
        ("send", [{"op": "gmail.send", "account": "drafter"}]),
    ):
        path = f.save(name, definition(name, *operands))
        f.workflow("register", path.name, expected=1)
    duplicate = definition("duplicate", read_op()).replace(b'"q":', b'"q":"in:all","q":')
    f.workflow("register", f.save("duplicate", duplicate).name, expected=1)
    f.register("defaults", definition("defaults", {"op": "gmail.collect", "account": "reader", "q": "é" * 2048}))

    pinned = f.register("mailbox", definition("mailbox", read_op()))
    for grant in ((), CONTINUE, DRAFT, ("--authorize-launch", "--connector-grant", "gmail.collect@other"),
                  ("--authorize-launch", "--connector-grant", "google-service.projects.list@reader"),
                  ("--authorize-launch", "--public-page", "example.org")):
        out, err = f.start(99, pinned, grant, expected=1)
        if grant:
            require(out == b"" and b": denied" in err, f"wrong authority decision: {grant}")
        require_effects(err)
        require(b"fixture-binding" not in err, f"structural or local denial inspected credentials: {grant}")
    for tail in (
        COLLECT + ("--connector-confirm", "ab" * 32), COLLECT + ("--connector-grant", "gmail.resume@reader"),
        COLLECT + ("--public-page", "example.org"), COLLECT + ("--authorize-launch",),
        COLLECT + ("--claude", "/bin/false"), ("--connector-grant", "gmail.collect@reader"),
    ):
        f.start(99, pinned, tail, expected=2)
    f.workflow("run", "--store", f.runs, "--run-id", 99, *COLLECT, pinned[1], expected=2)
    f.workflow("run", "--store", f.runs, "--run-id", 99, "--catalog-snapshot", pinned[0], *COLLECT, expected=1)
    require(list(f.runs.iterdir()) == [], "denial created run files")
    return pinned


def recover(f, original):
    _, err = f.start(1, original, COLLECT, cut="after_create", expected=42)
    require_effects(err)
    for grant, login in (((), "A"), (COLLECT, "B"), (COLLECT, ""), (CONTINUE, "A")):
        _, err = f.durable("resume", 1, *grant, login=login, expected=1)
        require_effects(err)

    replacement = f.register("mailbox", definition("mailbox", read_op(q="in:all")), overwrite=True)
    require(replacement[0] != original[0], "catalog replacement did not advance head")
    f.workflow("run", "--store", f.runs, "--run-id", 98, "--catalog-snapshot", original[0], *COLLECT, expected=1)
    _, err = f.durable("resume", 1, *COLLECT)
    require_effects(err, "collect")
    require(f.status(1)["snapshot"] == original[0], "recovery used the mutable catalog head")
    _, err = f.durable("resume", 1, expected=1)
    require_effects(err)
    require(READ_RESULT in [json.loads(blob) for blob in f.results(1).values() if blob.startswith(b"{")],
            "collected receipt differs")

    current = f.register("receipt", definition("receipt", read_op()))
    _, err = f.start(2, current, COLLECT, cut="after_receipt_commit:2", expected=42)
    require_effects(err, "collect")
    before = f.status(2)
    committed = f.results(2)
    require(len(committed) == 1, "receipt cut did not leave exactly one connector result")
    require(any(row.get("output") == {"size": str(len(blob)), "hash": hashlib.sha256(blob).hexdigest()}
                for row in before["receipts"] for blob in committed.values()), "receipt did not commit the exact bytes")
    _, err = f.durable("resume", 2, *COLLECT)
    require_effects(err)
    after = f.status(2)
    require(after["receipts"][:len(before["receipts"])] == before["receipts"], "reopened run rewrote receipts")
    require(all(f.results(2).get(name) == blob for name, blob in committed.items()), "reopened run rewrote results")

    _, err = f.start(3, current, COLLECT, cut="after_result_sync", expected=42)
    require_effects(err, "collect")
    _, err = f.durable("resume", 3, *COLLECT, expected=1)
    require_effects(err)
    terminal = f.status(3)["terminal"]
    require(terminal["cause"] == "ambiguous" and len(terminal["uncertain"]) == 1,
            "a started read without a receipt did not stay uncertain")
    f.refused_result(3)

    continuation = f.register("continuation", definition("continuation", read_op("gmail.resume")))
    _, err = f.start(4, continuation, CONTINUE)
    require_effects(err, "resume")
    require({"ok": True, "data": {"pages": 1, "messages": 3, "complete": True}}
            in [json.loads(blob) for blob in f.results(4).values() if blob.startswith(b"{")],
            "continuation was not dispatched as its own operation")


def draft_admission(f):
    pinned = f.register("draft", definition("draft", {
        "op": "gmail.draft_create", "account": "drafter", "mailSha256": "cd" * 32,
    }))
    _, err = f.start(10, pinned, DRAFT[:-1] + ("de" * 32,), expected=1)
    require_effects(err)
    _, err = f.start(10, pinned, DRAFT)
    require_effects(err, "draft")
    require(DRAFT_RESULT in [json.loads(blob) for blob in f.results(10).values() if blob.startswith(b"{")],
            "draft result included an unexpected projection")
    _, err = f.durable("resume", 10, *DRAFT)
    require_effects(err)
    _, err = f.start(11, pinned, DRAFT, mode="lost", expected=1)
    require_effects(err, "draft")
    _, err = f.durable("resume", 11, *DRAFT, expected=1)
    require_effects(err)
    require(f.status(11)["terminal"]["cause"] == "ambiguous", "lost draft reply did not stay uncertain")
    require(not any(b"d-fixture" in data for data in f.results(11).values()), "lost reply fabricated a draft receipt")
    f.refused_result(11)


def refused_catalog_sinks(f):
    help_text, err = f.call(f.noko, "help", "session")
    require(not err and b"session result N --store ROOT" in help_text and b"native catalog run" in help_text,
            "session help describes verified native literal output")
    native = json.loads(definition("native-sink", read_op()))
    native["nodes"].pop()
    native["steps"].pop()
    native["transitions"].pop()
    pinned = f.register("native-sink", json.dumps(native).encode())
    _, err = f.start(20, pinned, COLLECT)
    require_effects(err, "collect")
    view = f.status(20)
    blobs = list(f.results(20).values())
    require(len(blobs) == 1 and json.loads(blobs[0]) == READ_RESULT and
            view["terminal"]["cause"] == "succeeded" and view["terminal"]["decisive"][1] == "1",
            "native sink completed with the connector result")
    f.refused_result(20)

    passed = json.loads(definition("pass-sink", read_op()))
    # A literal with exactly the same bytes is reachable in the graph but
    # never executed on this route. The actual sink is a pass.
    passed["nodes"][-1]["text"] = blobs[0].decode("utf-8")
    passed["nodes"].append({"id": "copy", "kind": "pass"})
    passed["steps"].append({"id": "copy", "nodeId": "copy"})
    passed["transitions"][-1]["target"]["equals"] = "other reply"
    passed["transitions"].append({"fromStepId": "mail",
                                  "target": {"kind": "local", "toStepId": "copy", "otherwise": True}})
    pinned = f.register("pass-sink", json.dumps(passed).encode())
    _, err = f.start(21, pinned, COLLECT)
    require_effects(err, "collect")
    view = f.status(21)
    require(view["terminal"]["cause"] == "succeeded" and view["terminal"]["sink"] ==
            {"size": str(len(blobs[0])), "hash": hashlib.sha256(blobs[0]).hexdigest()} and
            [row["key"][1] for row in view["receipts"]] == ["0", "1", "3"],
            "pass forwarded the identical bytes and skipped the matching literal")
    f.refused_result(21)

    failed = json.loads(definition("failed-sink", read_op()))
    failed["nodes"][-1] = {"id": "finish", "kind": "fail"}
    pinned = f.register("failed-sink", json.dumps(failed).encode())
    _, err = f.start(22, pinned, COLLECT, expected=1)
    require_effects(err, "collect")
    require(f.status(22)["terminal"]["cause"] == "failed", "failure reached a confirmed terminal")
    f.refused_result(22)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--noko", type=Path, required=True)
    parser.add_argument("--native", type=Path, required=True)
    parser.add_argument("--work", type=Path, required=True, help="new private directory under the coordinator's run root")
    fixture = Fixture(parser.parse_args())
    recover(fixture, schemas_and_grants(fixture))
    draft_admission(fixture)
    refused_catalog_sinks(fixture)
    print(f"stored Gmail workflow checks passed ({fixture.count} subprocess logs in {fixture.root / 'logs'})")
