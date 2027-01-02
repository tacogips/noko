"""Policy changes at event-controlled research admission boundaries."""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess

MARKER = "unique policy publication marker"
POLICY_ERROR = "noko: research topic is not available"
PLAN2 = "Inspect the second cache log"


def topic_args(r, topic, owner="7"):
    return ["--store", str(r.env.root / "topics"), "--bot", owner, "--topic", "topic:" + topic]


def view(r, topic, owner="7"):
    result = r.run("topic", "show", *topic_args(r, topic, owner), "--output", "json")
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def edit(r, topic, action):
    before = view(r, topic)
    result = r.run("topic", action, *topic_args(r, topic), "--profile", "local", "--target", "local",
                   "--operation", f"noko.topic.{action}", "--write", "--expected", str(before["revision"]))
    assert result.returncode == 0, result.stderr
    after = view(r, topic)
    assert after["revision"] == before["revision"] + 1, (before, after)
    assert after["lifecycle"] == {"pause": "paused", "resume": "active"}[action], after


def install_image(r, module, owner, present):
    alternate = r.env.root / "alternate"
    alternate.mkdir(mode=0o700)
    (alternate / "topics").mkdir(mode=0o700)
    result = subprocess.run([str(module.SEED), "policy-image", str(alternate), owner, present],
                            env=r.env.variables(), timeout=60, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    original = r.env.root / "topics" / "topics.img"
    saved = alternate / "original.img"
    shutil.copy2(original, saved)
    os.replace(alternate / "topics" / "topics.img", original)
    return saved


@contextmanager
def change(r, module, topic, operation, saved):
    if operation == "busy":
        fd = os.open(r.env.root / "topics", os.O_RDONLY | os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held = r.run("topic", "show", *topic_args(r, topic), "--output", "json")
            assert held.returncode == 1 and held.stdout == "" and "topic store is locked" in held.stderr, held.stderr
            yield
        finally:
            os.close(fd)
        return
    if operation in ("wrong-owner", "missing"):
        owner = "8" if operation == "wrong-owner" else "7"
        install_image(r, module, owner, "present" if operation == "wrong-owner" else "absent")
        refused = r.run("topic", "show", *topic_args(r, topic), "--output", "json")
        assert refused.returncode == 1 and refused.stdout == "", refused
        observed = view(r, "general" if owner == "8" else "ops", owner)
        assert observed["lifecycle"] == "active" and observed["revision"] == 1, observed
    elif operation == "restore":
        os.replace(saved, r.env.root / "topics" / "topics.img")
        observed = view(r, topic)
        assert observed["lifecycle"] == "active" and observed["revision"] == 1, observed
    elif operation == "replace":
        before = view(r, topic)
        directory = r.env.root / "topics"
        old = directory.with_name("topics-before-replacement")
        directory.rename(old)
        shutil.copytree(old, directory)
        assert directory.stat().st_ino != old.stat().st_ino and view(r, topic) == before
    elif operation == "aba":
        edit(r, topic, "pause")
        edit(r, topic, "resume")
    else:
        edit(r, topic, operation)
    yield


def cases(mesh):
    def exercise(module, binary, label, case, cut, topic="general", operation="pause",
                 continuing=False, success=False, cancelled=False, question="evidence", pre_pause=False,
                 chosen="ops", seed=None, expected=None, pre_absent=False, two_drones=False):
        r = mesh.Research(module, binary, case.lower())
        if seed:
            seeded = r.env.seed("policy", seed)
            if seed == "task":
                expected = [(f"item:{int(seeded):020}", "taskneedle general")]
        saved = install_image(r, module, "7", "absent") if pre_absent else None
        if pre_pause:
            edit(r, "general", "pause")
        args = ["research", "ask", question, "--topic", chosen, "--output", "json"]
        # Establish the exact prompt using the same immutable fixture sources.
        r.script([], {"action": "reply", "text": mesh.final_answer("warmup")})
        warmup = r.run(*args)
        assert warmup.returncode == 0, warmup.stderr
        ref = json.loads(warmup.stdout)["thread_ref"] if continuing else ""
        if ref:
            args += ["--thread", ref]
        before = r.env.rows()
        receipts = r.env.receipts()
        shown = r.run("research", "show", ref, "--output", "json").stdout if ref else None
        started = mesh.launches_of(r.agent_home)
        prompt = started[-1]["prompt"]
        snippets = module.sent_request(started[-1]["stdin"])["snippets"]
        if seed == "cap":
            text = "# budgetedge\n\n" + "budgetedge " * 3200 + "end"
            expected = [("note:00000000000000000008", text[:32768])]
        if expected is not None:
            assert sorted((item["doc_key"], item["text"]) for item in snippets) == sorted(expected), snippets
        elif question == "evidence":
            assert any(s["doc_key"] == "note:00000000000000000001" and
                       "general evidence note" in s["text"] for s in snippets), snippets
        else:
            assert not snippets, snippets
        prompts = [prompt, mesh.PLAN, prompt.replace('"drone_outputs":[]',
                   '"drone_outputs":' + json.dumps([mesh.FINDINGS]))]
        answers = [mesh.drone_request(), mesh.FINDINGS, mesh.final_answer(MARKER)]
        if cut == 0:
            prompts, answers = prompts[:1], answers[2:]
        if cut >= 4 or two_drones:
            prompts += [PLAN2, prompt.replace('"drone_outputs":[]',
                        '"drone_outputs":' + json.dumps([mesh.FINDINGS, "second findings"], separators=(",", ":")))]
            answers[2:] = [mesh.drone_request(PLAN2), "second findings", mesh.final_answer(MARKER)]
        index = max(0, cut - 1)
        rules = [dict(prompt=p, text=a, action="gate" if i == index else "reply", key="policy")
                 for i, (p, a) in enumerate(zip(prompts, answers))]
        r.script(rules, {"action": "exit", "code": 93})
        child = subprocess.Popen([str(binary), *args], env=r.env.variables(), cwd=r.env.root / "home",
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        release = r.agent_home / "release-policy"
        tag = f"{case} {label}"
        try:
            assert mesh.wait(lambda: (r.agent_home / "launch-policy").exists() or child.poll() is not None)
            assert (r.agent_home / "launch-policy").exists(), child.communicate(timeout=mesh.LIMIT)
            assert mesh.launches_of(r.agent_home)[len(started)]["prompt"] == prompt
            with change(r, module, topic, operation, saved):
                if cancelled:
                    child.send_signal(signal.SIGINT)
                else:
                    release.touch()
                out, err = child.communicate(timeout=mesh.LIMIT)
            launches = mesh.launches_of(r.agent_home)[len(started):]
            actual = [row["prompt"] for row in launches]
            expected_launches = prompts if success else prompts[:index + 1]
            actual_order = [prompts.index(prompt) if prompt in prompts else "unknown" for prompt in actual]
            mesh.check(actual == expected_launches, f"{tag} launch prefix",
                       f"expected {list(range(len(expected_launches)))}, got {actual_order}")
            drone_states = [row[1] for row in mesh.drone_rows(r.store)]
            expected_states = [6 if cancelled and p == prompts[index] else 3
                               for p in expected_launches if p in (mesh.PLAN, PLAN2)]
            mesh.check(drone_states == expected_states, f"{tag} drone settlement", drone_states)
            if success:
                assert child.returncode == 0, err
                reply = json.loads(out)
                assert reply["answer_markdown"] == MARKER, reply
                opened = r.run("research", "show", reply["thread_ref"], "--output", "json")
                turns = json.loads(opened.stdout)["turns"]
                tail = turns[-(2 + len(reply["drone_refs"])):]
                assert [(t["role"], t["drone_id"]) for t in tail] == (
                    [("User", None)] + [("DroneRef", d) for d in reply["drone_refs"]] + [("Bot", None)]), tail
                assert tail[0]["text"] == question and tail[-1]["text"] == MARKER, tail
            else:
                diagnostic = err.splitlines()[-1:]
                correct = diagnostic == ["noko: cancelled" if cancelled else POLICY_ERROR]
                mesh.check(child.returncode == 1 and out == "" and correct and MARKER not in err,
                           f"{tag} refusal", (child.returncode, out, err))
                mesh.check(r.env.rows() == before, f"{tag} domain unchanged")
                if ref:
                    opened = r.run("research", "show", ref, "--output", "json")
                    mesh.check(opened.returncode == 0 and opened.stdout == shown, f"{tag} reopened transcript")
                after = r.env.receipts()
                digest = ("sha256-v1:" + hashlib.sha256(
                    "\0".join(("ask", question, "topic:" + chosen, ref)).encode()).hexdigest()).encode()
                mesh.check(len(after) == len(receipts) + 1 and after[:-1] == receipts and
                           after[-1][1:5] == (7, 0, digest, 3), f"{tag} failed receipt", after)
            mesh.check(all(mesh.gone(row["pid"]) for row in launches), f"{tag} children joined")
        finally:
            release.touch()
            mesh.owned.reap([child], grace=0.0)
            mesh.close_fixtures(r.agent_home)

    def case(name, cut, **options):
        return lambda module, binary, label: exercise(module, binary, label, name, cut, **options)

    return {
        "P1": case("P1", 0),
        "P2": case("P2", 1),
        "P3": case("P3", 2),
        "P4": case("P4", 3, continuing=True),
        "P5": case("P5", 1, topic="ops"),
        "P6": case("P6", 2, topic="ops", continuing=True),
        "P7": case("P7", 3, topic="ops"),
        "P8": case("P8", 1, topic="foreign", success=True),
        "P9": case("P9", 2, topic="foreign", success=True, continuing=True),
        "P10": case("P10", 3, topic="foreign", success=True),
        "P11": case("P11", 0, operation="aba"),
        "P12": case("P12", 3, topic="ops", operation="aba"),
        "P13": case("P13", 0, operation="replace"),
        "P14": case("P14", 4),
        "P15": case("P15", 5, topic="ops"),
        "P16": case("P16", 2, cancelled=True),
        "P17": case("P17", 0, cancelled=True),
        "P18": case("P18", 0, success=True, question="unmatchedquery"),
        "P19": case("P19", 0, success=True, pre_pause=True, operation="resume",
                    expected=[("item:00000000000000000004", "ops evidence task"),
                              ("note:00000000000000000002", "# ops evidence note"),
                              ("note:00000000000000000004", "# ops evidence chat")]),
        "P20": case("P20", 0, chosen="general"),
        "P21": case("P21", 0, success=True, pre_absent=True, question="unmatchedquery", operation="restore"),
        "P22": case("P22", 0, operation="missing"),
        "P23": case("P23", 0, operation="wrong-owner"),
        "P24": case("P24", 0, operation="busy"),
        "P25": case("P25", 0, seed="note", question="noteneedle",
                    expected=[("note:00000000000000000008", "# noteneedle general")]),
        "P26": case("P26", 0, seed="task", question="taskneedle"),
        "P27": case("P27", 0, seed="chat", question="chatneedle",
                    expected=[("note:00000000000000000008", "# chatneedle general")]),
        "P28": case("P28", 0, seed="cap", question="budgetedge", success=True),
        "P29": case("P29", 5, topic="foreign", success=True),
        "P30": case("P30", 0, success=True, question="ops",
                    expected=[("item:00000000000000000004", "ops evidence task"),
                              ("note:00000000000000000002", "# ops evidence note"),
                              ("note:00000000000000000004", "# ops evidence chat")]),
        "P31": case("P31", 3, two_drones=True, continuing=True),
        "P32": case("P32", 0, topic="ops"),
    }
