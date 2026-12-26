"""Prepare private synthetic stores for the root result export checks.

Usage: python prepare.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_DIR

The production writer (`noko workflow run --store`) seeds every store, using
the offline scripted Claude fixture. No network, provider or credential is
used. Writes DIR/manifest.txt for the native tests, with paths relative to DIR so
that DIR may contain spaces. Expected bytes are
authored here from the workflow text, never read back from a store.
Standard library only. Also imported by check.py.
"""
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ENV = {"PATH": "/usr/bin:/bin"}
AGENT_REPLY = "green ☃"
SECOND_REPLY = "second ☃ reply"
LITERAL_TEXT = "héllo ☃ \"q\" \\ end\n\ttab"
JOIN_ITEMS = ["a" * 2000 + "é", "b\"c\\d☃\n" + "z" * 1500, "q" * 2400]


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def wf(nodes, steps, transitions):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": nodes, "steps": steps, "transitions": transitions}


def local(src, dst):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst}}


def join_oracle(items):
    """Compact array. Only quote, backslash and control bytes are escaped."""
    out = "["
    for n, item in enumerate(items):
        out += ("," if n else "") + '"'
        for ch in item:
            if ch in '"\\':
                out += "\\" + ch
            elif ord(ch) < 0x20:
                out += "\\u%04x" % ord(ch)
            else:
                out += ch
        out += '"'
    return (out + "]").encode()


def workflows():
    join = wf([lit("seed", "go"), {"id": "copy", "kind": "pass"}],
              [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "copy"}, {"id": "end", "nodeId": "copy"}],
              [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                 "fanoutDecl": {"items": JOIN_ITEMS, "concurrency": 2}}}])
    return {
        "literal": (wf([lit("seed", LITERAL_TEXT)], [{"id": "start", "nodeId": "seed"}], []),
                    LITERAL_TEXT.encode()),
        "pass": (wf([lit("seed", LITERAL_TEXT), {"id": "cp", "kind": "pass"}],
                    [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "cp"}], [local("start", "end")]),
                 LITERAL_TEXT.encode()),
        "agent": (wf([lit("ask", "ask"), {"id": "ag", "kind": "agent"}],
                     [{"id": "start", "nodeId": "ask"}, {"id": "a", "nodeId": "ag"}], [local("start", "a")]),
                  AGENT_REPLY.encode()),
        "join": (join, join_oracle(JOIN_ITEMS)),
        # Two result files: the second agent's prompt is the first one's reply.
        "agents": (wf([lit("ask", "ask"), {"id": "ag", "kind": "agent"}],
                      [{"id": "start", "nodeId": "ask"}, {"id": "a", "nodeId": "ag"}, {"id": "b", "nodeId": "ag"}],
                      [local("start", "a"), local("a", "b")]),
                   SECOND_REPLY.encode()),
        "failed": (wf([lit("seed", "go"), {"id": "bad", "kind": "fail"}],
                      [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "bad"}], [local("start", "end")]),
                   None),
    }


# name, workflow, run id. The swap_* stores are mutated only by their own test.
CASES = [("literal", "literal", 11), ("pass", "pass", 12), ("agent", "agent", 13), ("join", "join", 14),
         ("failed", "failed", 15), ("swap_receipt", "literal", 21), ("swap_source", "literal", 22),
         ("swap_blob", "agent", 23), ("swap_binding", "literal", 24),
         ("swap_journal", "literal", 25), ("swap_source_same", "literal", 26), ("agents", "agents", 16),
         ("swap_result_same", "agent", 27)]


class Fixture:
    def __init__(self, binary, out):
        self.binary = str(binary)
        self.out = Path(out)
        self.out.mkdir(parents=True)
        self.home = self.out / "home"
        self.home.mkdir()
        self.wd = self.out / "wd"
        self.wd.mkdir()
        claude = self.out / "claude"
        claude.write_text(f"#!{sys.executable}\n" + (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text())
        claude.chmod(0o755)
        self.claude = claude
        (self.home / "script.json").write_text(json.dumps({
            "rules": [{"prompt": "ask", "action": "reply", "text": AGENT_REPLY},
                      {"prompt": AGENT_REPLY, "action": "reply", "text": SECOND_REPLY}],
            "default": {"action": "exit", "code": 93}}))
        self.stores = {}
        self.expected = {}
        self.ids = {}
        self.flows = {}

    def relative(self, path):
        return path.relative_to(self.out).as_posix()

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home)]

    def seed(self, name, flow_name, run_id):
        flow, expected = workflows()[flow_name]
        store = self.out / "stores" / name
        store.mkdir(parents=True, mode=0o700)
        os.chmod(store, 0o700)
        path = self.out / "flows" / f"{name}.json"
        path.parent.mkdir(exist_ok=True)
        path.write_text(json.dumps(flow))
        # An agent-free plan with a launch grant is denied, so only agent plans get one.
        grant = self.grant() if any(n["kind"] == "agent" for n in flow["nodes"]) else []
        done = subprocess.run([self.binary, "workflow", "run", "--store", str(store), "--run-id", str(run_id),
                               *grant, str(path)], capture_output=True, text=True, env=ENV, timeout=60)
        if (done.returncode == 0) != (expected is not None):
            raise SystemExit(f"seed {name}: unexpected exit {done.returncode}")
        self.stores[name], self.ids[name], self.expected[name], self.flows[name] = store, run_id, expected, path
        return store

    def host(self, name):
        return self.stores[name] / f"h-{self.ids[name]:016x}"

    def build(self):
        for name, flow, run_id in CASES:
            self.seed(name, flow, run_id)
        manifest = []
        for name, _, _ in CASES:
            expected = self.out / "expected" / name
            expected.parent.mkdir(exist_ok=True)
            expected.write_bytes(self.expected[name] or b"")
            # Fields are split at spaces, so paths are relative to the fixture directory.
            manifest.append(f"case {name} {self.ids[name]} {self.relative(self.stores[name])} {self.relative(expected)}")
        for name, target, flip in (("swap_receipt", "receipt", None), ("swap_binding", "binding", None), ("swap_journal", "journal", None),
                                   ("swap_source", "source", (b"start", b"stars")),
                                   ("swap_source_same", "source", None),
                                   ("swap_blob", None, (b"green", b"hreen")),
                                   ("swap_result_same", None, None)):
            if name == "swap_journal":
                run_dir = self.stores[name] / f"{self.ids[name]:016x}"
                data = bytearray((run_dir / "journal").read_bytes())
                data[len(data) // 2] ^= 0x01
                nxt = run_dir / "journal.next"
                nxt.write_bytes(bytes(data))
                nxt.chmod(0o600)
                manifest.append(f"swap {name} {self.relative(nxt)} {self.relative(run_dir / 'journal')}")
                continue
            host = self.host(name)
            if target is None:
                target = next(p.name for p in host.glob("r-*"))
            data = (host / target).read_bytes()
            if flip:
                assert data.count(flip[0]) >= 1
                data = data.replace(flip[0], flip[1], 1)
            nxt = host / (target + ".next")
            nxt.write_bytes(data)
            nxt.chmod(0o600)
            manifest.append(f"swap {name} {self.relative(nxt)} {self.relative(host / target)}")
        (self.out / "manifest.txt").write_text("\n".join(manifest) + "\n")


if __name__ == "__main__":
    if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
        sys.exit("usage: prepare.py ABSOLUTE_NOKO_BINARY ABSOLUTE_NEW_DIR")
    Fixture(sys.argv[1], sys.argv[2]).build()
