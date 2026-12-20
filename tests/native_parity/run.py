#!/usr/bin/env python3
"""Native parity driver. Unsupported journeys must never produce success evidence."""
import sys
import re
import json
import hashlib
import struct
import subprocess
import os
import fcntl
import signal
from pathlib import Path


def main(argv):
    if len(argv) < 2:
        print('usage: run.py OUTPUT_DIRECTORY CASE [CASE ...]', file=sys.stderr)
        return 2
    folder = Path(argv[0])
    if not folder.is_dir() or any(folder.iterdir()):
        print('output directory must exist and be empty', file=sys.stderr)
        return 2
    cases = argv[1:]
    if any(not re.fullmatch(r'[A-Za-z0-9_.-]+', case) or case in ('.', '..') for case in cases):
        print('invalid case ID', file=sys.stderr)
        return 2
    if len(set(cases)) != len(cases):
        print('duplicate case ID', file=sys.stderr)
        return 2
    root = Path(__file__).resolve().parents[2]
    folder = folder.resolve(strict=True)
    failed = False
    binary = root / ".raven/bin/noko"
    build = None
    if any(case in cases for case in ("Cli.workflow.run", "Cli.workflow.validate", "Cli.session.status")):
        build = subprocess.run(["mise", "exec", "--", "odin", "build", "odin/cmd/noko",
                                "-vet", "-vet-packages:main", "-out:.raven/bin/noko"],
                               cwd=root, capture_output=True, text=True)
    if "Cli.workflow.run" in cases:
        log = [f"build exit {build.returncode}\n{build.stdout}{build.stderr}"]
        try:
            if build.returncode:
                raise AssertionError("build failed")
            store = folder / "workflow-run"
            store.mkdir(mode=0o700)
            fixture = json.loads((root / "examples/workflows/fanout.json").read_text())
            plan = store / "plan.json"
            plan.write_text(json.dumps(fixture))
            expected = [
                (0, json.dumps(fixture["transitions"][0]["target"]["fanoutDecl"]["items"], separators=(",", ":")) + "\n", ""),
                (1, "", "noko: workflow run: step_limit\n"),
                (1, "", "noko: workflow run: invalid_json\n"),
                (1, "", "noko: workflow run: invalid_plan\n"),
            ]
            observed = []
            for index in range(4):
                if index == 2:
                    plan.write_text("{")
                elif index == 3:
                    plan.write_text(json.dumps(dict(fixture, entryStepId="missing")))
                args = [str(binary), "workflow", "run"]
                if index == 1:
                    args += ["--max-steps", "3"]
                result = subprocess.run(args + [str(plan)], cwd=root, env={}, capture_output=True, text=True, timeout=30)
                actual = (result.returncode, result.stdout, result.stderr)
                observed.append(actual)
                log.append(f"case {index}: {actual!r}\n")
                if actual != expected[index]:
                    raise AssertionError(f"case {index}: expected {expected[index]!r}, got {actual!r}")
            evidence = dict(case="Cli.workflow.run", backend="Cli", passed=True,
                            actions=["run valid fanout", "enforce step limit", "reject malformed JSON", "reject missing entry"],
                            expected=expected, observed=observed, exitCode=0)
            (folder / "Cli.workflow.run.json").write_text(json.dumps(evidence) + "\n")
        except (AssertionError, OSError, subprocess.TimeoutExpired) as exc:
            log.append(f"failure: {exc}\n")
            print(f"Cli.workflow.run: failure: {exc}", file=sys.stderr)
            failed = True
        (folder / "Cli.workflow.run.log").write_text("".join(log))
    if "Cli.workflow.validate" in cases:
        case = "Cli.workflow.validate"
        log = []
        try:
            log.append(f"build exit {build.returncode}\n{build.stdout}{build.stderr}")
            if build.returncode:
                raise AssertionError("build failed")
            work = folder / "workflow-validate"
            work.mkdir(mode=0o700)
            plan = work / "plan.json"
            fixture = (root / "examples/workflows/fanout.json").read_bytes()
            revision = hashlib.sha256(fixture).digest()
            instance = hashlib.sha256(b"noko-instance-1" + revision + struct.pack(">I", 0)).hexdigest()
            line = json.dumps({"revision": revision.hex(), "instance": instance, "maxIssues": 256}, separators=(",", ":")) + "\n"
            invalid = json.dumps(dict(json.loads(fixture), entryStepId="missing")).encode()
            entry_offset = invalid.index(b'"missing"')
            expected = [(0, line, ""), (1, "", "noko: workflow: Syntax Invalid_Json None $.member[0]@1\n"),
                        (2, "", "noko: workflow: usage\n"),
                        (1, "", f"noko: workflow: Graph Missing_Entry None $.entryStepId@{entry_offset}\n")]
            observed = []
            for index in range(4):
                plan.write_bytes(b"{" if index == 1 else invalid if index == 3 else fixture)
                args = [str(binary), "workflow", "validate"]
                if index != 2:
                    args.append("--file")
                result = subprocess.run(args + [str(plan)], cwd=root, env={}, capture_output=True, text=True, timeout=30)
                actual = (result.returncode, result.stdout, result.stderr)
                observed.append(actual)
                log.append(f"case {index}: {actual!r}\n")
                if actual != expected[index]:
                    raise AssertionError(f"case {index}: expected {expected[index]!r}, got {actual!r}")
            evidence = dict(case=case, backend="Cli", passed=True, actions=["validate fixture", "reject malformed JSON", "reject missing file flag", "reject missing entry"], expected=expected, observed=observed, exitCode=0)
            (folder / (case + ".json")).write_text(json.dumps(evidence) + "\n")
        except (AssertionError, OSError, subprocess.TimeoutExpired) as exc:
            log.append(f"failure: {exc}\n")
            print(f"{case}: failure: {exc}", file=sys.stderr)
            failed = True
        (folder / (case + ".log")).write_text("".join(log))
    if "Cli.session.status" in cases:
        case = "Cli.session.status"
        log = [f"build exit {build.returncode}\n{build.stdout}{build.stderr}"]
        observed = []
        try:
            if build.returncode:
                raise AssertionError("build failed")
            store = folder / "session-status"
            store.mkdir(mode=0o700)
            plan = folder / "session-plan.json"
            fixture = (root / "examples/workflows/fanout.json").read_bytes()
            plan.write_bytes(fixture)
            def invoke(label, args):
                result = subprocess.run([str(binary), *args], cwd=root, env={},
                                        capture_output=True, text=True, timeout=30)
                actual = (result.returncode, result.stdout, result.stderr)
                log.append(f"{label}: {actual!r}\n")
                observed.append([label, *actual])
                return result

            def snapshot():
                entries = [store, *sorted(store.rglob("*"))]
                return [(str(p.relative_to(store)), p.lstat().st_ino,
                         p.lstat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                        for p in entries]

            def read(label, args, code):
                before = snapshot()
                result = invoke(label, ["session", "status", *args])
                if snapshot() != before:
                    raise AssertionError(f"{label}: read changed store")
                if result.returncode != code or (code and (result.stdout or not result.stderr)):
                    raise AssertionError(f"{label}: unexpected result")
                return result

            driver = root / ".raven/bin/runhost-driver"
            driver_build = subprocess.run(
                ["mise", "exec", "--", "odin", "build", "odin/runhost/tests/driver",
                 "-define:RUNHOST_DRIVER=true", f"-out:{driver}"],
                cwd=root, capture_output=True, text=True, timeout=120)
            log.append(f"driver build exit {driver_build.returncode}\n{driver_build.stdout}{driver_build.stderr}")
            if driver_build.returncode:
                raise AssertionError("driver build failed")
            live_store = folder / "session-live"
            live_store.mkdir(mode=0o700)
            live_args = ["9", "--store", str(live_store), "--output", "json"]
            process = subprocess.Popen(
                [str(driver), "run", "--store", str(live_store), "--run-id", "9", str(plan)],
                cwd=root, env={"RH_PAUSE_POINT": "after_create"},
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            def watchdog(signum, frame):
                raise TimeoutError("driver did not stop")
            previous_handler = signal.signal(signal.SIGALRM, watchdog)
            try:
                signal.alarm(30)
                _, status = os.waitpid(process.pid, os.WUNTRACED)
                signal.alarm(0)
                if not os.WIFSTOPPED(status) or os.WSTOPSIG(status) != signal.SIGSTOP:
                    process.returncode = os.waitstatus_to_exitcode(status)
                    out, err = process.communicate()
                    log.append(f"live driver exit {process.returncode}: {out!r} {err!r}\n")
                    raise AssertionError(f"driver did not pause: {status}")
                live_receipt = live_store / "h-0000000000000009" / "receipt"
                stale_receipt = live_receipt.read_bytes()
                live_journal = live_store / "0000000000000009" / "journal"
                live_seal = live_journal.read_bytes()[-80:]
                if live_seal[:8] != b"NOKOEND1" or hashlib.sha256(live_seal[:48]).digest() != live_seal[48:]:
                    raise AssertionError("invalid live journal seal")
                before = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                           p.read_bytes() if p.is_file() else None)
                          for p in [live_store, *sorted(live_store.rglob("*"))]]
                live = invoke("live head", ["session", "status", *live_args])
                after = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                          p.read_bytes() if p.is_file() else None)
                         for p in [live_store, *sorted(live_store.rglob("*"))]]
                if before != after or live.returncode or live.stderr:
                    raise AssertionError("live session read failed or changed store")
                session = json.loads(live.stdout)["session"]
                if (session["sessionId"] != "9" or session["terminal"] is not None or
                    session["revision"] != str(int.from_bytes(live_seal[8:16], "little")) or
                    session["digest"] != live_seal[16:48].hex() or
                    session["definition"] != hashlib.sha256(fixture).hexdigest()):
                    raise AssertionError(f"live head mismatch: {session!r}")
                # Keep the binding and identity unchanged while replacing the
                # revision-one journal with a valid different header.
                original_live_image = live_journal.read_bytes()
                if len(original_live_image) != 224 or int.from_bytes(live_seal[8:16], "little") != 1:
                    raise AssertionError("expected revision-one fixture")
                changed = bytearray(original_live_image)
                changed[84:88] = (255).to_bytes(4, "little")
                changed[112:144] = hashlib.sha256(changed[:112]).digest()
                changed[160:192] = changed[112:144]
                changed[192:224] = hashlib.sha256(changed[144:192]).digest()
                alternate = bytearray(stale_receipt)
                alternate[248:280] = changed[112:144]
                alternate[733:] = hashlib.sha256(alternate[:733]).digest()
                live_journal.write_bytes(changed)
                live_receipt.write_bytes(alternate)
                before = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                           p.read_bytes() if p.is_file() else None)
                          for p in [live_store, *sorted(live_store.rglob("*"))]]
                mismatch = invoke("valid nonidentity header mismatch", ["session", "status", *live_args])
                after = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                          p.read_bytes() if p.is_file() else None)
                         for p in [live_store, *sorted(live_store.rglob("*"))]]
                if mismatch.returncode != 1 or mismatch.stdout or not mismatch.stderr or before != after:
                    raise AssertionError("valid header mismatch was not rejected read-only")
                live_journal.write_bytes(original_live_image)
                live_receipt.write_bytes(stale_receipt)
                process.send_signal(signal.SIGCONT)
                out, err = process.communicate(timeout=30)
                log.append(f"live driver exit {process.returncode}: {out!r} {err!r}\n")
                if process.returncode or err or json.loads(out)["terminal"]["cause"] != "succeeded":
                    raise AssertionError("live driver did not complete")
                live_receipt.write_bytes(stale_receipt)
                before = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                           p.read_bytes() if p.is_file() else None)
                          for p in [live_store, *sorted(live_store.rglob("*"))]]
                stale = invoke("stale receipt", ["session", "status", *live_args])
                after = [(str(p.relative_to(live_store)), p.lstat().st_ino, p.lstat().st_mtime_ns,
                          p.read_bytes() if p.is_file() else None)
                         for p in [live_store, *sorted(live_store.rglob("*"))]]
                if stale.returncode != 1 or stale.stdout or before != after:
                    raise AssertionError("stale receipt was not rejected read-only")
            finally:
                signal.alarm(0)
                signal.signal(signal.SIGALRM, previous_handler)
                if process.poll() is None:
                    process.kill()
                    out, err = process.communicate()
                    log.append(f"live driver cleanup exit {process.returncode}: {out!r} {err!r}\n")

            run = invoke("seed", ["workflow", "run", "--store", str(store),
                                  "--run-id", "7", str(plan)])
            if run.returncode or run.stderr:
                raise AssertionError("durable fanout failed")
            view = json.loads(run.stdout)
            host = store / "h-0000000000000007"
            journal = store / "0000000000000007" / "journal"
            receipt = host / "receipt"
            image = journal.read_bytes()
            seal = image[-80:]
            if seal[:8] != b"NOKOEND1" or hashlib.sha256(seal[:48]).digest() != seal[48:]:
                raise AssertionError("invalid fixture seal")
            revision = str(int.from_bytes(seal[8:16], "little"))
            digest = seal[16:48].hex()
            if (view["revision"], view["digest"], view["definition"]) != (
                    revision, digest, hashlib.sha256(fixture).hexdigest()):
                raise AssertionError("fixture head mismatch")
            # The no-grant policy uses the boot UUID and start time recorded at
            # admission; all remaining fields are the CLI defaults for this run.
            binding = (host / "binding").read_bytes()
            start_ms = int.from_bytes(image[88:96], "little")
            policy_input = (b"noko-local-v1/runhost-1/claude-code/deny-all/no-tools" +
                            hashlib.sha256(b"\x00").digest() + binding[152:168] +
                            (256).to_bytes(4, "little") + start_ms.to_bytes(8, "little") +
                            (300000).to_bytes(8, "little") + (0).to_bytes(8, "little"))
            expected_policy = hashlib.sha256(policy_input).hexdigest()
            fixture_plan = json.loads(fixture)
            items = fixture_plan["transitions"][0]["target"]["fanoutDecl"]["items"]
            sink = json.dumps(items, separators=(",", ":"), ensure_ascii=False).encode()
            final_attempt = len(items) + 2  # start, fanout items, end
            expected_terminal = {"cause": "succeeded",
                                 "decisive": [str(len(items) + 2),
                                              str(next(i for i, step in enumerate(fixture_plan["steps"])
                                                       if step["id"] == "end")), "0", "0", str(final_attempt)],
                                 "sink": {"size": str(len(sink)), "hash": hashlib.sha256(sink).hexdigest()},
                                 "uncertain": []}
            args = ["7", "--store", str(store)]
            def matching(label):
                result = read(label, args + ["--output", "json"], 0)
                session = json.loads(result.stdout)["session"]
                expected = {"sessionId": "7", "revision": revision,
                            "definition": hashlib.sha256(fixture).hexdigest(), "policy": expected_policy,
                            "digest": digest, "terminal": expected_terminal}
                if session != expected:
                    raise AssertionError(f"{label}: {session!r} != {expected!r}")
                if result.stderr:
                    raise AssertionError(f"{label}: unexpected stderr")
            matching("matching head")
            read("unknown session", ["8", "--store", str(store)], 1)
            text = read("text", args, 0)
            if not text.stdout or text.stderr or revision not in text.stdout or digest not in text.stdout:
                raise AssertionError("text projection missing head")
            plan.unlink()
            (host / "source").unlink()
            matching("missing sources")
            with (store / "owner.lock").open("r+b") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                matching("locked owner")
                busy = invoke("workflow busy", ["workflow", "status", "--store", str(store), "--run-id", "7"])
                if busy.returncode != 1 or busy.stdout or "busy" not in busy.stderr.lower():
                    raise AssertionError("workflow status did not report busy")
            read("bad usage", ["7", "--store"], 2)
            saved = receipt.read_bytes()
            receipt.unlink()
            read("missing receipt", args, 1)
            receipt.write_bytes(saved)
            receipt.chmod(0o600)
            receipt.write_bytes(saved[:-1] + bytes([saved[-1] ^ 1]))
            read("malformed receipt", args, 1)
            # Preserve a canonical receipt envelope while changing its claimed head.
            wrong_head = bytearray(saved)
            wrong_head[248] ^= 1
            wrong_head[733:] = hashlib.sha256(wrong_head[:733]).digest()
            receipt.write_bytes(wrong_head)
            read("valid receipt with wrong head", args, 1)
            receipt.write_bytes(saved)
            journal.rename(journal.with_name("journal.saved"))
            read("missing journal", args, 1)
            journal.with_name("journal.saved").rename(journal)
            binding = host / "binding"
            original_binding = binding.read_bytes()
            binding.write_bytes(original_binding[:-1] + bytes([original_binding[-1] ^ 1]))
            read("binding mismatch", args, 1)
            binding.write_bytes(original_binding)
            # Re-encode a valid alternate definition in both binding and receipt.
            # The journal remains intact and is the authority for its header.
            alternate_binding = bytearray(original_binding)
            alternate_binding[28] ^= 1  # header identity definition
            alternate_binding[120:152] = hashlib.sha256(alternate_binding[8:120]).digest()
            alternate_binding[200:232] = hashlib.sha256(alternate_binding[:200]).digest()
            alternate_receipt = bytearray(saved)
            alternate_receipt[8:240] = alternate_binding
            alternate_receipt[296] ^= 1  # terminal identity definition
            alternate_receipt[377] ^= 1  # decisive key identity definition
            alternate_receipt[733:] = hashlib.sha256(alternate_receipt[:733]).digest()
            binding.write_bytes(alternate_binding)
            receipt.write_bytes(alternate_receipt)
            read("valid alternate binding header", args, 1)
            binding.write_bytes(original_binding)
            receipt.write_bytes(saved)
            journal.write_bytes(image[:20] + bytes([image[20] ^ 1]) + image[21:])
            read("header mismatch", args, 1)
            journal.write_bytes(image[:144] + bytes([image[144] ^ 1]) + image[145:])
            read("chain corruption", args, 1)
            journal.write_bytes(image)
            evidence = dict(case=case, backend="Cli", passed=True,
                            actions=[row[0] for row in observed],
                            expected=["live head", "valid nonidentity header mismatch", "stale receipt", "seed", "matching head", "unknown session", "text",
                                      "missing sources", "locked owner", "workflow busy",
                                      "bad usage", "missing receipt", "malformed receipt",
                                      "valid receipt with wrong head", "missing journal",
                                      "binding mismatch", "valid alternate binding header", "header mismatch", "chain corruption"],
                            observed=[row[0] for row in observed], exitCode=0)
            (folder / (case + ".json")).write_text(json.dumps(evidence) + "\n")
        except (AssertionError, OSError, ValueError, KeyError, TimeoutError, subprocess.TimeoutExpired) as exc:
            log.append(f"failure: {exc}\n")
            print(f"{case}: failure: {exc}", file=sys.stderr)
            failed = True
        (folder / (case + ".log")).write_text("".join(log))
    for case in cases:
        if case not in ("Cli.workflow.run", "Cli.workflow.validate", "Cli.session.status"):
            print(f'{case}: no native journey implemented', file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
