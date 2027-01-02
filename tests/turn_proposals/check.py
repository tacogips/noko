"""Production consumers for turn proposals over private, offline fixtures."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import signal
import shutil
import select
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests"))
import owned  # noqa: E402

TOPIC = "topic:alpha"
TEXT = 'reviewed "literal" é\nsecond line'
DOCUMENT = ('mutation Turn($operation:String!,$proposal:String!,$review:String!,$request:String!,$signature:String!)'
            '{decideTurnProposal(operation:$operation,proposal:$proposal,review:$review,request:$request,'
            'signature:$signature){decision status}}')
FAKE = (ROOT / "tests/delegate_agents/fake.py").read_text()
APP = Path(".noko/nokoapp")


def read_rows(path, sql):
    with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as db:
        return db.execute(sql).fetchall()


def lp(value):
    value = value.encode() if isinstance(value, str) else value
    return struct.pack(">Q", len(value)) + value


class World:
    def __init__(self, base, binary, forge, consumer, expiry=120, scenario="ok", lease=120):
        self.base, self.binary, self.forge, self.consumer = base, binary, forge, consumer
        self.home = self.directory("home")
        self.config = self.directory("config")
        self.catalog = self.directory("catalog")
        self.project = self.directory("project")
        self.agent_home = self.directory("agent-home")
        self.tmp = self.directory("tmp")
        self.app = self.home / APP
        self.board, self.topics = self.app / "turn-board", self.app / "topics"
        self.drones = self.app / "drones/drones.db"
        self.proposals = self.app / "bot/orchestrator.sqlite"
        self.catalog_db = self.catalog / "catalog.sqlite"
        self.env = {
            "HOME": str(self.home), "PATH": "/usr/bin:/bin",
            "TMPDIR": str(self.tmp), "TMP": str(self.tmp), "TEMP": str(self.tmp),
            "NOKO_CATALOG_CONFIG": str(self.config), "NOKO_CATALOG_STORE": str(self.catalog),
            "NOKO_CATALOG_PROJECT": str(self.project),
        }
        self.commands = 0
        self.next_request = 0
        self.lease = lease
        self.mutex = threading.Lock()
        agent_dir = self.directory("fixture")
        self.agent = agent_dir / "claude"
        self.agent.write_text(f'#!/bin/sh\n"exec" "{sys.executable}" "$0" "$@"\n' + FAKE)
        self.agent.chmod(0o700)
        self.agent.with_suffix(".cfg").write_text(json.dumps({"db": str(self.drones), "scenario": scenario}))
        self.run("topic", "create", "alpha")
        self.board.mkdir(mode=0o700)
        self.work("register", 0)
        self.work("create", 1, "task", "reviewed update")
        self.work("status", 2, 2, "todo", 0)
        self.run("workflow", "catalog", "init")
        source = self.project / "demo.json"
        source.write_text(json.dumps({
            "format": "noko-local-v1", "id": "demo", "entryStepId": "s",
            "nodes": [{"id": "n", "kind": "literal", "text": "original"},
                      {"id": "m", "kind": "literal", "text": "same"}],
            "steps": [{"id": "s", "nodeId": "n"}, {"id": "t", "nodeId": "m"}],
            "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}}],
        }))
        source.chmod(0o600)
        self.execute([consumer, "import", self.config, self.catalog, "demo", source])
        authority, = read_rows(self.catalog_db, "SELECT authority FROM meta")[0]
        self.expiry = int(time.time()) + expiry
        self.message = " ".join(("turn-update-v1", secrets.token_hex(16), str(self.expiry),
                                 authority.hex(), b"demo".hex(), "1", "1", b"n".hex(), TEXT.encode().hex()))
        self.keys = self.execute([forge, "keys"]).stdout.decode().split()
        self.launch_args = ("--authorize-launch", "--agent", "claude-code", "--executable", self.agent,
                            "--home", self.agent_home, "--local", "--topic", TOPIC)
        self.run("model", "default", "set", "--route", "claude-code", secrets.token_hex(8))
        self.delegate()

    def directory(self, name):
        path = self.base / name
        path.mkdir(mode=0o700)
        return path

    def close(self):
        if self.agent.with_name("fixture.lock").exists():
            self.agent.with_name("closed").touch()
            owned.wait_unlocked(self.agent.parent)

    def log(self, args, result):
        with self.mutex:
            self.commands += 1
            path = self.base / f"command-{self.commands:03}.log"
        path.write_bytes(f"{[str(arg) for arg in args]!r}\n".encode() +
                         result.stdout + result.stderr + f"\nexit {result.returncode}\n".encode())
        return path

    def execute(self, args, code=0, **kwargs):
        args = list(map(str, args))
        result = subprocess.run(args, env=self.env, cwd=self.project, capture_output=True,
                                stdin=subprocess.DEVNULL, timeout=40, **kwargs)
        log = self.log(args, result)
        if code is not None:
            assert result.returncode == code, f"{args[:4]} exit {result.returncode} want {code}, log {log}"
        return result

    def run(self, *args, code=0, **kwargs):
        return self.execute([self.binary, *args], code, **kwargs)

    def work(self, verb, version, *args):
        self.run("work", verb, "--store", self.board, "--topic", TOPIC, "--profile", "local", "--target", "local",
                 "--operation", f"noko.work.{verb}", "--write", "--expected", version, *args)

    def specialist_scope(self):
        return ["--store", self.board, "--topics", self.topics, "--bot", 1, "--topic", TOPIC,
                "--task", 2, "--name", "builder"]

    def sign_route(self, verb, signer, head, **fields):
        self.next_request += 1
        fences = ("task", "bot", "name", "topic_device", "topic_inode", "policy", "device", "inode", "nonce",
                  "version", "revision", "edit_version", "content", "generation", "attempt", "epoch", "head", "snapshot")
        values = {k: head[k] for k in fences}
        values.update(route=verb,topic=TOPIC,id=self.next_request,owner=self.keys[0],worker=self.keys[1],
                      reviewer=self.keys[2],deadline=0,prior_deadline=head["deadline"])
        values.update(fields)
        request, signature = self.execute([self.forge,"sign",signer,*[f"{k}={v}" for k,v in values.items()]]).stdout.split()
        return json.loads(self.run("specialist",verb,*self.specialist_scope(),"--profile","local","--target","local",
                                   "--operation",f"noko.specialist.{verb}","--write","--expected",head["version"],
                                   "--request",request.decode(),"--signature",signature.decode(),"--json").stdout)

    def delegate(self):
        preview = json.loads(self.run("specialist", "preview", *self.specialist_scope(), "--worker", self.keys[1],
                                      "--reviewer", self.keys[2], "--ttl", self.lease, "--input", self.message, "--json").stdout)
        assert preview["eligible"], preview
        self.deadline = preview["now"] + self.lease
        result = self.sign_route("delegate",1,preview,payload=self.message,deadline=self.deadline)
        self.version, self.revision = result["version"], result["revision"]

    def status(self):
        return json.loads(self.run("drone","status",*self.specialist_scope(),"--json").stdout)

    def flags(self, verb):
        return ["--store", self.board, "--topic", TOPIC, "--task", 2, "--expected", self.version,
                "--if-revision", self.revision, "--profile", "local", "--target", "local", "--write",
                "--operation", f"noko.turn.{verb}"]

    def preview_args(self, launch_args=None):
        return ("send", "--turn-proposal", "preview", *self.flags("preview"), "--", self.message,
                *(self.launch_args if launch_args is None else launch_args))

    def produce(self):
        r = self.run(*self.preview_args())
        m = re.search(rb"^proposal (\S+) review (\S+) status Pending$", r.stdout, re.M)
        assert m, r.stdout
        self.proposal, self.review = (s.decode() for s in m.groups())
        return self.run("send", "--turn-proposal", "show", "--store", self.board, "--proposal", self.proposal).stdout

    def operation(self, verb):
        return ["send", "--turn-proposal", verb, *self.flags(verb), "--proposal", self.proposal, "--review", self.review]

    def decide(self, verb, code=0):
        return self.run(*self.operation(verb), code=code)

    def launch_count(self):
        obs = self.agent.with_suffix(".obs")
        return sum("argv" in json.loads(line) for line in obs.read_text().splitlines()) if obs.exists() else 0

    def counts(self):
        if not self.proposals.exists():
            return (0,) * 5
        return tuple(read_rows(self.proposals, "SELECT count(*) FROM " + table)[0][0]
                     for table in ("proposals", "turn_proposal_decision", "approval_tokens", "inbox_commands",
                                   "turn_proposal_delivery"))

    def catalog_state(self):
        return tuple(read_rows(self.catalog_db, "SELECT * FROM " + t + " ORDER BY 1,2")
                     for t in ("heads", "history", "receipts", "content"))

    def edit_target(self, revision=1):
        self.run("workflow", "definition", "update-prompt", "demo", "--expected-version", revision,
                 "--expected-revision", revision, "--request-id", secrets.token_hex(16), "--yes",
                 "--node", "n", "--text", "intervening edit")

    @contextmanager
    def server(self, choice, ttl=30, *, bad_signature=False, authenticated=True, key=1, override=None):
        op = f"noko.turn.{choice}"
        caller = self.keys[key - 1]
        fields = ("noko.turn.service.v1", str(self.board), TOPIC, "local", "local", op,
                  self.proposal, self.review, bytes.fromhex(caller))
        wire = b"".join(map(lp, fields)) + struct.pack(">QQQQ", 2, self.version, self.revision, ttl)
        signature = self.execute([self.forge, "sign-wire", key, wire.hex()]).stdout.decode().strip()
        entry = hashlib.sha256(wire + bytes.fromhex(signature)).hexdigest()
        if bad_signature:
            signature = ("1" if signature[0] == "0" else "0") + signature[1:]
        variables = dict(operation=op, proposal=self.proposal, review=self.review, request=wire.hex(), signature=signature)
        variables.update(override or {})
        args = [self.binary, "work", "serve", "--store", self.board, "--topic", TOPIC, "--write-once", "--turn-proposal",
                "--profile", "local", "--target", "local", "--operation", op, "--write", "--task", 2,
                "--caller", caller, "--expected", self.version, "--if-revision", self.revision, "--entry", entry,
                "--ttl", ttl, "--proposal", self.proposal, "--review", self.review]
        token = secrets.token_hex(32)
        with subprocess.Popen(list(map(str,args)), cwd=self.project, env=self.env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                proc.stdin.write((token + "\n").encode())
                proc.stdin.close()
                proc.stdin = None
                assert select.select([proc.stdout], [], [], 10)[0], "service announcement timed out"
                line = proc.stdout.readline(128)
                match = re.fullmatch(rb"http://127\.0\.0\.1:(\d+)/graphql\n", line)
                assert match, (line, proc.poll())
                def request():
                    connection = http.client.HTTPConnection("127.0.0.1", int(match[1]), timeout=10)
                    headers = {"Content-Type": "application/json"}
                    if authenticated:
                        headers["Authorization"] = f"Bearer {token}"
                    try:
                        connection.request("POST", "/graphql", json.dumps(dict(query=DOCUMENT, variables=variables)), headers)
                        response = connection.getresponse()
                        raw = response.read()
                        self.log(["HTTP", response.status], subprocess.CompletedProcess([],0,raw,b""))
                        assert all(secret.encode() not in raw for secret in (token,signature,wire.hex()))
                        return response.status, json.loads(raw) if raw else {}
                    finally:
                        connection.close()
                yield request
            finally:
                try:
                    out, err = proc.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    out, err = proc.communicate(timeout=10)
                    raise
                finally:
                    self.log(args, subprocess.CompletedProcess(args, proc.returncode, out, err))


@contextmanager
def world(scratch, binary, forge, consumer, **options):
    base = Path(tempfile.mkdtemp(prefix="turn-world.", dir=scratch)).resolve()
    print(f"fixture {base}", flush=True)
    w = World(base, binary, forge, consumer, **options)
    try:
        yield w
    finally:
        w.close()


def turn_proposes_workflow(scratch, binary, forge, consumer, parent=None):
    with world(scratch, binary, forge, consumer) as w:
        target = w.catalog_state()
        w.run("send", "--turn-proposal", "preview", *w.flags("preview"), "--",
              w.message.replace("turn-update-v1", "turn-update-v0"), *w.launch_args, code=1)
        w.run("send", "--turn-proposal", "preview", *[a for a in w.flags("preview") if a != "--write"],
              "--", w.message, *w.launch_args, code=2)
        w.run(*w.preview_args(w.launch_args[1:]), code=2)
        w.run(*w.preview_args((*w.launch_args[:-1],"topic:other")), code=2)
        assert w.launch_count() == 0 and w.counts() == (0, 0, 0, 0, 0)
        if parent:
            w.execute([parent, "send", w.message, *w.launch_args])
            assert w.launch_count() == 1 and not w.proposals.exists()
            w.execute([parent, "send", "--turn-proposal", "preview", *w.flags("preview"), "--",
                       w.message, *w.launch_args], 2)
            assert w.launch_count() == 1 and not w.proposals.exists()
            assert read_rows(w.drones,"SELECT text,state FROM drones") == [(w.message,3)]
            print("parent admitted and completed the recorded input; the typed route exited 2",flush=True)
        shown = w.produce()
        w.run("drone","approve",w.proposal,"--reject","--store",w.app,code=1)
        assert b"status Pending" in shown and b"Update workflow" in shown
        assert w.launch_count() == (2 if parent else 1) and w.counts() == (1, 0, 0, 0, 0)
        assert w.catalog_state() == target
        recorded = read_rows(w.drones,"SELECT text,state FROM drones")
        assert all(row == (w.message,3) for row in recorded)
        assert len(recorded) == w.launch_count()
        w.run("send",w.message,*w.launch_args)
        assert w.launch_count() == len(recorded) + 1 and w.counts() == (1,0,0,0,0)
    with world(scratch,binary,forge,consumer,scenario="fail") as w:
        w.run(*w.preview_args(),code=1)
        assert w.launch_count() == 1 and not w.proposals.exists()
    with world(scratch,binary,forge,consumer,scenario="gate") as w:
        cancel_turn(w)


def cancel_turn(w):
    args = list(map(str,[w.binary,*w.preview_args()]))
    with subprocess.Popen(args,cwd=w.project,env=w.env,stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
        out, err = b"", b""
        try:
            cutoff = time.monotonic() + 15
            while w.launch_count() == 0 and child.poll() is None and time.monotonic() < cutoff:
                time.sleep(0.02)
            assert child.poll() is None and w.launch_count() == 1, "offline turn did not start"
            child.send_signal(signal.SIGINT)
            out, err = child.communicate(timeout=20)
        except BaseException:
            child.kill()
            out, err = child.communicate(timeout=10)
            raise
        finally:
            w.log(args,subprocess.CompletedProcess(args,child.returncode,out,err))
        assert child.returncode == 1 and b"interrupted" in err and not w.proposals.exists(), (out,err,child.returncode)
        assert read_rows(w.drones,"SELECT state FROM drones") == [(6,)]


def proposal_confirm_vs_dismiss_changed_target(scratch, binary, forge, consumer, service=False):
    for change in ("target", "input", "expiry", "token"):
        for after_approval in ((True,) if change == "token" else (False,True)):
            with world(scratch, binary, forge, consumer, expiry=12 if change == "expiry" else 120) as w:
                w.produce()
                if after_approval:
                    w.decide("confirm")
                if change == "target":
                    w.edit_target()
                elif change == "input":
                    with sqlite3.connect(w.drones) as db:
                        db.execute("UPDATE drones SET text=?", ("changed",))
                elif change == "token":
                    with sqlite3.connect(w.proposals) as db:
                        db.execute("UPDATE approval_tokens SET revoked=1")
                else:
                    time.sleep(max(0, w.expiry - time.time()))
                target = w.catalog_state()
                w.decide("continue" if after_approval else "confirm", code=1)
                assert w.counts() == ((1, 1, 1, 1, 0) if after_approval else (1, 0, 0, 0, 0))
                assert w.catalog_state() == target
    with world(scratch, binary, forge, consumer) as w:
        w.produce()
        desk_stale_review(w)
    with world(scratch,binary,forge,consumer) as w:
        w.produce()
        foreign_review_and_policy(scratch,w,forge,consumer)
    removed_lease(scratch,binary,forge,consumer)
    if service:
        concurrent_decisions(scratch,binary,forge,consumer)


def removed_lease(scratch,binary,forge,consumer):
    with world(scratch,binary,forge,consumer) as w:
        w.produce()
        w.decide("confirm")
        target = w.catalog_state()
        original = w.status()
        w.sign_route("release",2,original)
        remaining = w.status()
        w.sign_route("resume",1,remaining,deadline=remaining["now"] + 120)
        replacement = w.status()
        assert replacement["attempt"] > original["attempt"] and replacement["epoch"] > original["epoch"]
        w.decide("continue",code=1)
        w.version, w.revision = replacement["version"], replacement["revision"]
        w.decide("continue",code=1)
        w.run(*w.preview_args(),code=1)
        assert w.catalog_state() == target and w.counts() == (1,1,1,1,0) and w.launch_count() == 1


def foreign_review_and_policy(scratch,w,forge,consumer):
    with world(scratch,w.binary,forge,consumer) as foreign:
        foreign.proposals.parent.mkdir(mode=0o700)
        shutil.copy2(w.proposals,foreign.proposals)
        foreign.proposal, foreign.review = w.proposal,w.review
        before = foreign.catalog_state()
        foreign.decide("confirm",code=1)
        assert foreign.counts() == (1,0,0,0,0) and foreign.catalog_state() == before
    w.run(*w.operation("confirm")[:-1], secrets.token_hex(32), code=1)
    w.run("topic","archive","--store",w.topics,"--bot",1,"--topic",TOPIC,"--profile","local",
          "--target","local","--operation","noko.topic.archive","--write","--expected",1)
    w.decide("confirm",code=1)
    assert w.counts() == (1,0,0,0,0)


def concurrent_decisions(scratch, binary, forge, consumer):
    with world(scratch,binary,forge,consumer) as w:
        w.produce()
        for options in ({"key": 2}, {"override": {"operation": "noko.turn.dismiss"}},
                        {"override": {"ignored": "extra"}}):
            with w.server("confirm",**options) as request:
                assert request()[1].get("data") is None
        with w.server("confirm",ttl=1) as request:
            time.sleep(1)
            assert request()[1].get("data") is None
        assert w.counts() == (1,0,0,0,0)
    for cli_choice, service_choice, first in (("confirm", "dismiss", "cli"), ("confirm", "dismiss", "service"),
                                              ("dismiss", "confirm", "cli"), ("confirm", "dismiss", "race"),
                                              ("confirm", "confirm", "race")):
        with world(scratch,binary,forge,consumer) as w:
            w.produce()
            with w.server(service_choice, bad_signature=True) as request:
                assert request()[1].get("data") is None
            with w.server(service_choice, authenticated=False) as request:
                assert request()[1].get("data") is None
            target = w.catalog_state()
            with w.server(service_choice) as request:
                if first == "cli":
                    cli, reply = w.decide(cli_choice), request()
                elif first == "service":
                    reply, cli = request(), w.decide(cli_choice,code=1)
                else:
                    barrier = threading.Barrier(2)
                    def cli_call():
                        barrier.wait(timeout=10)
                        return w.decide(cli_choice,code=None)
                    with ThreadPoolExecutor(max_workers=1) as pool:
                        future = pool.submit(cli_call)
                        barrier.wait(timeout=10)
                        reply, cli = request(), future.result(timeout=15)
                service_won = bool(reply[1].get("data"))
                cli_won = cli.returncode == 0
                assert cli_won != service_won, (cli.returncode, reply)
                winner = cli_choice if cli_won else service_choice
                assert w.counts() == (1, 1, int(winner == "confirm"), int(winner == "confirm"), 0)
                assert w.catalog_state() == target
                if service_won:
                    decision_id, status = read_rows(w.proposals,"SELECT decision_id,choice FROM turn_proposal_decision")[0]
                    assert reply[1] == {"data": {"decideTurnProposal": {"decision": decision_id,"status": status}}}
            with w.server(service_choice) as retry:
                assert retry()[1].get("data") is None
            assert w.counts() == (1, 1, int(winner == "confirm"), int(winner == "confirm"), 0)


def desk_stale_review(w):
    from terminal_control.pty_check import Terminal

    terminal = Terminal([str(w.binary),"tui","--needs-you"], w.env, rows=24, cols=155)
    def shows(text):
        terminal.until(lambda s: any(text in s.row(y) for y in range(s.rows)), text, 15)
    try:
        shows(w.proposal)
        terminal.send(b"\r")
        shows("New literal text")
        terminal.send(b"a")
        shows("Approve " + w.proposal)
        w.edit_target()
        target = w.catalog_state()
        terminal.send(b"y")
        shows("no longer open")
        assert w.counts() == (1,0,0,0,0) and w.catalog_state() == target
        terminal.send(b"q")
        terminal.finish(0,15)
    finally:
        terminal.close()


def observe_continue(w, point, *, cut=False, code=0):
    with ExitStack() as stack:
        def own(fd):
            stack.callback(os.close,fd)
            return fd

        # Occupy descriptor numbers 3 and 4 before wiring the two probe pipes.
        while own(os.open(os.devnull,os.O_RDONLY)) <= 4:
            pass
        sr, sw = map(own,os.pipe())
        cr, cw = map(own,os.pipe())
        sd, cd = (own(fcntl.fcntl(fd,fcntl.F_DUPFD,20)) for fd in (sw,cr))
        def setup():
            os.dup2(sd,3)
            os.dup2(cd,4)
        args = list(map(str,[w.binary,*w.operation("continue")]))
        env = dict(w.env,NOKO_CATALOG_DURABILITY_TEST=point)
        with subprocess.Popen(args,cwd=w.project,env=env,pass_fds=(3,4),preexec_fn=setup,
                              stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
            out, err = b"", b""
            try:
                os.write(cw,b"NOKODUR1")
                if cut:
                    assert select.select([sr],[],[],12)[0], f"missed fault {point}"
                    assert os.read(sr,2) == b"D\n", point
                    child.kill()
                out, err = child.communicate(timeout=10)
            except BaseException:
                if child.poll() is None:
                    child.kill()
                out, err = child.communicate(timeout=10)
                raise
            finally:
                w.log(args,subprocess.CompletedProcess(args,child.returncode,out,err))
            if cut:
                assert child.returncode == -signal.SIGKILL, point
            else:
                assert not select.select([sr],[],[],0)[0], f"unexpected publisher entry at {point}"
                assert child.returncode == code, (point,child.returncode,out,err)


def cut_continue(w, point):
    observe_continue(w,point,cut=True)


def check_published(w, before):
    after = w.catalog_state()
    assert len(after[1]) == len(before[1]) + 1 and len(after[2]) == len(before[2]) + 1
    assert json.loads(after[3][-1][-1])["nodes"][0]["text"] == TEXT
    return after


def approved_effect_recover(scratch,binary,forge,consumer):
    for point in (None,"apply-before-commit-v1","apply-after-commit-v1"):
        with world(scratch,binary,forge,consumer,lease=18 if point == "apply-after-commit-v1" else 120) as w:
            w.produce()
            before = w.catalog_state()
            w.decide("confirm")
            assert w.catalog_state() == before and w.counts() == (1,1,1,1,0)
            if point is None:
                w.decide("continue")
            else:
                cut_continue(w,point)
                assert w.counts() == (1,1,1,1,1)
                assert read_rows(w.proposals,"SELECT commit_id FROM turn_proposal_delivery") == [(None,)]
                if point == "apply-before-commit-v1":
                    assert w.catalog_state() == before
                else:
                    check_published(w,before)
                    w.edit_target(2)
                    later = w.catalog_state()
                    # Corrupt only the queried fingerprint while retaining the key.
                    # A receipt with unverified fingerprint cannot acknowledge.
                    principal = w.proposal
                    with sqlite3.connect(w.catalog_db) as db:
                        fingerprint, = db.execute("SELECT fingerprint FROM receipts WHERE principal=?",(principal,)).fetchone()
                        db.execute("UPDATE receipts SET fingerprint=? WHERE principal=?",(bytes(32),principal))
                    observe_continue(w,"apply-between-items-v1",code=1)
                    assert read_rows(w.proposals,"SELECT commit_id FROM turn_proposal_delivery") == [(None,)]
                    with sqlite3.connect(w.catalog_db) as db:
                        db.execute("UPDATE receipts SET fingerprint=? WHERE principal=?",(fingerprint,principal))
                    changed = w.message.rsplit(" ",1)[0] + " " + b"changed".hex()
                    hashed = hashlib.sha256(lp("noko.turn.message.v1") + lp(changed)).hexdigest()
                    with sqlite3.connect(w.proposals) as db:
                        persisted = db.execute("SELECT digest FROM proposals").fetchone()[0]
                        db.execute("UPDATE proposals SET digest=?",(hashed,))
                        db.execute("UPDATE turn_proposal_binding SET message=?",(changed,))
                    observe_continue(w,"apply-between-items-v1",code=1)
                    assert read_rows(w.proposals,"SELECT commit_id FROM turn_proposal_delivery") == [(None,)]
                    with sqlite3.connect(w.proposals) as db:
                        db.execute("UPDATE proposals SET digest=?",(persisted,))
                        db.execute("UPDATE turn_proposal_binding SET message=?",(w.message,))
                    # Wait for equality with the original lease. Reconciliation
                    # still returns the immutable receipt for sequence two.
                    time.sleep(max(0,w.deadline-time.time()))
                barrier = threading.Barrier(2)
                def deliver():
                    barrier.wait(timeout=10)
                    return w.decide("continue",code=None)
                with ThreadPoolExecutor(max_workers=2) as pool:
                    first, second = pool.submit(deliver), pool.submit(deliver)
                    exits = [first.result(timeout=20).returncode,second.result(timeout=20).returncode]
                assert 0 in exits and set(exits) <= {0,1},exits
            after = later if point == "apply-after-commit-v1" else check_published(w,before)
            observe_continue(w,"apply-between-items-v1")
            assert w.catalog_state() == after and w.counts() == (1,1,1,1,1) and w.launch_count() == 1
            assert read_rows(w.proposals,"SELECT version,revision FROM turn_proposal_delivery") == [(2,2)]


def predicate_control(control, scratch,binary,forge,consumer):
    options = {"expiry": 10} if control == "live" else {}
    with world(scratch,binary,forge,consumer,**options) as w:
        w.produce()
        original = w.catalog_state()
        if control == "live":
            time.sleep(max(0,w.expiry-time.time()))
            result = w.decide("confirm",code=None)
            seen = w.counts()
            if result.returncode == 0 and seen == (1,1,1,1,0) and w.catalog_state() == original:
                raise SystemExit("detected mutation: live expiry was ignored")
            assert result.returncode == 1 and seen == (1,0,0,0,0)
            return
        w.decide("confirm")
        assert w.counts() == (1,1,1,1,0) and w.catalog_state() == original
        if control == "token":
            with sqlite3.connect(w.proposals) as db:
                db.execute("UPDATE approval_tokens SET grant_id=?",(secrets.token_hex(16),))
            result = w.decide("continue",code=None)
            if result.returncode == 0 and len(w.catalog_state()[1]) == len(original[1]) + 1:
                raise SystemExit("detected mutation: a different token authorized publication")
            assert result.returncode == 1 and w.catalog_state() == original
            return
        if control == "receipt":
            cut_continue(w,"apply-after-commit-v1")
            committed = check_published(w,original)
            assert read_rows(w.proposals,"SELECT commit_id FROM turn_proposal_delivery") == [(None,)]
            result = w.decide("continue",code=None)
            if result.returncode == 1 and w.catalog_state() == committed:
                raise SystemExit("detected mutation: an immutable receipt stayed unresolved")
            assert result.returncode == 0 and w.catalog_state() == committed
            return
        result = w.decide("continue",code=None)
        if result.returncode == 1 and w.catalog_state() == original and w.counts() == (1,1,1,1,1):
            raise SystemExit("detected mutation: prepared command did not publish")
        assert result.returncode == 0
        check_published(w,original)


if __name__ == "__main__":
    target, scratch, binary, forge, consumer, *extra = sys.argv[1:]
    inputs = tuple(Path(p).resolve() for p in (scratch,binary,forge,consumer))
    if target == "local":
        turn_proposes_workflow(*inputs, parent=Path(extra[0]).resolve() if extra else None)
        proposal_confirm_vs_dismiss_changed_target(*inputs)
        approved_effect_recover(*inputs)
    elif target == "service":
        concurrent_decisions(*inputs)
    elif target == "producer":
        turn_proposes_workflow(*inputs, parent=Path(extra[0]).resolve() if extra else None)
    elif target == "effect":
        approved_effect_recover(*inputs)
    elif target == "lease":
        removed_lease(*inputs)
    elif target in ("live", "token", "delivery", "receipt"):
        predicate_control(target,*inputs)
    else:
        raise SystemExit("unknown turn proposal case")
