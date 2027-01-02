#!/usr/bin/env python3
"""Exercise topic permission replay through the real, offline command host."""
import json
import fcntl
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from answer_cross import journal
from graphql_answer_task import check as graphql
from task_handover_packets.check import World, behind_gate, tree


class PermissionWorld(World):
    def run_binary(self, binary, *args, **env):
        # Both the process and its granted offline worker use the private home.
        return subprocess.run([str(binary), *map(str, args)], capture_output=True, text=True,
                              env={"PATH": "/usr/bin:/bin", "HOME": str(self.home), **env},
                              cwd=self.base, timeout=60)

    def run(self, *args):
        return self.run_binary(self.binary, *args)

    def activity(self, topic, seq):
        return self.run("topic", "activity", "--store", self.store, "--bot", 42, "--topic", topic,
                        "--cursor", f"42/{topic}/{seq}", "--limit", 1, "--output", "json")

    def prepare(self, title, seal_cut=False, **park):
        for order, slug in enumerate(("demo", "other")):
            expect(self.run("topic", "create", "--store", self.store, "--bot", 42, "--topic",
                            f"topic:{slug}", "--title", title + slug, "--order", order,
                            "--profile", "local", "--target", "local", "--operation",
                            "noko.topic.create", "--write", "--expected", 0), 0, "create")
        page = expect(self.activity("topic:demo", 0), 0, "initial page")
        assert page["cursor"] == "42/topic:demo/1"
        if seal_cut:
            question = self.park(1, **park)
            code, bound = self.bind("t-a", 1, question, 0)
            assert code == 0 and bound["generation"] == "1", bound
            code, requested = self.handover("t-a")
            assert code == 0 and requested["requestId"], requested
            expect(self.run_binary(self.driver, "task", "seal", *self.scope(), "t-a",
                                   "--request-id", requested["requestId"], *self.write("seal", 1),
                                   RH_CRASH_POINT="task_after_commit"), 42, "seal committed before process loss")
            assert expect(self.activity("topic:demo", 1), 0, "seal left the cursor untouched")["events"] == []
            handover = None
        else:
            question, _, handover = self.sealed("t-a", 1, **park)
        code, result = self.lookup("t-a", handover)
        assert code == 0, result
        assert self.launches() == 0
        return question, result["handover"]["digest"]

    def permission_args(self, verb, pins, *extra, replace=None):
        question, digest = pins
        directory = self.store.stat()
        args = ["topic", "permission", verb, "--store", self.store, "--device", directory.st_dev,
                "--inode", directory.st_ino, "--bot", 42, "--topic", "topic:demo", "--task", "t-a",
                "--generation", 1, "--run-id", 1, "--question-id", question["id"],
                "--if-revision", question["revision"], "--digest", digest, "--profile", "local",
                "--target", "local", "--operation", f"noko.topic.permission.{verb}", "--write",
                "--expected", 1, *extra]
        for flag, value in (replace or {}).items():
            index = args.index(flag)
            if value is None:
                del args[index]
            else:
                args[index + 1] = value
        return args

    def permission(self, verb, pins, *extra, binary=None, replace=None, **env):
        return self.run_binary(binary or self.binary, *self.permission_args(verb, pins, *extra, replace=replace), **env)


def expect(result, wanted, step):
    print(f"{step}: exit {result.returncode}\n{result.stdout}{result.stderr}", flush=True)
    assert result.returncode == wanted, f"{step}: expected {wanted}, got {result.returncode}"
    if result.stdout.startswith("{"):
        return json.loads(result.stdout)


def late_cross_topic_answer(binary, driver, scratch):
    left = PermissionWorld(binary, scratch / "left", driver)
    right = PermissionWorld(binary, scratch / "right", driver)
    pins = left.prepare("left-only-")
    right.prepare("right-only-")
    expect(left.permission("publish", pins), 0, "published sealed permission")
    first = expect(left.activity("topic:demo", 1), 0, "page before disconnect")
    assert first == expect(left.activity("topic:demo", 1), 0, "replayed page")
    assert len(first["events"]) == 1 and first["cursor"] == "42/topic:demo/2"
    assert "right-only" not in json.dumps(first)
    assert first["events"][0]["permission"]["digest"] == pins[1]
    assert expect(left.activity("topic:other", 1), 0, "other topic")["events"] == []
    assert expect(right.activity("topic:demo", 1), 0, "other root")["events"] == []
    refutations(left, right, pins)
    expect(left.permission("answer", pins, "--option", "true", *left.grant()), 0, "guarded answer")
    assert left.launches() == 2 and right.launches() == 0
    assert_journal(left, True, dispatched=True)
    assert_resolution(left, pins, True)
    assert first == expect(left.activity("topic:demo", 1), 0, "request remains historical")


def refuse(result, code, label, exit_code=1):
    expect(result, exit_code, label)
    assert result.stdout == "" and result.stderr == f"noko: topic permission {code}\n", (label, result)


def refutations(left, right, pins):
    before = tree(left.store), tree(right.store)
    question, digest = pins
    changed_question = ("f" if question["id"][0] != "f" else "e") + question["id"][1:]
    for flag, value, why in (
        ("--bot", 43, "scope"), ("--topic", "topic:other", "scope"),
        ("--device", left.store.stat().st_dev + 1, "scope"),
        ("--inode", left.store.stat().st_ino + 1, "scope"),
        ("--store", right.store, "scope"), ("--task", "t-b", "scope"),
        ("--generation", 2, "scope"), ("--run-id", 2, "unavailable"),
        ("--question-id", changed_question, "scope"), ("--if-revision", 7, "usage"),
        ("--digest", ("e" if digest[0] != "e" else "f") + digest[1:], "scope"),
        ("--expected", 2, "stale"), ("--option", "yes", "usage"),
        ("--write", None, "usage"), ("--operation", "noko.topic.permission.recover", "usage"),
        ("--home", right.home, "stale"),
    ):
        refuse(left.permission("answer", pins, "--option", "false", *left.grant(),
                               replace={flag: value}), why, f"refuse changed {flag}", 2 if why == "usage" else 1)
    with (left.store / "owner.lock").open("rb") as owner:
        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        refuse(left.permission("answer", pins, "--option", "false", *left.grant()), "busy", "busy owner")
    expect(left.run("topic", "activity", "--store", left.store, "--bot", 42, "--topic", "topic:demo",
                    "--cursor", "42/topic:other/1", "--limit", 1), 2, "crossed read cursor")
    assert (tree(left.store), tree(right.store)) == before
    assert left.launches() == right.launches() == 0


def journal_rows(world):
    path, = (world.store / name for name in world.journals())
    return journal.decode(path.read_bytes())


def assert_journal(world, chosen, dispatched, recovered=False):
    rows = journal_rows(world)
    assert graphql.one_answer(rows, chosen), rows
    park, = (row for row in rows if row["op"] == "park")
    original = park["key"]
    ticket = journal.ticket(original)
    live = original
    replacements = matching = 0
    for row in rows:
        if row["op"] == "recover":
            for key in row["issued"]:
                if journal.ticket(key) == ticket:
                    assert len(row["issued"]) == 1 and key.attempt > live.attempt and matching == 0
                    live = key
                    replacements += 1
        if row["op"] == "dispatch" and journal.ticket(row["key"]) == ticket:
            assert row["key"] == live
            matching += 1
    assert matching == int(dispatched) and replacements == int(recovered), rows
    if dispatched:
        assert graphql.prompts(world) == [graphql.text(chosen), "right"]
        joined = json.dumps([f"{graphql.text(chosen)}-out", "right-out"], separators=(",", ":"))
        assert rows[-1]["sink"] == journal.ref_of(joined), rows[-1]
    else:
        assert world.launches() == 0


def assert_resolution(world, pins, chosen, after=2):
    page = expect(world.activity("topic:demo", after), 0, "resolved activity")
    row, = page["events"]
    detail = row["permission"]
    assert row["kind"] == "permission_resolved" and row["sequence"] == after + 1
    assert detail["answer"] is chosen and detail["question_id"] == pins[0]["id"] and detail["digest"] == pins[1]
    assert expect(world.activity("topic:demo", after + 1), 0, "last cursor")["events"] == []


def crash_cases(binary, driver, scratch):
    for cut in range(1, 8):
        world = PermissionWorld(binary, scratch / f"image-cut-{cut}", driver)
        pins = world.prepare(f"cut-{cut}-", seal_cut=(cut == 5))
        expect(world.permission("publish", pins, binary=driver, NOKO_TOPIC_PERMISSION_CUT=str(cut)), 87,
               f"publication cut {cut}")
        before = expect(world.activity("topic:demo", 1), 0, "request after reopen")
        assert len(before["events"]) == int(cut >= 5)
        assert expect(world.permission("publish", pins), 0, "retry publish") == {"sequence": 2}
        request = expect(world.activity("topic:demo", 1), 0, "reloaded single request")
        detail = request["events"][0]["permission"]
        assert detail["options"] == [True, False] and detail["prompt"] == "Publish result?"
        assert detail["question_id"] == pins[0]["id"] and detail["digest"] == pins[1]
        receipt = world.store / "h-0000000000000001" / "receipt"
        before_answer = receipt.read_bytes()
        expect(world.permission("answer", pins, "--option", "false", *world.grant(), binary=driver,
                                RH_CRASH_POINT="after_answer"), 42, "cut after committed answer")
        assert_journal(world, False, dispatched=False)
        for option in ("true", "false"):
            refuse(world.permission("answer", pins, "--option", option, *world.grant()), "duplicate", "answer retry")
        if cut == 1:
            # The confirmed receipt must cover the Answer on disk. A valid
            # earlier receipt cannot turn the selected journal into consent.
            after_answer = receipt.read_bytes()
            receipt.write_bytes(before_answer)
            stale = tree(world.store)
            refuse(world.permission("recover", pins, *world.grant()), "unavailable", "journal ahead of receipt")
            assert tree(world.store) == stale and world.launches() == 0
            receipt.write_bytes(after_answer)
            expect(world.permission("recover", pins, *world.grant()), 0, "direct guarded recovery")
        else:
            expect(world.permission("publish", pins, binary=driver, NOKO_TOPIC_PERMISSION_CUT=str(cut)), 87,
                   f"resolution repair cut {cut}")
            page = expect(world.activity("topic:demo", 2), 0, "resolution after reopen")
            assert len(page["events"]) == int(cut >= 5)
            assert expect(world.permission("publish", pins), 0, "repair by publish") == {"sequence": 2}
            expect(world.permission("recover", pins, *world.grant()), 0, "guarded recovery")
        refuse(world.permission("recover", pins, *world.grant()), "duplicate", "recovery retry")
        assert_journal(world, False, dispatched=True, recovered=True)
        assert_resolution(world, pins, False)

    # Cover the first resolution barrier separately from directly recovering
    # with an empty projection.
    world = PermissionWorld(binary, scratch / "resolution-first", driver)
    pins = world.prepare("first-resolution-")
    expect(world.permission("publish", pins), 0, "publish")
    expect(world.permission("answer", pins, "--option", "true", *world.grant(), binary=driver,
                            NOKO_TOPIC_PERMISSION_CUT="1"), 87, "first resolution cut after normal answer")
    assert_journal(world, True, dispatched=True)
    assert expect(world.activity("topic:demo", 2), 0, "before retry")["events"] == []
    expect(world.permission("publish", pins), 0, "repair first cut")
    assert_resolution(world, pins, True)


def race_cases(binary, driver, scratch):
    for verb in ("answer", "recover"):
        world = PermissionWorld(binary, scratch / f"race-{verb}", driver)
        pins = world.prepare(f"race-{verb}-")
        expect(world.permission("publish", pins), 0, "publish race request")
        if verb == "recover":
            expect(world.permission("answer", pins, "--option", "true", *world.grant(), binary=driver,
                                    RH_CRASH_POINT="after_answer"), 42, "committed answer before recovery race")
        world.script(true={"prompt": "true", "action": "gate", "key": "G", "text": "true-out"})
        option = ("--option", "true") if verb == "answer" else ()
        args = world.permission_args(verb, pins, *option, *world.grant())
        owner = subprocess.Popen([str(binary), *map(str, args)], cwd=world.base, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env={"PATH": "/usr/bin:/bin", "HOME": str(world.home)})

        def contend():
            refuse(world.permission(verb, pins, *option, *world.grant()), "busy", f"contending {verb}")
            page = expect(world.activity("topic:demo", 1), 0, "activity during guarded execution")
            assert page["events"][0]["kind"] == "permission_requested"

        behind_gate(owner, world.home, contend)
        assert owner.returncode == 0
        assert_journal(world, True, dispatched=True, recovered=(verb == "recover"))
        assert_resolution(world, pins, True)


def repair_and_refusal_cases(binary, driver, scratch):
    world = PermissionWorld(binary, scratch / "external", driver)
    pins = world.prepare("external-")
    expect(world.permission("publish", pins), 0, "publish before GraphQL")
    grant = SimpleNamespace(w=world, task="t-a", generation=1, rid=1, q=pins[0])
    status, response = graphql.serve(world, graphql.Grant.tail(grant), graphql.DOCUMENT,
                                     graphql.Grant.variables(grant, True),
                                     env={"PATH": "/usr/bin:/bin", "HOME": str(world.home)})
    assert status == 200 and response["data"]["answerTask"] == dict(graphql.SUCCESS, taskId="t-a"), response
    expect(world.run("topic", "rename", "--store", world.store, "--bot", 42, "--topic", "topic:demo",
                     "--profile", "local", "--target", "local", "--operation", "noko.topic.rename",
                     "--title", "historical", "--write", "--expected", 1), 0, "edit policy before historical repair")
    expect(world.permission("publish", pins), 0, "repair external guarded answer under its original policy pin")
    assert_journal(world, True, dispatched=True)
    assert_resolution(world, pins, True, after=3)

    world = PermissionWorld(binary, scratch / "cancel", driver)
    pins = world.prepare("cancel-")
    expect(world.permission("publish", pins), 0, "publish before cancel")
    world.cancel(1)
    refuse(world.permission("answer", pins, "--option", "true", *world.grant()), "cancelled", "cancel won")
    assert all(not row["op"].startswith("answer_") for row in journal_rows(world))
    assert expect(world.activity("topic:demo", 2), 0, "no cancellation resolution")["events"] == []
    assert world.launches() == 0

    successor = world.park(2)
    code, bound = world.bind("t-a", 2, successor, 1)
    assert code == 0 and bound["generation"] == "2", bound
    refuse(world.permission("answer", pins, "--option", "true", *world.grant()), "superseded", "old source fence")

    world = PermissionWorld(binary, scratch / "expiry", driver)
    pins = world.prepare("expiry-")
    expect(world.permission("publish", pins), 0, "publish before expiry")
    before = tree(world.store)
    refuse(world.permission("answer", pins, "--option", "true", *world.grant(), binary=driver,
                            RH_FAKE_NOW="exact", RH_STORE=str(world.store), RH_RUN_ID="1"),
           "expired", "exact deadline")
    assert tree(world.store) == before and world.launches() == 0
    receipt = world.store / "h-0000000000000001" / "receipt"
    original = receipt.read_bytes()
    receipt.write_bytes(b"\x00" + original[1:])
    corrupted = tree(world.store)
    refuse(world.permission("answer", pins, "--option", "true", *world.grant()),
           "unavailable", "corrupted receipt")
    assert tree(world.store) == corrupted and world.launches() == 0
    receipt.write_bytes(original)

    world = PermissionWorld(binary, scratch / "presence", driver)
    pins = world.prepare("presence-", decl="screen", prompt="Confirm screen access?")
    refuse(world.permission("publish", pins), "scope", "presence cannot publish")
    assert world.launches() == 0

    world = PermissionWorld(binary, scratch / "policy", driver)
    pins = world.prepare("policy-")
    expect(world.permission("publish", pins), 0, "publish before policy edit")
    for revision, verb in enumerate(("pause", "resume"), 1):
        expect(world.run("topic", verb, "--store", world.store, "--bot", 42, "--topic", "topic:demo",
                         "--profile", "local", "--target", "local", "--operation", f"noko.topic.{verb}",
                         "--write", "--expected", revision), 0, f"policy {verb}")
        refuse(world.permission("answer", pins, "--option", "true", *world.grant()), "stale", "old policy grant")
    assert world.launches() == 0


if __name__ == "__main__":
    binary, driver, scratch = map(Path, sys.argv[1:])
    late_cross_topic_answer(binary, driver, scratch)
    crash_cases(binary, driver, scratch)
    race_cases(binary, driver, scratch)
    repair_and_refusal_cases(binary, driver, scratch)
    print("topic permission checks ok")
