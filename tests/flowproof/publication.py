"""Collect one publication trace with prepared Darwin fixture executables."""
import argparse
import base64
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import stat
import struct
import subprocess
import sys
import tempfile
from threading import Event
import time

from publication_fixtures import (BATCH, DRAFT, DRAFT_NOW, UPDATE, WRIKE, Draft, Resend, Wrike,
                                  confirmation, draft_issued, draft_sample, load)

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import native_tests

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "catalog"))
from fixture_fds import fd_env

IDS = {"A": 101, "B": 202}
GMAIL_TEST = "main.gmail_draft_loopback_workflow"
DRAFT_APPLIED = b"GMAIL_DRAFT_WORKFLOW_NOW_APPLIED"
DRAFT_CONSUME = b"GMAIL_DRAFT_WORKFLOW_CONSUME_NOW"
DRAFT_EXIT = b"GMAIL_DRAFT_WORKFLOW_EXIT"
DRAFT_CLOCK_MARKERS = (DRAFT_NOW.encode(), DRAFT_CONSUME)
SOURCE = "tests/flowproof/publication.qnt"
LOOPBACK = """(version 1) (allow default) (deny network*)
(allow network-bind (local tcp "localhost:*"))
(allow network-inbound (local tcp "localhost:*"))
(allow network-outbound (remote tcp "localhost:*"))
(deny mach-lookup (global-name "com.apple.mDNSResponder"))
(deny mach-lookup (global-name "com.apple.mDNSResponderHelper"))
(deny mach-lookup (global-name "com.apple.networkd"))"""
INPUT_FIELDS = {"op", "family", "contender", "seconds", "confirmation", "reply", "barrier", "reader", "isolatedStatus"}
INIT = dict(op="init", family="", contender="", seconds=0, confirmation="", reply="", barrier="", reader="", isolatedStatus=False)


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def unique(pairs):
    value = {}
    for key, field in pairs:
        require(key not in value, f"duplicate JSON key {key}")
        value[key] = field
    return value


def load_inputs(path, data):
    doc = json.loads(data, object_pairs_hook=unique)
    require(set(doc) == {"#meta", "vars", "states"} and sorted(doc["vars"]) == ["answer", "inp", "st"], "ITF envelope")
    require(doc["#meta"]["source"].split("::")[0].split(" ")[0] == SOURCE, "ITF source")
    require(1 <= len(doc["states"]) <= 61, "ITF state count")
    rows = []
    family = ""
    for index, state in enumerate(doc["states"]):
        try:
            require(set(state) == {"#meta", "inp", "st", "answer"} and state["#meta"] == {"index": index}, "row envelope")
            row = state["inp"].copy()
            require(set(row) == INPUT_FIELDS, "input fields")
            seconds = row["seconds"]
            require(type(seconds) is dict and set(seconds) == {"#bigint"} and seconds["#bigint"] in
                    ("-1", "0", "299", "300"), "inp.seconds")
            row["seconds"] = int(seconds["#bigint"])
            require(type(row["isolatedStatus"]) is bool, "inp.isolatedStatus")
            for field in INPUT_FIELDS - {"seconds", "isolatedStatus"}:
                require(type(row[field]) is str, "inp." + field)
            op = row["op"]
            if index == 0:
                require(row == INIT, "initial input")
            elif op == "approve":
                require(not family and row["family"] in (WRIKE, BATCH, UPDATE, DRAFT), "inp.family")
                family = row["family"]
                allowed_reader = {WRIKE: ("", "correlated"), UPDATE: ("original", "changed")}.get(family, ("",))
                require(row["reader"] in allowed_reader, "inp.reader")
                require(row == dict(INIT, op=op, family=family, reader=row["reader"]), "approval input")
            else:
                require(bool(family), "action before approval")
                if op in ("attempt", "resume", "race_claim"):
                    require(row["contender"] in IDS and row["confirmation"] in ("exact", "foreign"), "invocation authority")
                    scripts = {
                        WRIKE: {("", "after_claim"), ("matching_200", "after_receipt"), ("matching_200", ""),
                                ("pending_202", ""), ("dropped", "")},
                        BATCH: {("full_202", "after_result_sync"), ("full_202", "after_receipt_commit:2"),
                                ("full_202", ""), ("partial_202", "")},
                        UPDATE: {("matching_200", "")},
                        DRAFT: {("", "draft_dial"), ("draft_created", "")},
                    }
                    require((row["reply"], row["barrier"]) in scripts[family] | {("", ""), ("", "after_receipt_commit:1")},
                            "inp.reply or inp.barrier")
                    require(row["reader"] in (("", "original", "changed") if family == UPDATE else ("",)), "inp.reader")
                    require(row["family"] == "" and not row["isolatedStatus"], "invocation input")
                    if op == "race_claim":
                        require(family in (WRIKE, BATCH) and row == dict(
                            INIT, op=op, contender=row["contender"], confirmation="exact",
                            reply="matching_200" if family == WRIKE else "full_202"), "race claim input")
                elif op == "race_ready":
                    require(family in (WRIKE, BATCH) and row == dict(INIT, op=op, confirmation="exact"), "race input")
                elif op == "family_status":
                    require(row == dict(INIT, op=op, seconds=row["seconds"], isolatedStatus=row["isolatedStatus"])
                            and (not row["isolatedStatus"] or family == DRAFT and row["seconds"] != 0), "status input")
                elif op in ("workflow_status", "restart"):
                    require(row["contender"] in IDS and row == dict(INIT, op=op, contender=row["contender"]), "journal input")
                elif op == "reconcile":
                    require(family == WRIKE and row["reply"] in ("unique_match", "absent") and
                            row == dict(INIT, op=op, reader="correlated", reply=row["reply"]), "reconciliation input")
                else:
                    raise ValueError("inp.op")
            rows.append(row)
        except (TypeError, ValueError, KeyError) as error:
            raise ValueError(f"{path} step {index} {error}") from error
    return rows


def empty_key():
    return dict(owner="", ordinal=0, serial="", wave=0, item=0)


def empty_journal():
    return dict(started=False, literalReceipt=False, followingReceipt=False, activeKey=empty_key(), staged=False,
                receiptKey=empty_key(), disposition="", nativeOutput="", outputFirst="", outputSecond="",
                cause="", uncertainKey=empty_key(), sink="", adapter="")


def empty_evidence():
    return dict(familyState="", firstId="", secondId="", slots=0)


def answer(code=-1, decision=""):
    return dict(exitCode=code, decision=decision, statusExit=-1, **empty_evidence())


def evidence(value, family):
    if family == DRAFT:
        state, ids = value["status"], [value["draftId"]] if "draftId" in value else []
    else:
        state, ids = value["state"], value.get("ids", [value["id"]] if "id" in value else [])
    require(type(state) is str and type(ids) is list and len(ids) <= 2 and all(type(x) is str for x in ids),
            "family ID slots")
    return dict(familyState=state, firstId=ids[0] if ids else "", secondId=ids[1] if len(ids) == 2 else "", slots=len(ids))


def native_evidence(value, family):
    if family == DRAFT:
        require(type(value) is dict and value.get("ok") is True and type(value.get("data")) is dict
                and set(value["data"]) == {"id", "status"}, "Gmail native success envelope")
        value = {"status": value["data"]["status"], "draftId": value["data"]["id"]}
    return evidence(value, family)


def record_ref(body):
    return {"size": str(len(body)), "hash": hashlib.sha256(body).hexdigest()}


def blob_name(view, key, ref):
    # runhost.result_hash_input binds each blob to the run and full ticket,
    # even when two recorded results contain identical bytes.
    rid = int(view["id"])
    identity = struct.pack("<Q", rid) + bytes.fromhex(view["definition"] + view["policy"])
    ticket = struct.pack("<QIIIIQI", rid, *map(int, key), int(ref["size"]))
    return "r-" + hashlib.sha256(identity + ticket + bytes.fromhex(ref["hash"])).hexdigest()


def literal_ref(plan, step, expected, ref):
    node_id = plan["steps"][step]["nodeId"]
    node, = [node for node in plan["nodes"] if node["id"] == node_id]
    require(node["kind"] == "literal", f"saved step {step} is not a literal")
    body = node["text"].encode()
    require(body == expected and ref == record_ref(body),
            f"literal step {step} does not match its saved source and receipt")


def check_ref(view, key, ref, blobs):
    require(type(ref) is dict and set(ref) == {"hash", "size"}, "output reference")
    name = blob_name(view, key, ref)
    require(name in blobs and record_ref(blobs[name]) == ref,
            "committed receipt does not name an exact result blob")
    return name, blobs[name]


def read_regular(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_nlink == 1,
            f"non-private evidence {path.name}")
    return path.read_bytes()


def draft_marker(lines, prefix):
    matches = [(index, line) for index, line in enumerate(lines) if prefix in line]
    require(len(matches) <= 1, f"duplicate Gmail invocation marker {prefix.decode()}")
    if not matches:
        return None
    index, line = matches[0]
    digits = rb"[01]" if prefix == DRAFT_EXIT else rb"[1-9][0-9]{0,18}"
    match = re.fullmatch(re.escape(prefix) + rb"=(" + digits + rb")", line)
    require(match is not None and index < len(lines) - 1,
            f"malformed Gmail invocation marker {prefix.decode()}")
    return index, int(match[1])


def race_journal(image, binding, source, rid, revision, chain):
    # The owner is stopped with its store lock held. Read the V1 command
    # journal's committed envelope and Dispatch key directly from the snapshot.
    header, seal = image[:144], image[-80:]
    require(1 <= revision <= 4096 and len(image) == 224 + (revision - 1) * 1088
            and header[:12] == b"NOKORUN1" + struct.pack("<HH", 4, 1088)
            and len(binding) == 232 and binding[:8] == b"NOKONAT1"
            and binding[8:16] == header[:8] and binding[16:18] == b"\x01\x00"
            and binding[18:120] == header[10:112]
            and hashlib.sha256(binding[8:120]).digest() == binding[120:152]
            and hashlib.sha256(binding[:200]).digest() == binding[200:]
            and struct.unpack_from("<Q", header, 12)[0] == rid
            and hashlib.sha256(source).digest() == header[20:52],
            "race journal header or binding differs from the saved source and run")
    digest = hashlib.sha256(header[:112]).digest()
    require(header[112:] == digest, "race journal header checksum")
    frames = image[144:-80]
    for offset in range(0, len(frames), 1088):
        frame = frames[offset:offset + 1088]
        digest = hashlib.sha256(digest + frame[:1056]).digest()
        require(frame[:14] == b"NOKOREC1" + struct.pack("<HHH", 1, 1042, 0) and frame[1056:] == digest,
                "race journal frame checksum or envelope")
    require(seal[:48] == b"NOKOEND1" + struct.pack("<Q", revision) + digest
            and seal[48:] == hashlib.sha256(seal[:48]).digest() and digest == chain,
            "race journal seal differs from the physical receipt")
    if revision == 1:
        return None
    body = frame[14:1056]
    ticket_run, serial, step, wave, item, attempt = struct.unpack_from("<QIIIIQ", body, 169)
    require(body[:72] == body[97:169] == header[12:84]
            and struct.unpack_from("<QQ", body, 72) == (revision - 1, revision)
            and body[96] == 1 and ticket_run == rid and serial > 0 and step == 1 and attempt > 0,
            "race journal head is not the contender's native Dispatch")
    return list(map(str, (serial, step, wave, item, attempt)))


class Replay:
    def __init__(self, stack, binaries, root):
        self.stack, self.binaries, self.root = stack, binaries, root
        self.family = ""
        self.f = None
        self.approved = self.correlated = self.race_ready = self.checked_family = False
        self.observed_schedule = self.refused_peer = self.exact_recovery = ""
        self.claim = dict(owner="", key=empty_key(), exact=False, seconds=0, cutAt="")
        self.claim_bytes = None
        self.status_evidence = empty_evidence()
        self.wire = dict(requests=0, method="", path="", owner="", reviewedBytes=False, draftPosts=0,
                         messageSends=0, previewGets=0, liveGets=0, reconciliationGets=0)
        self.serials, self.identities = {}, {}
        self.launches, self.staged_blobs = {}, {}
        self.stores = {}
        self.clock_probes = []
        self.journals = {owner: empty_journal() for owner in IDS}
        self.raw = {}
        self.logs = 0
        (self.root / "logs").mkdir(mode=0o700)

    def capture(self, child, label, *, draft_invocation=False):
        try:
            out, err = child.communicate(timeout=45)
        except subprocess.TimeoutExpired:
            child.kill()
            out, err = child.communicate()
            self.log(label, child.returncode, out, err)
            raise
        if self.family == DRAFT:
            self.f.lib.scrubbed(out + err)
        elif self.family == WRIKE:
            require(all(x not in out + err for x in (self.f.lib.TOKEN.encode(), b"wrike-fixture-reader")),
                    "Wrike credential reached process output")
        elif self.family in (BATCH, UPDATE):
            require(all(x.encode() not in out + err for x in (self.f.lib.API_KEY, "update-reader-key")),
                    "Resend credential reached process output")
        self.log(label, child.returncode, out, err)
        if not draft_invocation:
            require(not any(marker in out or marker in err for marker in DRAFT_CLOCK_MARKERS),
                    "Gmail time marker outside a draft invocation")
        return child.returncode, out, err

    def log(self, label, code, out, err):
        self.logs += 1
        path = self.root / "logs" / f"{self.logs:05}-{label}.log"
        path.write_bytes(out + b"\n--- stderr ---\n" + err + f"\nexit={code}\n".encode())

    def child(self, argv, env=None, fds=()):
        values = dict(self.f.env)
        for key in list(values):
            if key.startswith(("RH_", "GMAIL_DRAFT_", "NOKO_CATALOG_")) or key == "NOKO_WRIKE_TEST_CUT":
                del values[key]
        values.update(env or {})
        return subprocess.Popen([str(arg) for arg in argv], cwd=self.f.cwd, env=values, pass_fds=fds,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def call(self, label, args, env=None):
        require(DRAFT_NOW not in (env or {}), "Gmail invocation clock on a non-invocation path")
        with self.child([self.f.binary, *args], env) as child:
            return self.capture(child, label)

    def approve(self, inp):
        self.family = inp["family"]
        if self.family == WRIKE:
            root = self.root / "wrike"
            root.mkdir(mode=0o700)
            self.f = Wrike(self.stack, root, self.binaries.service, inp["reader"])
        elif self.family in (BATCH, UPDATE):
            self.f = Resend(self.stack, self.binaries.service, self.family, inp["reader"])
        else:
            lib = load("publication_legacy_draft", "tests/catalogparity/gmail_draft.py")
            peers = lib.gmail.Run(self.binaries.gmail_driver, self.binaries.noko, self.root / "draft")
            self.f = Draft(self.stack, peers, self.binaries, "journey")
        approval = self.f.approval
        require(re.fullmatch("[0-9a-f]{64}", approval["confirmation"]) is not None, "approval confirmation")
        if self.family == WRIKE:
            require(approval["expires"] == self.f.workflow.NOW + 300, "Wrike expiry")
        elif self.family in (BATCH, UPDATE):
            require(approval["expires_at"] == self.f.lib.NOW + 300, "Resend expiry")
        else:
            draft_issued(approval)
            require(re.fullmatch("[0-9a-f]{32}", approval["id"]) is not None, "Gmail approval ID")
            self.draft_app = self.f.case.intents.parent
            app_info = self.draft_app.lstat()
            require(self.draft_app.is_absolute() and self.draft_app.resolve().is_relative_to(self.root.resolve())
                    and stat.S_ISDIR(app_info.st_mode) and stat.S_IMODE(app_info.st_mode) == 0o700
                    and app_info.st_uid == os.geteuid(), "Gmail approval app is not private to the journey")
            self.draft_approval = approval.copy()
            self.draft_preview = self.draft_material()
            body = self.f.case.body(approval).lstat()
            self.draft_body_identity = (body.st_dev, body.st_ino)
            self.check_draft_material(unused=True)
            self.raw["draftApp"] = str(self.draft_app)
        self.raw["approval"] = approval
        if self.family in (WRIKE, BATCH):
            # owner.lock serializes the whole store, including different run
            # IDs. Each contender keeps its own store for the entire journey.
            peer_store = self.f.runs.with_name(self.f.runs.name + "-peer")
            peer_store.mkdir(mode=0o700)
            self.stores["B"] = peer_store
        self.approved = True
        requests = self.observe_wire("approve")
        self.correlated = self.family == WRIKE and bool(requests)
        if self.family == UPDATE and requests:
            self.observed_schedule = requests[0][3]
        self.status_evidence = self.family_status(0)[1]
        require(not self.observe_wire("status"), "approval status made provider requests")
        self.journal_views()
        return answer(0, "approved")

    def peer_requests(self):
        return self.f.observed_requests() if hasattr(self.f, "observed_requests") else list(self.f.requests)

    def observe_wire(self, phase, owner=""):
        ledger = self.peer_requests()
        seen = self.wire["requests"] + sum(self.wire[key] for key in ("previewGets", "liveGets", "reconciliationGets"))
        delta = ledger[seen:]
        require(seen <= len(ledger), "peer ledger regressed")
        self.raw.setdefault("wire", []).extend([dict(method=m, path=p, size=len(b), digest=record_ref(b)["hash"],
                                                     byteEqual=b == self.f.frozen, reader=r)
                                                for m, p, b, r in delta])
        for method, path, body, reader in delta:
            if method == "GET":
                if self.family == UPDATE:
                    require(reader in ("original", "changed"), "Resend update read lacked a schedule response")
                key = {"approve": "previewGets", "reconcile": "reconciliationGets"}.get(phase, "liveGets")
                self.wire[key] += 1
            else:
                self.wire["requests"] += 1
                self.wire.update(method=method, path=path, owner=owner, reviewedBytes=body == self.f.frozen)
                self.wire["draftPosts"] += int(method == "POST" and path == "/gmail/v1/users/me/drafts")
                self.wire["messageSends"] += int(method == "POST" and path == "/gmail/v1/users/me/messages/send")
        return delta

    def family_status(self, seconds, reconcile=False):
        code, out, err = self.call("family-status", self.f.status_args(reconcile), self.f.clock(seconds))
        require(code in (0, 3, 4), f"family status exit {code}")
        value = json.loads(out, object_pairs_hook=unique)
        if self.family == DRAFT:
            require(value["id"] == self.f.approval["id"] and value["operation"] == "draft_create" and
                    value["account"] == self.f.lib.ACCOUNT, "family status approval scope")
        self.raw.setdefault("familyStatus", []).append({"exit": code, "value": value})
        return code, evidence(value, self.family)

    def run_store(self, owner):
        return self.stores.get(owner, self.f.runs)

    def runner(self, inp, owner, gate=None):
        new = inp["op"] != "resume"
        verb = "run" if new else "resume"
        args = [verb, "--store", str(self.run_store(owner)), "--run-id", str(IDS[owner])]
        if new:
            args += ["--catalog-snapshot", self.f.snapshot]
        args += [str(arg) for arg in self.f.rights(inp["confirmation"] == "exact")]
        clock = (self.f.invocation_clock(inp["seconds"]) if self.family == DRAFT
                 else self.f.clock(inp["seconds"]))
        cut = self.f.cut(inp["barrier"])
        env = clock | cut
        fds = self.f.fds if new else ()
        if new:
            fd_env(env, fds)
        if gate is not None:
            env.update(gate.env())
            fds += gate.child_fds
        selected = args[args.index("--connector-confirm") + 1]
        offset = 0
        if clock and self.family != DRAFT:
            name, now = next(iter(clock.items()))
            offset = int(now) - int(self.f.clock(0)[name])
            require(offset == inp["seconds"], "workflow fixture clock differs from invocation offset")
        self.launches[owner] = dict(exact=selected == self.f.approval["confirmation"], seconds=offset, cut=cut)
        if self.family == DRAFT:
            argv, provider = self.f.runner(args)
            env.update(provider)
            require(env.get("GMAIL_DRAFT_WORKFLOW_ARGS") == "\n".join(args),
                    "Gmail runner changed its workflow arguments")
        else:
            argv = [self.f.binary, "workflow", *args]
        require(env.get(DRAFT_NOW) == clock.get(DRAFT_NOW) and (self.family == DRAFT or DRAFT_NOW not in env),
                "Gmail invocation clock escaped or was replaced")
        launch = dict(argv=list(map(str, argv)), workflowArgs=args, clock=clock, cut=cut, passFds=list(fds))
        launch["driver"] = {name: value for name, value in env.items() if name.startswith(("RH_", "NOKO_CATALOG_"))}
        self.raw.setdefault("launch", {})[owner] = launch
        self.logs += 1
        write_raw(self.root / "logs" / f"{self.logs:05}-launch-{owner}.log", launch)
        return self.child(argv, env, fds)

    def invocation_result(self, child, owner):
        code, out, err = self.capture(child, f"invoke-{owner}", draft_invocation=self.family == DRAFT)
        if self.family == DRAFT:
            log = (out + b"\n" + err).decode(errors="strict")
            starts = re.findall(r"\bTest #\d+ (\S+) changed state to Running\.", log)
            require(DRAFT_EXIT not in out, "Gmail embedded exit on stdout")
            embedded = draft_marker(err.split(b"\n"), DRAFT_EXIT)
            require(starts == [GMAIL_TEST], "Gmail runner did not start exactly the selected test")
            if code == 42:
                require(native_tests.results(log) == ([], []) and embedded is None, "Gmail cut unexpectedly completed")
            else:
                native_tests.clean([GMAIL_TEST], code, log)
                require(embedded is not None, "Gmail runner did not report exactly one embedded exit")
                code = embedded[1]
        require(code in (0, 1, 42), f"workflow exit {code}")
        self.raw.setdefault("invocation", {})[owner] = {"exit": code, "stdout": out.decode(), "stderr": err.decode()}
        return code

    def draft_invocation_receipt(self, inp):
        owner = inp["contender"]
        launches, invocations = self.raw["launch"], self.raw["invocation"]
        require(owner in IDS and set(launches) == set(invocations) == {owner},
                "Gmail invocation requires exactly the input contender")
        require("unsupportedClock" not in self.raw, "Gmail invocation contains unsupportedClock")
        launch, invocation = launches[owner], invocations[owner]
        approval = confirmation(self.draft_approval, inp["confirmation"] == "exact")
        snapshot = None if inp["op"] == "resume" else self.f.snapshot
        args = self.f.case.run_args(IDS[owner], approval, snapshot)
        require(launch["workflowArgs"] == args and launch["argv"] == [str(self.f.tester), "-tests:" + GMAIL_TEST],
                "Gmail invocation argv differs from selected run and approval")
        now = draft_sample(self.draft_approval, inp["seconds"])
        require(launch["clock"] == {DRAFT_NOW: str(now)}, "Gmail launch clock differs from invocation offset")
        require(not any(marker.decode() in invocation["stdout"] for marker in DRAFT_CLOCK_MARKERS),
                "Gmail time marker on stdout")
        lines = invocation["stderr"].encode().split(b"\n")
        applied = draft_marker(lines, DRAFT_APPLIED)
        consume = draft_marker(lines, DRAFT_CONSUME)
        embedded = draft_marker(lines, DRAFT_EXIT)
        require(sum(DRAFT_NOW.encode() in line for line in lines) == 1 and applied is not None and applied[1] == now,
                "missing or mismatched Gmail applied time")
        require(consume is None or (consume[0] > applied[0] and consume[1] == now),
                "out-of-order or mismatched Gmail consume time")
        require(embedded is None or embedded[0] > (consume or applied)[0],
                "Gmail time marker after embedded exit")
        return consume[1] if consume is not None else None

    def key(self, owner, raw):
        require(type(raw) is list and len(raw) == 5 and all(type(n) is str and n.isdecimal() for n in raw),
                f"journal{owner}.key shape")
        serial, step, wave, item, attempt = map(int, raw)
        require(serial > 0 and attempt > 0, f"journal{owner}.key zero identity")
        baseline = self.serials.setdefault(owner, raw)
        return dict(owner=owner, ordinal=step, serial="original-native" if raw == baseline else ":".join(raw),
                    wave=wave, item=item)

    def journal(self, owner):
        rid = IDS[owner]
        store = self.run_store(owner)
        command = ["workflow", "status", "--store", store, "--run-id", rid]
        code, out, err = self.call(f"journal-{owner}", command)
        base = store / f"h-{rid:016x}"
        journal = empty_journal()
        self.raw.setdefault("journal", {})[owner] = {"exit": code, "stderr": err.decode()}
        if not base.exists():
            require(code == 1, f"journal{owner}.missing exit {code}")
            self.raw["journal"][owner]["view"] = None
            return journal
        require(code == 0, f"journal{owner}.status exit {code}")
        view = json.loads(out, object_pairs_hook=unique)
        self.raw["journal"][owner]["view"] = view
        require(view["id"] == str(rid) and view["snapshot"] == self.f.snapshot, f"journal{owner}.snapshot or run ID")
        facts = base.stat()
        identity = [view["definition"], view["policy"], facts.st_dev, facts.st_ino]
        require(self.identities.setdefault(owner, identity) == identity, f"journal{owner}.identity changed")
        self.raw["journal"][owner]["physical"] = identity
        source = read_regular(base / "source")
        require(record_ref(source)["hash"] == view["planRevision"], f"journal{owner}.saved source digest")
        plan = json.loads(source, object_pairs_hook=unique)
        blobs = {file.name: read_regular(file) for file in sorted(base.glob("r-*"))}
        self.raw["journal"][owner]["blobs"] = {name: record_ref(blob) for name, blob in blobs.items()}
        journal["started"] = True
        named = set()
        native = None
        following = None
        for receipt in view["receipts"]:
            key = receipt["key"]
            output = receipt["output"]
            step = int(key[1])
            if step == 0:
                require(not journal["literalReceipt"] and receipt["disposition"] == "success",
                        f"journal{owner}.literalReceipt")
                literal_ref(plan, step, b"ready", output)
                journal["literalReceipt"] = True
            elif step == 1:
                require(native is None, f"journal{owner}.duplicate native receipt")
                native = receipt
                journal["receiptKey"] = self.key(owner, key)
                journal["disposition"] = receipt["disposition"]
                if receipt["disposition"] == "success":
                    name, body = check_ref(view, key, output, blobs)
                    named.add(name)
                    ev = native_evidence(json.loads(body, object_pairs_hook=unique), self.family)
                    journal.update(nativeOutput=ev["familyState"], outputFirst=ev["firstId"], outputSecond=ev["secondId"])
                else:
                    require(output is None, f"journal{owner}.non-success receipt exposes a result")
            elif step == 2 and self.family == DRAFT:
                require(not journal["followingReceipt"] and receipt["disposition"] == "success",
                        f"journal{owner}.followingReceipt")
                literal_ref(plan, step, self.f.lib.END.encode(), output)
                following = receipt
                journal["followingReceipt"] = True
            else:
                raise ValueError(f"journal{owner}.unexpected receipt step {step}")
        failures = view.get("stepFailures", [])
        terminal = view["terminal"]
        if native is not None and native["disposition"] == "failure" and native["failure"] == "failed":
            require(failures, f"journal{owner}.failed native receipt lacks public diagnostic")
        if failures:
            reason = "gmail_workflow_failed" if self.family == DRAFT else "service_workflow_failed"
            require(native is not None and native["disposition"] == "failure" and native["failure"] == "failed"
                    and terminal is not None and terminal["cause"] == "failed" and terminal["decisive"] == native["key"]
                    and failures == [{"key": native["key"], "result": {"reason": reason}}],
                    f"journal{owner}.unexpected native failure evidence")
            # Status reports fixed failure metadata separately, with a null
            # receipt output. The reported bytes still have a ticket-bound blob.
            matches = [(name, body) for name, body in blobs.items()
                       if name == blob_name(view, native["key"], record_ref(body))]
            require(len(matches) == 1, f"journal{owner}.failure diagnostic lacks its exact result blob")
            name, body = matches[0]
            require(json.loads(body, object_pairs_hook=unique) == failures[0]["result"],
                    f"journal{owner}.failure diagnostic differs from its result blob")
            named.add(name)
            journal["adapter"] = "Failed"
        if view["active"]:
            active, = view["active"]
            require(active["phase"] == "dispatched", f"journal{owner}.active phase")
            journal["activeKey"] = self.key(owner, active["key"])
        extras = blobs.keys() - named
        if extras:
            require(len(extras) == 1, f"journal{owner}.unexpected staged blob count")
            name, = extras
            body = blobs[name]
            if view["active"]:
                raw_key = active["key"]
                require(int(raw_key[1]) == 1 and name == blob_name(view, raw_key, record_ref(body)),
                        f"journal{owner}.staged blob does not belong to the dispatched key")
                require(self.staged_blobs.setdefault(owner, (raw_key, name, body)) == (raw_key, name, body),
                        f"journal{owner}.staged blob changed")
            else:
                # Recovery can leave the synced file behind. It still belongs
                # to the old ticket and has no committed output reference.
                require(native is not None and native["disposition"] == "uncertain" and native["output"] is None
                        and terminal is not None and terminal["cause"] == "ambiguous"
                        and terminal["sink"] is None and terminal["uncertain"] == [native["key"]]
                        and self.staged_blobs.get(owner) == (native["key"], name, body),
                        f"journal{owner}.unrecognized orphan result")
            staged = native_evidence(json.loads(body, object_pairs_hook=unique), self.family)
            require(self.family == BATCH and staged["familyState"] == "accepted_pending",
                    f"journal{owner}.unrecognized staged blob")
            self.raw["journal"][owner]["staged"] = staged
            journal["staged"] = True
        else:
            require(owner not in self.staged_blobs, f"journal{owner}.previously synced result disappeared")
        if terminal is not None:
            journal["cause"] = terminal["cause"]
            if terminal["uncertain"]:
                uncertain, = terminal["uncertain"]
                require(native is not None and uncertain == native["key"] and native["output"] is None,
                        f"journal{owner}.uncertain receipt identity")
                journal["uncertainKey"] = self.key(owner, uncertain)
            if terminal["sink"] is not None:
                if following is not None:
                    require(terminal["decisive"] == following["key"] and terminal["sink"] == following["output"],
                            f"journal{owner}.following literal sink identity")
                    journal["sink"] = "following_literal"
                else:
                    require(native and terminal["decisive"] == native["key"] and terminal["sink"] == native["output"],
                            f"journal{owner}.sink identity")
                    journal["sink"] = "native"
        result, data, error = self.call(f"result-{owner}", ["session", "result", rid, "--store", store])
        if journal["sink"] == "following_literal":
            require(result == 0 and not error and data == self.f.lib.END.encode() and record_ref(data) == terminal["sink"],
                    f"journal{owner}.result export")
        else:
            # The public export currently allows only a literal decisive sink
            # for native workflows. Connector bytes are read via receipt/blob.
            require(result == 1 and not data and error == b"noko session: error: result unavailable\n",
                    f"journal{owner}.unexpected public result export")
        self.raw["journal"][owner]["result"] = dict(exit=result, stdout=record_ref(data), stderr=error.decode())
        if self.family == WRIKE and journal["sink"] == "native":
            serial, step, _, _, _ = map(int, native["key"])
            self.raw["wrikeCommit"] = dict(
                app=str(self.f.cli.root), id=self.f.approval["id"], confirmation=self.f.approval["confirmation"],
                source=view["planRevision"], snapshot=view["snapshot"], instance=view["planInstance"],
                policy=view["policy"], device=str(facts.st_dev), inode=str(facts.st_ino), run=str(rid),
                step=step, serial=serial, state=journal["nativeOutput"], task=journal["outputFirst"])
        if journal["cause"] == "succeeded":
            require(journal["disposition"] == "success" and journal["sink"], f"journal{owner}.success lacks native result")
            journal["adapter"] = "Ok"
        if journal["cause"] == "cancelled" and journal["disposition"] == "unlaunched":
            journal["adapter"] = "Stopped"
        if journal["cause"] == self.journals[owner]["cause"]:
            journal["adapter"] = self.journals[owner]["adapter"] or journal["adapter"]
        return journal

    def journal_views(self):
        for owner in IDS:
            self.journals[owner] = self.journal(owner)

    def observe_claim(self, owner, cut, consume_now=None):
        marker = self.f.claim
        exists = os.path.lexists(marker)
        if self.family == DRAFT:
            require((consume_now is not None) == (exists and self.claim_bytes is None),
                    "Gmail consume time must accompany exactly the first physical claim")
        if not exists:
            require(self.claim_bytes is None, "claim disappeared")
            return
        data = read_regular(marker)
        if self.claim_bytes is not None:
            require(data == self.claim_bytes, "another invocation replaced the exclusive claim")
            return
        if race_claim := self.raw.get("raceClaim"):
            require(record_ref(data) == race_claim, "race claim changed after the losing contender was released")
        journal = self.journals[owner]
        key = journal["activeKey"] if journal["activeKey"]["owner"] else journal["receiptKey"]
        require(key["owner"] == owner, "claim exists without observed dispatched key")
        launch = self.launches[owner]
        seconds = launch["seconds"]
        if self.family == WRIKE:
            approval, confirmation, dispatch, tag = struct.unpack(">16s32s32s32s", data)
            require(approval.hex() == self.f.approval["id"] and confirmation.hex() == self.f.approval["confirmation"]
                    and any(dispatch) and any(tag), "Wrike claim approval or dispatch fields")
        elif self.family in (BATCH, UPDATE):
            dispatch, tag = struct.unpack(">32s32s", data)
            require(any(dispatch) and any(tag), "Resend claim dispatch fields")
        else:
            seconds = consume_now - draft_issued(self.draft_approval)
            require(launch["exact"] and 0 <= seconds < 300, "Gmail claim lacks current exact approval")
            policy, device, inode, run, serial, step, wave, item, tag = struct.unpack(">32sQQQIIII32s", data)
            _, expected_policy, expected_device, expected_inode = self.identities[owner]
            require((policy.hex(), device, inode, run) == (expected_policy, expected_device, expected_inode, IDS[owner])
                    and [serial, step, wave, item] == list(map(int, self.serials[owner][:4])) and any(tag),
                    "Gmail claim physical identity")
            self.raw["gmailClaim"] = dict(
                app=str(self.draft_app), id=self.draft_approval["id"], policy=policy.hex(),
                device=str(device), inode=str(inode), run=str(run), serial=serial, step=step, wave=wave, item=item)
        self.claim_bytes = data
        self.claim = dict(owner=owner, key=key, exact=launch["exact"], seconds=seconds, cutAt=cut)
        self.checked_family = False
        self.raw["claim"] = record_ref(data)

    def observe_cut(self, owner, code, delta):
        cut = self.launches[owner]["cut"]
        require((code == 42) == bool(cut), f"journal{owner}.exit {code} for cut {cut}")
        if not cut:
            return ""
        point, value = next(iter(cut.items()))
        barrier = "draft_dial" if point == "GMAIL_DRAFT_CUT_AT_DIAL" else value
        journal = self.journals[owner]
        claim = self.f.claim.exists()
        writes = sum(method != "GET" for method, _, _, _ in delta)
        active = journal["activeKey"]["owner"] == owner
        require(journal["literalReceipt"], f"journal{owner}.cut did not commit the first literal")
        if barrier == "after_receipt_commit:1":
            require(not claim and not writes and not active and not journal["receiptKey"]["owner"] and
                    not journal["cause"], "first receipt cut crossed into native dispatch")
        elif barrier in ("after_claim", "draft_dial"):
            require(claim and active and not writes and not journal["staged"] and
                    self.status_evidence["familyState"] == "outcome_unknown", "claim cut crossed into publication")
        elif barrier == "after_receipt":
            require(claim and active and writes == 1 and not journal["staged"] and
                    self.status_evidence["familyState"] == "completed", "family receipt cut lacks durable evidence")
        elif barrier == "after_result_sync":
            require(claim and active and writes == 1 and journal["staged"], "result sync cut lacks a staged result")
        elif barrier == "after_receipt_commit:2":
            require(claim and not active and writes == 1 and journal["cause"] == "succeeded" and
                    journal["sink"] == "native", "second receipt cut lacks committed native output")
        else:
            raise ValueError(f"unknown publication cut {cut}")
        self.raw["cut"] = dict(option=point, value=value, exit=code)
        return barrier

    def require_race_loser(self, contender, view, receipt):
        # The report renders the absent failure cause as the literal name "none".
        require(self.family in (WRIKE, BATCH), "unexpected family in publication race")
        expected = ("internal", "failure") if self.family == WRIKE else ("ambiguous", "uncertain")
        journal = self.journals[contender]
        require((journal["cause"], journal["disposition"]) == expected and not view["active"]
                and receipt["failure"] == ("internal" if self.family == WRIKE else "none")
                and receipt["output"] is None
                and (self.family == WRIKE or journal["uncertainKey"] == journal["receiptKey"])
                and not journal["sink"] and not journal["staged"],
                f"journal{contender}.race loser did not settle without output")

    def invoke(self, inp, race=False):
        owner = inp["contender"]
        prior = self.journals[owner]
        prior_journals = self.journals.copy()
        prior_views = self.last_views
        previously_claimed = self.claim_bytes is not None
        self.f.reply, self.f.reader = inp["reply"], inp["reader"]
        if self.family == DRAFT:
            self.check_draft_material(self.claim_bytes is None)
        consume_now = None
        if race:
            code, owner, losers = self.run_race(inp)
        else:
            with self.runner(inp, owner) as child:
                code = self.invocation_result(child, owner)
            losers = {}
            if self.family == DRAFT:
                consume_now = self.draft_invocation_receipt(inp)
        peer_delta = self.observe_wire("invoke", owner)
        self.journal_views()
        if (not race and not prior["cause"] and not prior["activeKey"]["owner"] and
                (previously_claimed or inp["confirmation"] != "exact" or not 0 <= inp["seconds"] < 300
                 or inp["op"] == "resume" and not prior["started"])):
            require(code == 1 and not peer_delta and self.raw["journal"][owner]["view"] == prior_views[owner],
                    f"journal{owner}.ineligible first launch changed the run or contacted the provider")
        for contender in (owner, *losers):
            stdout = self.raw["invocation"][contender]["stdout"]
            if stdout:
                require(json.loads(stdout, object_pairs_hook=unique) == self.raw["journal"][contender]["view"],
                        f"journal{contender}.invocation report differs from independent status")
        if race:
            for contender, dispatch in self.raw["raceDispatch"].items():
                view = self.raw["journal"][contender]["view"]
                receipts = [receipt for receipt in view["receipts"] if receipt["key"][1] == "1"]
                stopped = self.raw["raceFiles"][contender]["native-prepared"]
                require(len(receipts) == 1 and receipts[0]["key"] == stopped["key"] and
                        int(receipts[0]["revision"]) > dispatch["revision"],
                        f"journal{contender}.race disposition is not for the stopped dispatch")
                if contender in losers:
                    self.require_race_loser(contender, view, receipts[0])
        if self.family == DRAFT:
            claimed = os.path.lexists(self.f.claim)
            self.check_draft_material(not claimed)
            if claimed:
                self.observe_draft_cleanup()
            # Bind the validated time receipt to custody before local status.
            # The cut observation below still checks the exact physical stage.
            self.observe_claim(owner, "", consume_now)
        self.status_evidence = self.family_status(0)[1]
        if self.family == DRAFT:
            self.check_draft_material(self.claim_bytes is None)
        cut = self.observe_cut(owner, code, peer_delta)
        if self.family != DRAFT:
            self.observe_claim(owner, cut)
        elif not previously_claimed and self.claim_bytes is not None:
            self.claim["cutAt"] = cut
        if inp["op"] == "resume" and prior["cause"]:
            require(not peer_delta and self.raw["journal"][owner]["view"] == prior_views[owner],
                    f"journal{owner}.terminal resume changed persisted evidence or contacted the provider")
        if code == 1 and inp["op"] == "resume" and self.launches[owner]["exact"] and prior["activeKey"]["owner"]:
            recovered = self.journals[owner]
            require(not peer_delta and recovered["cause"] == "ambiguous" and recovered["disposition"] == "uncertain"
                    and recovered["receiptKey"] == recovered["uncertainKey"] == prior["activeKey"]
                    and not recovered["activeKey"]["owner"] and not recovered["sink"] and not recovered["nativeOutput"],
                    f"journal{owner}.recovery did not close the original dispatch without relaunch")
        for journal in self.raw["journal"].values():
            if "staged" in journal:
                require(journal["staged"] == self.status_evidence, "staged result IDs or state differ from family receipt")
        require(not self.observe_wire("status"), "local status made provider requests")
        for contender in (owner, *losers):
            self.observe_adapter(contender, prior_journals[contender], peer_delta if contender == owner else [])
        if code == 42:
            decision = "interrupted"
        elif code == 0:
            decision = "succeeded"
            if inp["op"] == "resume" and prior["cause"] == "succeeded":
                self.exact_recovery = owner
        elif not self.launches[owner]["exact"]:
            decision = "denied"
            require(self.raw["journal"][owner]["view"] == prior_views[owner],
                    f"journal{owner}.foreign confirmation changed journal")
        elif inp["op"] == "attempt" and prior["started"]:
            require(self.raw["journal"][owner]["view"] == prior_views[owner],
                    f"journal{owner}.repeat run changed an existing journal")
            decision = "denied"
            if self.claim["owner"] and owner != self.claim["owner"]:
                self.refused_peer = owner
        elif self.journals[owner]["cause"]:
            decision = self.journals[owner]["cause"]
            if (self.family == UPDATE and self.journals[owner]["adapter"] == "Refused" and not self.claim_bytes
                    and any(method == "GET" and reader != self.observed_schedule
                            for method, _, _, reader in peer_delta)):
                decision = "stale_observation"
        else:
            decision = "denied"
            if self.claim["owner"] and owner != self.claim["owner"] and inp["op"] == "attempt":
                self.refused_peer = owner
        return answer(code, decision)

    def observe_adapter(self, owner, before, delta):
        journal = self.journals[owner]
        if before["cause"]:
            return
        if journal["disposition"] == "uncertain" and not before["activeKey"]["owner"]:
            journal["adapter"] = "Lost"
        if journal["cause"] == "internal" and journal["disposition"] == "failure":
            stale_read = (self.family == UPDATE and not self.f.claim.exists() and
                          any(method == "GET" and reader != self.observed_schedule for method, _, _, reader in delta))
            raced = self.family == WRIKE and owner in self.raw.get("raceDispatch", {})
            # An Internal receipt is also written when worker preparation
            # never starts. Require independent evidence of an adapter path.
            if stale_read or raced:
                journal["adapter"] = "Refused"

    def observe_draft_cleanup(self):
        body = self.f.case.body(self.f.approval)
        require(not os.path.lexists(body), "Gmail consumption retained the frozen body before status")
        self.raw["draftBodyRemoved"] = True

    def draft_material(self):
        preview = self.f.case.intents / (self.draft_approval["id"] + ".preview-v1")
        info = preview.lstat()
        return info.st_dev, info.st_ino, read_regular(preview)

    def check_draft_material(self, unused):
        require(self.f.approval == self.draft_approval and self.f.case.intents.parent == self.draft_app
                and self.f.claim == self.f.case.intents / (self.draft_approval["id"] + ".consumed-v1")
                and self.draft_material() == self.draft_preview, "original Gmail preview or identity changed")
        if unused:
            body = self.f.case.body(self.draft_approval)
            require(os.path.lexists(body), "unused Gmail approval lost its frozen body")
            info = body.lstat()
            require((info.st_dev, info.st_ino) == self.draft_body_identity and read_regular(body) == self.f.frozen,
                    "unused Gmail approval changed its frozen body")

    def run_race(self, inp):
        require(self.race_ready, "race_claim without ready barrier")
        require(not self.run_store("A").samefile(self.run_store("B")),
                "race contenders share a store-wide owner lock")
        require(not os.path.lexists(self.f.claim) and not self.peer_requests(), "race began with a claim or request")
        winner = inp["contender"]
        loser = "B" if winner == "A" else "A"
        arrived, release = Event(), Event()
        return_by = 0.0

        def hold_response():
            nonlocal return_by
            return_by = time.monotonic() + 20
            arrived.set()
            if not release.wait(20):
                raise TimeoutError("race loser did not finish while winner response was held")

        self.f.on_write = hold_response
        with ExitStack() as children:
            active = {}
            gates = {}
            try:
                for owner in (winner, loser):
                    gate = gates[owner] = DispatchGate(children)
                    child = self.runner(inp, owner, gate)
                    children.callback(reap, child)
                    gate.close_child_ends()
                    active[owner] = child
                    wait_stopped(child)
                    self.race_files(owner, child.pid, "after-create")
                # Hold both after the worker's fresh approval check so the
                # second contender reaches the connector's exclusive claim.
                for owner, child in active.items():
                    child.send_signal(signal.SIGCONT)
                    dispatch = gates[owner].ready(child.pid)
                    self.raw.setdefault("raceDispatch", {})[owner] = dispatch
                    self.race_files(owner, child.pid, "native-prepared", dispatch["revision"], dispatch["attempt"])
                require(not os.path.lexists(self.f.claim) and not arrived.is_set() and not self.peer_requests(),
                        "claim or request before both native dispatch gates")
                require(all(child.poll() is None for child in active.values()), "race contender exited at its gate")
                gates[winner].go()
                require(arrived.wait(15) and self.f.claim.exists(), "no contender reached peer after the durable claim")
                self.check_race_request()
                claimed = read_regular(self.f.claim)
                self.raw["raceClaim"] = record_ref(claimed)
                gates[loser].go()
                outcomes = {loser: self.invocation_result(active[loser], loser)}
                require(outcomes[loser] == 1 and time.monotonic() < return_by and active[winner].poll() is None,
                        "second contender did not lose while reply held")
                require(read_regular(self.f.claim) == claimed, "losing contender changed the exclusive claim")
                self.check_race_request()
                release.set()
                outcomes[winner] = self.invocation_result(active[winner], winner)
            except Exception:
                release.set()
                for owner, child in active.items():
                    if owner not in self.raw.get("invocation", {}):
                        if child.poll() is None:
                            child.kill()
                        code, _, err = self.capture(child, f"race-failed-{owner}")
                        self.raw.setdefault("raceFailure", {})[owner] = dict(exit=code, stderr=err.decode())
                raise
            finally:
                release.set()
                self.f.on_write = lambda: None
        require(sorted(outcomes.values()) == [0, 1], f"race exits {outcomes}")
        self.check_race_request()
        observed_winner, = [owner for owner, code in outcomes.items() if code == 0]
        observed_loser = "B" if observed_winner == "A" else "A"
        self.race_ready = False
        return outcomes[observed_winner], observed_winner, {observed_loser: outcomes[observed_loser]}

    def check_race_request(self):
        route = "/api/v4/folders/F/tasks" if self.family == WRIKE else "/emails/batch"
        require(self.peer_requests() == [("POST", route, self.f.frozen, "")],
                "race did not issue exactly one POST with the reviewed bytes")

    def race_files(self, owner, pid, phase, revision=None, attempt=None):
        store = self.run_store(owner)
        rid = f"{IDS[owner]:016x}"
        paths = {"source": store / f"h-{rid}" / "source",
                 "binding": store / f"h-{rid}" / "binding",
                 "receipt": store / f"h-{rid}" / "receipt",
                 "journal": store / rid / "journal"}
        files = {name: read_regular(path) for name, path in paths.items()}
        # runhost.encode_receipt commits the binding, revision and run ID.
        receipt = files["receipt"]
        require(len(receipt) == 765 and receipt[:8] == b"NKORCP01" and receipt[8:240] == files["binding"]
                and int.from_bytes(receipt[280:288], "little") == IDS[owner]
                and receipt[288:733] == bytes(445) and hashlib.sha256(receipt[:733]).digest() == receipt[733:],
                f"race {owner} {phase} invalid nonterminal physical receipt")
        saved_revision = int.from_bytes(receipt[240:248], "little")
        refs = {name: record_ref(body) for name, body in files.items()}
        by_phase = self.raw.setdefault("raceFiles", {}).setdefault(owner, {})
        if phase == "after-create":
            require(saved_revision == 1, f"race {owner} did not stop at the initial receipt")
        else:
            created = by_phase["after-create"]
            require(pid == created["pid"] and saved_revision == revision and saved_revision > created["revision"]
                    and all(refs[name] == created["files"][name] for name in ("source", "binding"))
                    and refs["journal"] != created["files"]["journal"],
                    f"race {owner} dispatch did not advance its created journal")
        key = race_journal(files["journal"], files["binding"], files["source"], IDS[owner],
                           saved_revision, receipt[248:280])
        if phase == "native-prepared":
            require(key is not None and key[4] == str(attempt), f"race {owner} dispatch attempt differs from ready frame")
        for name, body in files.items():
            require(body, f"race {owner} {phase} empty {name}")
            with (self.root / "logs" / f"race-{owner}-{phase}-{name}.bin").open("xb") as output:
                output.write(body)
        snapshot = dict(pid=pid, store=str(store), revision=saved_revision, files=refs)
        if key is not None:
            snapshot["key"] = key
        by_phase[phase] = snapshot
        # The coordinator retains .log files even when collection fails later.
        write_raw(self.root / "logs" / f"race-{owner}-{phase}.log",
                  dict(snapshot, bytesBase64={name: base64.b64encode(body).decode("ascii") for name, body in files.items()}))

    def step(self, index, inp):
        self.raw = {}
        self.last_views = getattr(self, "next_views", dict.fromkeys(IDS))
        op = inp["op"]
        clock = None
        if op == "init":
            result = answer()
        elif op == "approve":
            result = self.approve(inp)
        elif op in ("attempt", "resume", "race_claim"):
            result = self.invoke(inp, race=op == "race_claim")
        elif op == "race_ready":
            require(not self.race_ready, "duplicate race_ready")
            self.journal_views()
            require(not self.f.claim.exists() and all(not j["started"] for j in self.journals.values()),
                    "race_ready requires two unused workflow identities and an unconsumed approval")
            self.race_ready = True
            result = answer()
        elif op in ("family_status", "reconcile"):
            self.f.reply, self.f.reader = inp["reply"], inp["reader"]
            if inp["isolatedStatus"]:
                isolated = Draft(self.stack, self.f.case.run, self.binaries, f"isolated-{index}")
                require(not isolated.observed_requests() and not isolated.claim.exists(), "fresh Gmail clock probe had effects")
                body = isolated.case.body(isolated.approval)
                require(body != self.f.case.body(self.f.approval) and read_regular(body) == isolated.frozen,
                        "isolated Gmail status did not start with its own frozen body")
                self.clock_probes.append((isolated, body, inp["seconds"]))
                clock = dict(app=str(isolated.case.intents.parent), id=isolated.approval["id"], offset=inp["seconds"])
                result = answer(-1, "status")
            else:
                code, ev = self.family_status(inp["seconds"], op == "reconcile")
                if self.claim_bytes is not None:
                    self.status_evidence = ev
                result = dict(answer(code, "status"), statusExit=code, **ev)
            self.checked_family = self.claim_bytes is not None and op != "reconcile"
            self.observe_wire(op)
            self.journal_views()
        else:
            self.journal_views()
            status = self.raw["journal"][inp["contender"]]["exit"]
            result = answer(status, "journal" if status == 0 else "missing_run")
        if "journal" in self.raw:
            self.next_views = {owner: self.raw["journal"][owner]["view"] for owner in IDS}
        st = dict(family=self.family, approved=self.approved, correlated=self.correlated,
                  observedSchedule=self.observed_schedule, claim=self.claim.copy(), wire=self.wire.copy(),
                  evidence=self.status_evidence.copy(), journalA=self.journals["A"].copy(), journalB=self.journals["B"].copy(),
                  raceReady=self.race_ready, refusedPeer=self.refused_peer, exactRecovery=self.exact_recovery,
                  checkedFamily=self.checked_family)
        return dict(index=index, inp=inp, st=st, answer=result, raw=self.raw, clock=clock)

    def check_clock_cleanup(self):
        for isolated, body, seconds in self.clock_probes:
            require(not isolated.claim.exists() and not isolated.observed_requests(), "isolated Gmail status had effects")
            if seconds == 300:
                require(not os.path.lexists(body), "expired isolated Gmail status retained its frozen body")
            else:
                require(read_regular(body) == isolated.frozen, "isolated Gmail status changed a non-expired frozen body")


class DispatchGate:
    # Requires a driver cut after step_worker prepares the native worker and
    # before effect_pool_begin_command. The published dispatch alone precedes
    # the final fresh approval check.
    arm = ("cut_native_prepared", "dispatch", "1")
    frame_size = 128

    def __init__(self, stack):
        self.events, self.send_event = self.pipe(stack)
        self.take_reply, self.replies = self.pipe(stack)

    @staticmethod
    def pipe(stack):
        read, write = os.pipe()
        return (stack.enter_context(os.fdopen(read, "rb", buffering=0)),
                stack.enter_context(os.fdopen(write, "wb", buffering=0)))

    @property
    def child_fds(self):
        return self.send_event.fileno(), self.take_reply.fileno()

    def env(self):
        return dict(RH_PAUSE_POINT="after_create", RH_CUT=",".join(map(str, self.child_fds)),
                    RH_CUT_ARM="/".join(self.arm))

    def close_child_ends(self):
        self.send_event.close()
        self.take_reply.close()

    def ready(self, pid):
        deadline = time.monotonic() + 15
        data = bytearray()
        while len(data) < self.frame_size:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.events], [], [], left)[0]:
                raise TimeoutError(f"race contender did not reach {'/'.join(self.arm)}")
            part = self.events.read(self.frame_size - len(data))
            require(part, f"race contender exited before {'/'.join(self.arm)}")
            data.extend(part)
        prefix = " ".join(("ready", str(pid), *self.arm)).encode()
        match = re.fullmatch(re.escape(prefix) + rb" ([1-9][0-9]{0,19}) ([1-9][0-9]{0,19}) *\n", data)
        require(pid > 0 and match is not None and all(int(field) < 1 << 64 for field in match.groups()),
                f"invalid race dispatch gate frame {data!r}")
        return dict(attempt=int(match[1]), revision=int(match[2]))

    def go(self):
        data = " ".join(("go", *self.arm, "-", "-", "1", "0")).encode()
        frame = data.ljust(self.frame_size - 1) + b"\n"
        require(self.replies.write(frame) == self.frame_size, "short race dispatch gate reply")


def reap(child):
    if child.poll() is None:
        child.kill()
    child.communicate(timeout=5)


def wait_stopped(child):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        pid, status = os.waitpid(child.pid, os.WNOHANG | os.WUNTRACED)
        if pid:
            if os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGSTOP:
                return
            if os.WIFEXITED(status) or os.WIFSIGNALED(status):
                child.returncode = os.waitstatus_to_exitcode(status)
            raise ValueError(f"race contender did not reach after_create stop (wait status {status})")
        time.sleep(0.01)
    raise TimeoutError("race contender did not stop at after_create")


def executable(path):
    path = Path(path)
    require(path.is_absolute() and path == path.resolve(strict=True) and
            stat.S_ISREG(path.stat().st_mode) and os.access(path, os.X_OK), f"invalid prepared executable {path}")
    return path


def reconciliation_control(stack, binaries, root):
    control = root / "correlated-recovery"
    control.mkdir(mode=0o700)
    replay = Replay(stack, binaries, control)
    replay.step(0, INIT)
    replay.step(1, dict(INIT, op="approve", family=WRIKE, reader="correlated"))
    lost = replay.step(2, dict(INIT, op="attempt", contender="A", confirmation="exact", reply="dropped"))
    require(lost["answer"]["exitCode"] == 1 and lost["st"]["journalA"]["cause"] == "ambiguous"
            and lost["st"]["evidence"]["familyState"] == "outcome_unknown" and lost["st"]["wire"]["requests"] == 1,
            "correlated withdrawal of the reply did not leave exactly one uncertain publication")
    resolved = replay.step(3, dict(INIT, op="reconcile", reader="correlated", reply="unique_match"))
    require(resolved["answer"]["exitCode"] == 0 and resolved["answer"]["familyState"] == "completed"
            and resolved["answer"]["firstId"] == "wrike-task" and resolved["st"]["wire"]["reconciliationGets"] == 1
            and resolved["st"]["journalA"] == lost["st"]["journalA"],
            "authorized correlated read did not resolve only the family receipt")
    resumed = replay.step(4, dict(INIT, op="resume", contender="A", confirmation="exact"))
    require(resumed["answer"]["exitCode"] == 1 and resumed["st"]["wire"] == resolved["st"]["wire"]
            and resumed["st"]["journalA"] == resolved["st"]["journalA"],
            "family reconciliation altered the original ambiguous run or reissued its mutation")



def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("noko", "service", "noko-test", "gmail-driver", "gmail-action", "replay"):
        parser.add_argument("--" + option, required=True, type=executable)
    parser.add_argument("--evidence-dir", type=Path, help="new coordinator-owned directory under private TMPDIR")
    parser.add_argument("trace", type=Path)
    return parser.parse_args(argv)


def compare(args, trace, path):
    return subprocess.run([args.replay, "publication", trace, path], env={
        "HOME": os.environ["HOME"], "TMPDIR": os.environ["TMPDIR"], "PATH": "/usr/bin:/bin", "LC_ALL": "C",
    }, timeout=180, capture_output=True)


def write_observation(path, observations, trace_digest):
    write_raw(path, {"source": SOURCE, "traceDigest": trace_digest, "rows": observations})


def write_raw(path, value):
    with path.open("x", encoding="utf-8") as output:
        json.dump(value, output, separators=(",", ":"))
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())


def checked_comparison(replay, args, trace, observation, label):
    result = compare(args, trace, observation)
    replay.log(label, result.returncode, result.stdout, result.stderr)
    if result.returncode:
        sys.stderr.buffer.write(result.stderr)
    return result


def collect(argv):
    args = parse_args(argv)
    trace = args.trace.resolve(strict=True)
    trace_bytes = trace.read_bytes()
    trace_digest = hashlib.sha256(trace_bytes).hexdigest()
    inputs = load_inputs(trace, trace_bytes)
    root = Path(os.environ["TMPDIR"])
    with ExitStack() as stack:
        replay = Replay(stack, args, root)
        observations = []
        for index, inp in enumerate(inputs):
            try:
                observations.append(replay.step(index, inp))
            except Exception as error:
                raise ValueError(f"{trace} step {index} op {inp['op']}: {error}") from error
        observation = root / "observation.json"
        write_observation(observation, observations, trace_digest)
        result = checked_comparison(replay, args, trace, observation, "compare")
        if result.returncode:
            return result.returncode
        replay.check_clock_cleanup()
        if trace.name == "receipt_run.itf.json":
            reconciliation_control(stack, args, root)
        if trace.name == "created_run.itf.json":
            from publication_gmail import crossed_grant
            require(replay.family == DRAFT, "created_run source family")
            crossed_grant(stack, replay.f, args, root)
        if trace.name == "partial_run.itf.json":
            require(replay.family == BATCH, "partial_run source family")
            mutation = root / "observation-mutant.json"
            status_index, = [i for i, row in enumerate(inputs) if row["op"] == "family_status"]
            observations[status_index]["st"]["evidence"]["secondId"] = "unexpected-second"
            write_observation(mutation, observations, trace_digest)
            changed = compare(args, trace, mutation)
            replay.log("compare-second-id-mutant", changed.returncode, changed.stdout, changed.stderr)
            require(changed.returncode == 1 and
                    f"step {status_index} st.evidence.secondId:".encode() in changed.stderr.splitlines()[0],
                    "second ID sensitivity did not fail first at the changed field")
            restored = checked_comparison(replay, args, trace, observation, "compare-restored")
            return restored.returncode
    return 0


def main():
    args = parse_args(sys.argv[1:])
    require(len({getattr(args, name) for name in ("noko", "service", "noko_test", "gmail_driver", "gmail_action", "replay")}) == 6,
            "prepared executables must be distinct")
    tmp = Path(os.environ["TMPDIR"]).resolve(strict=True)
    require(stat.S_IMODE(tmp.stat().st_mode) == 0o700 and tmp.stat().st_uid == os.geteuid(), "TMPDIR must be private")
    with ExitStack() as stack:
        if args.evidence_dir is not None:
            parent = args.evidence_dir.parent.resolve(strict=True)
            require(parent.is_relative_to(tmp), "evidence directory must be under private TMPDIR")
            root = parent / args.evidence_dir.name
            root.mkdir(mode=0o700)
        else:
            root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="publication-", dir=tmp)))
        env = {"TMPDIR": str(root), "TMP": str(root), "TEMP": str(root), "HOME": str(root),
               "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        entry = "import sys; sys.path.insert(0, sys.argv.pop(1)); from publication import collect; sys.exit(collect(sys.argv[1:]))"
        log = root / "driver.log"
        with log.open("xb") as output:
            result = subprocess.run(["/usr/bin/sandbox-exec", "-p", LOOPBACK, sys.executable, "-B", "-c",
                                     entry, str(Path(__file__).resolve().parent), *sys.argv[1:]],
                                    env=env, stdout=output, stderr=subprocess.STDOUT)
            output.write(f"\nexit={result.returncode}\n".encode())
        if result.returncode:
            sys.stderr.buffer.write(log.read_bytes())
        (root / "exit").write_text(str(result.returncode) + "\n")
        return result.returncode


if __name__ == "__main__":
    sys.exit(main())
