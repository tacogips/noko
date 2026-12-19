#!/usr/bin/env python3
"""Offline acceptance for the Codex route in both commands (codexturn design).

Builds odin/cmd/noko, drives it with tests/fake_codex.py under a
checkout-hashed scratch dir, and asserts exact exit/stdout/stderr plus the
fake's independent exec/prompt/env records. No network, no live provider.
"""
import copy, json, os, pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]


def run(cmd, **kw):
    kw.setdefault("timeout", 120)
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, **kw)


def find_quint():
    """Prefer the project tool pin and skip script wrappers and mise shims."""
    magics = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
    candidates = []
    mise = shutil.which("mise")
    if mise:
        result = run([mise, "which", "quint"])
        if result.returncode == 0 and result.stdout.strip():
            candidates.append(pathlib.Path(result.stdout.strip()))
    candidates.extend(pathlib.Path(entry) / "quint"
                      for entry in os.get_exec_path() if entry)
    for path in candidates:
        try:
            if not path.is_file() or not os.access(path, os.X_OK):
                continue
            real = path.resolve()
            if mise and real == pathlib.Path(mise).resolve():
                continue
            with real.open("rb") as handle:
                if handle.read(4) in magics:
                    return real
        except OSError:
            continue
    return None


def main():
    build_root = (ROOT / "scripts" / "odin_paths.py")
    out = subprocess.run([sys.executable, "-B", str(build_root)], cwd=ROOT,
                         capture_output=True, text=True, check=True)
    hashed = pathlib.Path(out.stdout.strip().splitlines()[-1])
    hashed.mkdir(parents=True, exist_ok=True)
    try:
        probe = hashed / ".probe"
        probe.write_text("x")
        probe.unlink()
    except OSError:
        hashed = ROOT / ".raven" / "codexturn-check-run"
        hashed.mkdir(parents=True, exist_ok=True)
    failures = []

    def check(name, cond, detail=""):
        print(f"{'ok' if cond else 'FAIL'}  {name} {detail}")
        if not cond:
            failures.append(name)

    with tempfile.TemporaryDirectory(dir=hashed, prefix="run.") as td:
        td = pathlib.Path(td)
        binary = td / "noko"
        r = run(["odin", "build", "odin/cmd/noko", "-vet",
                 "-vet-packages:main,aicli,flowrun,codexturn",
                 "-out:" + str(binary)])
        check("build", r.returncode == 0, r.stderr[-500:] if r.returncode else "")
        if r.returncode != 0:
            return 1

        # --- Lean proof (fixed, read-only) + Odin unit/differential tests ---
        # Lean/Odin differential: the named Lean witness theorems below must
        # exist verbatim in the fixed proof file, and the Odin tests
        # (test_lean_differential_witnesses etc.) assert the same boundary
        # outcomes against production code. Proofs are never edited here.
        lean_src = (ROOT / "odin/codexturn/proofs/Codexturn.lean").read_text()
        witnesses = ["assembleFit_exact_65536_plain",
                     "assembleFit_exact_65536_handover_max",
                     "assembleFit_65537_rejected",
                     "assembleFit_zero_prior_rejected",
                     "decDigits_u64_max",
                     "workflowTicket_valid",
                     "workflowTicket_step_no_wrap",
                     "workflowTicket_injective_serial"]
        missing_w = [w for w in witnesses if w not in lean_src]
        check("lean witness theorems present", not missing_w, f"missing={missing_w}")
        lean_code = "\n".join(l for l in lean_src.splitlines() if not l.lstrip().startswith("--"))
        check("lean no sorry/admit/native_decide",
              "sorry" not in lean_code and "admit" not in lean_code and "native_decide" not in lean_code)
        raven_bin = ROOT / ".raven" / "raven"
        if raven_bin.is_file():
            # HOME left alone: the elan toolchain resolves through it.
            r = run([str(raven_bin), "lean", "prove", "odin/codexturn/proofs/Codexturn.lean"], timeout=600)
            audit = re.search(r"axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, only propext/Classical.choice/Quot.sound\)",
                              r.stdout + r.stderr)
            check("lean prove", r.returncode == 0 and audit is not None,
                  (r.stdout + r.stderr)[-800:])
        else:
            check("lean prove", False, "missing pinned .raven/raven")
        # Unit tests incl. allocation-failure probes (first/second/sweep)
        # and the Lean differential witnesses. Both Odin modes.
        for label, extra in (("debug", []), ("speed", ["-o:speed"])):
            r = run(["odin", "test", "odin/codexturn", "-vet",
                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"] + extra)
            out = r.stdout + r.stderr
            check(f"odin test codexturn {label}",
                  r.returncode == 0 and "All tests were successful" in out,
                  out[-800:])


        # --- Package dependency boundaries (deps.py) ---
        def deps_check(name, entry, extra):
            r = run([sys.executable, "-B", ".agents/skills/odin-package-design/scripts/deps.py", entry, *extra])
            check(f"deps {name}", r.returncode == 0, (r.stdout + r.stderr)[-400:])
        deps_check("codexturn closure", "odin/codexturn",
                   ["--require", "odin/agentpolicy/worker", "--require", "vendor/miko/codex",
                    "--forbid", "odin/adapter", "--forbid", "odin/cliargs",
                    "--forbid", "odin/cmd/noko", "--forbid", "odin/aicli", "--forbid", "odin/flowrun"])
        deps_check("cliargs provider-free", "odin/cliargs",
                   ["--forbid", "vendor/miko/agent", "--forbid", "vendor/miko/codex", "--forbid", "vendor/miko/claude"])
        deps_check("aicli reaches codexturn", "odin/aicli", ["--require", "odin/codexturn"])
        deps_check("flowrun reaches codexturn", "odin/flowrun", ["--require", "odin/codexturn"])
        deps_check("cmd reaches codexturn", "odin/cmd/noko", ["--require", "odin/codexturn"])

        # --- Neighbour unit suites (bad-memory failures on) ---
        for pkg in ("odin/aicli", "odin/flowrun"):
            r = run(["odin", "test", pkg, "-vet", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                     "-define:ODIN_TEST_THREADS=1"])
            out = r.stdout + r.stderr
            check(f"neighbour tests {pkg}", r.returncode == 0 and "All tests were successful" in out, out[-600:])

        # --- Help/version/golden preservation (independent literals) ---
        help_outs = []
        for hargs in (["--help"], ["-h"], ["ai", "--help"], ["ai", "run", "--help"],
                      ["ai", "run", "--help", "--claude", "relative"]):
            r = run([str(binary), *hargs])
            help_outs.append(r.stdout)
            check(f"golden help {hargs}", r.returncode == 0 and r.stderr == "", f"{r.returncode} {r.stderr!r}")
        check("golden help one text", len(set(help_outs)) == 1 and help_outs[0].startswith("noko ai run:"),
              repr(help_outs[0][:80]) if help_outs else "")
        r = run([str(binary), "--version"])
        check("golden version", r.returncode == 0 and re.fullmatch(r"noko \S+ \(odin\)\n", r.stdout or "") is not None and r.stderr == "",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        r = run([str(binary), "workflow", "--help"])
        check("golden workflow --help",
              r.returncode == 0 and r.stdout == "usage: noko workflow inspect FILE\nInspect local JSON topology only. Does not validate executability.\n" and r.stderr == "",
              f"{r.returncode} {r.stdout!r}")
        serve_golden = (ROOT / "odin/flowrun/tests/serve_help.golden").read_text()
        r = run([str(binary), "workflow", "serve", "--help"])
        check("golden serve --help", r.returncode == 0 and r.stdout == serve_golden and r.stderr == "",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        r = run([str(binary), "workflow", "run", "--help"])
        check("golden workflow run --help",
              r.returncode == 0 and r.stdout == "usage: noko workflow run [--max-steps N] [--deadline-ms N] [--usage] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n" and r.stderr == "",
              f"{r.returncode} {r.stdout!r}")
        r = run([str(binary), "pdf", "--help"])
        check("golden pdf --help routing", r.returncode == 0 and bool(r.stdout) and r.stderr == "",
              f"{r.returncode} {r.stderr!r}")

        # --- Quint model + ITF replay with semantic negative controls ---
        def qrun(name, cmd):
            r = run(cmd)
            ok = r.returncode == 0
            check(name, ok, (r.stdout + r.stderr)[-800:] if not ok else "")
            return r

        quint = find_quint()
        raven = ROOT / ".raven" / "raven"
        spec = "odin/codexturn/model.qnt"
        directed = []
        random_traces = []
        replay_bin = None
        if quint is None or not raven.is_file():
            check("quint tools present", False, f"quint={quint} raven={raven}")
        else:
            qrun("quint check", [str(raven), "quint", "check", spec])
            ddir = td / "directed"
            ddir.mkdir(exist_ok=True)
            qrun("quint directed", [str(quint), "test", spec, "--match", "_run$", "--backend", "rust",
                                    "--seed=12345", "--out-itf", f"{ddir}/{{test}}.itf.json"])
            directed = sorted(ddir.glob("*_run.itf.json"))
            want = {"success_run", "denial_run", "pending_stop_run", "malformed_run",
                    "foreign_run", "ambiguous_run", "terminal_run", "provider_run",
                    "permission_run", "absent_usage_run", "premature_run", "tooluse_run",
                    "limit_run", "seal_run", "badreceipt_run"}
            got = {p.name[: -len(".itf.json")] for p in directed}
            check("quint directed set", got == want, f"{sorted(got)}")
            qrun("quint invariant", [str(quint), "run", spec, "--invariant=safe", "--max-samples=1000",
                                     "--max-steps=40", "--seed=12345", "--backend", "rust"])
            r = qrun("quint simulate", [str(raven), "quint", "simulate", spec, "safe", "120", "40", "12345"])
            m = re.search(r"^ITF directory (\S+)", r.stdout + r.stderr, re.M)
            if m:
                tdir = ROOT / m.group(1)
                random_traces = [p for p in sorted(tdir.glob("*.itf.json"))
                                   if len(json.loads(p.read_text()).get("states", [])) >= 2]
                check("quint random count", len(random_traces) == 120, str(len(random_traces)))
            else:
                check("quint random dir", False, "no ITF directory line")
            replay_bin = td / "replay"
            r = run(["odin", "build", "odin/codexturn/replay", "-vet", "-debug",
                     "-vet-packages:main,codexturn", "-out:" + str(replay_bin)])
            check("replay build", r.returncode == 0, r.stderr[-500:] if r.returncode else "")
            if r.returncode == 0 and directed and random_traces:
                replay_speed = td / "replay-speed"
                r2 = run(["odin", "build", "odin/codexturn/replay", "-vet",
                          "-vet-packages:main,codexturn", "-o:speed", "-out:" + str(replay_speed)])
                check("replay build speed", r2.returncode == 0, r2.stderr[-500:] if r2.returncode else "")
                for label, exe in (("debug", replay_bin), ("speed", replay_speed)):
                    for kind, traces in (("directed", directed), ("random", random_traces)):
                        rr = run([str(exe), *[str(x) for x in traces]])
                        want_line = f"Replayed {len(traces)} traces (codexturn) leaks=0 bad_frees=0"
                        check(f"replay {kind} {label}", rr.returncode == 0 and want_line in (rr.stdout + rr.stderr),
                              (rr.stdout + rr.stderr)[-400:])
                # Positive coverage over directed+random union.
                counts = {}
                def value(v):
                    if isinstance(v, dict) and "#bigint" in v:
                        return int(v["#bigint"])
                    if isinstance(v, dict):
                        return {k: value(x) for k, x in v.items()}
                    if isinstance(v, list):
                        return [value(x) for x in v]
                    return v
                for path in [*directed, *random_traces]:
                    for st_row in json.loads(path.read_text())["states"]:
                        row = value(st_row)
                        key = f"op:{row['inp']['op']}:{'accepted' if row['acc'] else 'refused'}"
                        counts[key] = counts.get(key, 0) + 1
                        if row["st"]["published"]:
                            counts["published"] = counts.get("published", 0) + 1
                required = ["op:init:accepted", "op:begin:accepted", "op:begin:refused",
                            "op:enter:accepted", "op:enter:refused", "op:observe:accepted",
                            "op:observe:refused", "op:finish:accepted", "op:finish:refused",
                            "op:stop:accepted", "op:stop:refused", "op:seal:accepted",
                            "op:seal:refused", "published"]
                missing = [k for k in required if counts.get(k, 0) < 1]
                check("replay coverage", not missing, f"missing={missing}")
                (td / "coverage.json").write_text(json.dumps(counts, indent=1, sort_keys=True))

                # Semantic negative controls: pristine passes, one-field mutant fails at predicted step/field.
                by_name = {p.name[: -len(".itf.json")]: p for p in directed}
                def load(name):
                    return json.loads(by_name[name].read_text())
                def first_state(trace, pred):
                    for i, srow in enumerate(trace["states"]):
                        if pred(value(srow)):
                            return i
                    raise KeyError(pred)
                def replay_once(name, doc=None, raw=None):
                    path = td / "mutants" / name
                    path.parent.mkdir(exist_ok=True)
                    path.write_bytes(raw if raw is not None else json.dumps(doc).encode())
                    rr = run([str(replay_bin), str(path)])
                    out = rr.stdout + rr.stderr
                    log = td / "replay-logs" / f"{name}.log"
                    log.parent.mkdir(exist_ok=True)
                    log.write_text(f"$ {replay_bin} {path}\n{out}\nexit {rr.returncode}\n")
                    return rr.returncode, out
                cases = []
                t = load("success_run")
                i = first_state(t, lambda srow: srow["inp"]["op"] == "finish" and srow["acc"])
                mm = copy.deepcopy(t)
                mm["states"][i]["st"]["entries"] = {"#bigint": "2"}
                cases.append(("entries", "success_run", mm, i, "finish", "field entries: expected 2 actual 1"))
                t = load("ambiguous_run")
                i = first_state(t, lambda srow: srow["inp"]["op"] == "finish" and srow["acc"])
                mm = copy.deepcopy(t)
                mm["states"][i]["st"]["code"] = "none"
                cases.append(("code", "ambiguous_run", mm, i, "finish", "field code: expected none actual ambiguous"))
                t = load("malformed_run")
                i = first_state(t, lambda srow: srow["inp"]["op"] == "observe" and not srow["acc"])
                mm = copy.deepcopy(t)
                mm["states"][i]["st"]["phase"] = "Active"
                cases.append(("phase", "malformed_run", mm, i, "observe", "field phase: expected Active actual Stopping"))
                t = load("terminal_run")
                i = first_state(t, lambda srow: srow["inp"]["op"] == "stop")
                mm = copy.deepcopy(t)
                mm["states"][i]["st"]["code"] = "cancelled"
                cases.append(("code", "terminal_run", mm, i, "stop", "field code: expected cancelled actual none"))
                for field, name, mutated, step, op, wanted in cases:
                    status, out = replay_once(f"{name}.{field}.clean.itf.json", doc=load(name))
                    pristine = status == 0 and f"Replayed 1 traces (codexturn) leaks=0 bad_frees=0" in out
                    check(f"negctl {name} pristine", pristine, out[:300])
                    if not pristine:
                        continue
                    status, out = replay_once(f"{name}.{field}.mutant.itf.json", doc=mutated)
                    first = out.splitlines()[0] if out.splitlines() else ""
                    good = (status == 1 and re.search(rf" step {step} action {op} kind STATE_MISMATCH", first)
                            and wanted in out)
                    check(f"negctl {name} {field} step{step}", good, f"{first} :: {out[:400]}")
                    # Restored control: pristine trace passes again after mutant rejection.
                    status, out = replay_once(f"{name}.{field}.restored.itf.json", doc=load(name))
                    check(f"negctl {name} restored",
                          status == 0 and "Replayed 1 traces (codexturn) leaks=0 bad_frees=0" in out,
                          out[:300])
                base = load("success_run")
                missing_acc = copy.deepcopy(base)
                del missing_acc["states"][2]["acc"]
                extra = copy.deepcopy(base)
                extra["states"][2]["surplus"] = True
                unknown = copy.deepcopy(base)
                unknown["states"][2]["inp"]["op"] = "frobnicate"
                outside = copy.deepcopy(base)
                outside["states"][2]["inp"]["t"]["serial"] = {"#bigint": "999"}
                empty = copy.deepcopy(base)
                empty["states"] = []
                junk = json.dumps(base).encode() + b" x"
                for name, kwargs, kind in (
                    ("missing-observation", {"doc": missing_acc}, "DECODE"),
                    ("surplus-variable", {"doc": extra}, "DECODE"),
                    ("unknown-operation", {"doc": unknown}, "DECODE"),
                    ("out-of-alphabet", {"doc": outside}, "DECODE"),
                    ("empty-run", {"doc": empty}, "BAD_TRACE"),
                    ("trailing-junk", {"raw": junk}, "PARSE"),
                ):
                    status, out = replay_once(f"success.{name}.clean.itf.json", doc=base)
                    if status != 0:
                        check(f"malformed {name} pristine", False, out[:300])
                        continue
                    status, out = replay_once(f"success.{name}.mutant.itf.json", **kwargs)
                    check(f"malformed {name}", status == 1 and f"kind {kind}" in out, out[:300])


        fake_src = ROOT / "odin/codexturn/tests/fake_codex.py"
        fake = td / "fake-codex"
        shutil.copyfile(fake_src, fake)
        fake.chmod(0o755)

        def scenario(name):
            ws = td / name
            (ws / "home").mkdir(parents=True)
            (ws / "chome").mkdir(parents=True)
            return ws

        def ai_args(ws, *extra, prompt="hello"):
            return [str(binary), "ai", "run", "--codex", str(fake),
                    "--authorize-launch", "--restricted-profile",
                    "--workdir", str(ws), "--home", str(ws / "home"),
                    "--codex-home", str(ws / "chome"), "--model", "gpt-test-1",
                    *extra, "--", prompt]

        def execs(ws):
            p = ws / "chome/execs.log"
            return len(p.read_text().splitlines()) if p.exists() else 0

        env = {k: v for k, v in os.environ.items()
               if k not in ("PATH", "HOME", "CODEX_HOME")}
        env["PATH"] = "/nonexistent-poison"
        env["SECRET_SENTINEL"] = "do-not-leak"

        # AI success + usage + scoped env.
        ws = scenario("ai-ok")
        r = run(ai_args(ws, "--usage"), env=env)
        check("ai ok exit", r.returncode == 0, r.stderr)
        check("ai ok stdout", r.stdout == "Hello\n", repr(r.stdout))
        check("ai ok usage line",
              "noko: codex usage serial=1 input=7 output=3 cached=0 total=42 "
              "reasoning=1 window=200000 cost_usd=?\n" in r.stderr, repr(r.stderr))
        check("ai ok execs", execs(ws) == 1)
        env_keys = (ws / "chome/env.log").read_text().strip() if (ws / "chome/env.log").exists() else ""
        check("ai scoped env",
              "HOME" in env_keys and "CODEX_HOME" in env_keys and
              "SECRET_SENTINEL" not in env_keys and "PATH" not in env_keys.split(","),
              env_keys)
        wire_log = (ws / "chome/wire.log").read_text() if (ws / "chome/wire.log").exists() else ""
        reqs = (ws / "chome/requests.log").read_text() if (ws / "chome/requests.log").exists() else ""
        check("ai wire requests verified", "wire-ok" in wire_log and "wire-bad" not in wire_log,
              repr(wire_log))
        check("ai wire ids sequence",
              '"id":1,"method":"initialize"' in reqs and '"method":"initialized"' in reqs
              and '"id":2,"method":"thread/start"' in reqs and '"id":3,"method":"turn/start"' in reqs,
              repr(reqs[:300]))

        # AI approved-json.
        ws = scenario("ai-appr")
        r = run(ai_args(ws, "--approved-json", prompt="APPROVE"), env=env)
        check("ai approved", r.returncode == 0 and r.stdout == '{"approved":true}\n',
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        appr_reqs = (ws / "chome/requests.log").read_text() if (ws / "chome/requests.log").exists() else ""
        check("ai approved outputSchema on wire",
              '"outputSchema":{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"],"additionalProperties":false}' in appr_reqs.replace(" ", ""),
              repr(appr_reqs[:400]))
        ws = scenario("ai-denyjson")
        r = run(ai_args(ws, "--approved-json", prompt="DENYJSON"), env=env)
        check("ai approved false is data", r.returncode == 0 and r.stdout == '{"approved":false}\n',
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")

        # --codex-help exact bytes, no discovery suffix.
        r = run([str(binary), "ai", "run", "--codex-help"])
        want = ("usage: noko ai run --codex PATH --authorize-launch --restricted-profile "
                "--workdir DIR --home DIR --codex-home DIR --model NAME "
                "[--deadline-ms N] [--usage] [--approved-json] (--prompt-stdin | -- PROMPT)\n"
                "--restricted-profile asserts a tool-disabled executable and isolated directories.\n")
        check("ai codex-help", r.returncode == 0 and r.stdout == want and r.stderr == "",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")

        # Missing --restricted-profile: usage before any child.
        ws = scenario("ai-missing")
        args = ai_args(ws)
        args.remove("--restricted-profile")
        r = run(args, env=env)
        check("ai missing restricted usage",
              r.returncode == 2 and r.stderr == "noko: ai run: usage\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Denied before child: HOME == CODEX_HOME (grammar valid, profile denied).
        ws = scenario("ai-denied")
        args = [str(binary), "ai", "run", "--codex", str(fake), "--authorize-launch",
                "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                "--codex-home", str(ws / "home"), "--model", "gpt-test-1", "--", "hello"]
        r = run(args, env=env)
        check("ai denied zero execs",
              r.returncode == 1 and r.stderr == "noko: ai run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Malformed event: exactly one exec, no retry, no stdout.
        ws = scenario("ai-malformed")
        r = run(ai_args(ws, prompt="MALFORMED"), env=env)
        check("ai malformed one exec",
              r.returncode == 1 and r.stdout == "" and execs(ws) == 1 and
              r.stderr == "noko: ai run: ambiguous\n",
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # ACK then EOF: ambiguous, no retry.
        ws = scenario("ai-ackeof")
        r = run(ai_args(ws, prompt="ACK_EOF"), env=env)
        check("ai ack-eof ambiguous one exec",
              r.returncode == 1 and r.stderr == "noko: ai run: ambiguous\n" and execs(ws) == 1,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Workflow branch: literal ask -> agent(green) -> collect pass.
        ws = scenario("wf-branch")
        plan = {
            "format": "noko-local-v1", "id": "demo", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "ask"},
                      {"id": "asker", "kind": "agent"},
                      {"id": "copy", "kind": "pass"},
                      {"id": "stop", "kind": "literal", "text": "stop"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "asker"},
                      {"id": "b", "nodeId": "copy"}, {"id": "c", "nodeId": "stop"}],
            "transitions": [
                {"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
                {"fromStepId": "a", "target": {"kind": "local", "toStepId": "b", "equals": "green"}},
                {"fromStepId": "a", "target": {"kind": "local", "toStepId": "c", "otherwise": True}},
            ],
        }
        pfile = ws / "plan.json"
        pfile.write_text(json.dumps(plan))
        wf = [str(binary), "workflow", "run", "--codex", str(fake), "--authorize-launch",
              "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
              "--codex-home", str(ws / "chome"), "--model", "gpt-test-1", "--usage",
              str(pfile)]
        r = run(wf, env=env)
        check("wf branch stdout", r.returncode == 0 and r.stdout == "green\n",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        check("wf branch execs", execs(ws) == 1)
        prompts = (ws / "chome/prompts.log").read_text() if (ws / "chome/prompts.log").exists() else ""
        check("wf branch prompt", prompts == "ask\n", repr(prompts))
        check("wf usage serial 2", "serial=2 input=7" in r.stderr or "serial=2" in r.stderr,
              repr(r.stderr))

        # Workflow --codex-help.
        r = run([str(binary), "workflow", "run", "--codex-help"])
        check("wf codex-help", r.returncode == 0 and r.stdout.startswith(
            "usage: noko workflow run --codex PATH") and r.stderr == "",
            f"{r.returncode} {r.stdout!r}")

        # Workflow without authority on agent plan: denied, zero execs.
        ws = scenario("wf-denied")
        p2 = ws / "plan.json"
        p2.write_text(json.dumps(plan))
        r = run([str(binary), "workflow", "run", str(p2)], env=env)
        check("wf denied no grant",
              r.returncode == 1 and r.stderr == "noko: workflow run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r}")


        import time as _time
        # Concurrent fanout: slow first item finishes after fast second;
        # join output stays in input order, children provably overlapped.
        def fanout_plan(items):
            return {
                "format": "noko-local-v1", "id": "fan", "entryStepId": "start",
                "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
                          {"id": "w", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
                "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"},
                          {"id": "end", "nodeId": "cp"}],
                "transitions": [{"fromStepId": "start", "target": {
                    "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                    "fanoutDecl": {"items": items, "concurrency": 2}}}],
            }
        def wf_codex_args(ws, pfile):
            return [str(binary), "workflow", "run", "--codex", str(fake), "--authorize-launch",
                    "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                    "--codex-home", str(ws / "chome"), "--model", "gpt-test-1", str(pfile)]
        ws = scenario("wf-fanout")
        pfile = ws / "plan.json"
        pfile.write_text(json.dumps(fanout_plan(["slow", "fast"])))
        t0 = _time.time()
        r = run(wf_codex_args(ws, pfile), env=env)
        fan_elapsed = _time.time() - t0
        check("wf fanout ordered join", r.returncode == 0 and r.stdout == '["slowdone","Hello"]\n',
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        check("wf fanout execs", execs(ws) == 2)
        timers = {}
        tpath = ws / "chome/timers.log"
        if tpath.exists():
            for line in tpath.read_text().splitlines():
                kind, prompt, _pid, ts = line.split(" ", 3)
                timers[(kind, prompt)] = float(ts)
        # Both children were live simultaneously (each started turn before
        # the other completed) and completion order inverted input order.
        # Rendezvous proof: slow completed only after fast started, fast
        # completed first, and the bounded elapsed rules out serialization
        # (a sequential slow child would wait out the fake's 5s barrier).
        rendezvous = ((ws / "chome/fast_started").exists() and (ws / "chome/slow_started").exists())
        overlap = (rendezvous and fan_elapsed < 6
                   and timers.get(("done", "'fast'"), 9e18) < timers.get(("done", "'slow'"), 0))
        check("wf fanout overlap reverse completion", overlap, f"{timers} elapsed={fan_elapsed:.1f}")

        # Fanout failure: malformed child fails fast, stalled sibling is
        # interrupted by teardown; bounded time, no partial output.
        import time as _time
        ws = scenario("wf-fanout-fail")
        pfile = ws / "plan.json"
        pfile.write_text(json.dumps(fanout_plan(["MALFORMED", "hang"])))
        t0 = _time.time()
        r = run(wf_codex_args(ws, pfile), env=env)
        elapsed = _time.time() - t0
        check("wf fanout failure bounded",
              r.returncode == 1 and r.stdout == "" and elapsed < 20 and execs(ws) == 2 and
              r.stderr == "noko: workflow run: ambiguous\n",
              f"{r.returncode} elapsed={elapsed:.1f} {r.stderr!r} execs={execs(ws)}")

        # Signal during a hanging AI turn: cancelled exit 130, fake reaped.
        import signal as _signal
        for sig_name, sig in (("TERM", _signal.SIGTERM), ("INT", _signal.SIGINT), ("HUP", _signal.SIGHUP)):
            ws = scenario(f"ai-signal-{sig_name}")
            proc = subprocess.Popen(
                ai_args(ws, "--deadline-ms", "30000", prompt="hang"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env=env, start_new_session=True)
            marker = ws / "chome/prompts.log"
            started = False
            for _ in range(100):
                if marker.exists() and "hang" in marker.read_text():
                    started = True
                    break
                if proc.poll() is not None:
                    break
                _time.sleep(0.05)
            check(f"ai signal {sig_name} marker", started)
            fake_pid = None
            pidfile = ws / "chome/pids.log"
            if pidfile.exists() and pidfile.read_text().strip():
                fake_pid = int(pidfile.read_text().splitlines()[-1])
            t0 = _time.time()
            try:
                os.killpg(proc.pid, sig)
            except ProcessLookupError:
                pass
            try:
                out, err = proc.communicate(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
                out, err = proc.communicate(timeout=5)
            elapsed = _time.time() - t0
            check(f"ai signal {sig_name} cancelled",
                  proc.returncode == 130 and err == "noko: ai run: cancelled\n" and elapsed < 15,
                  f"{proc.returncode} elapsed={elapsed:.1f} err={err!r}")
            alive = False
            if fake_pid:
                for _ in range(40):
                    try:
                        os.kill(fake_pid, 0)
                        alive = True
                    except ProcessLookupError:
                        alive = False
                        break
                    except PermissionError:
                        alive = True
                        break
                    _time.sleep(0.05)
            check(f"ai signal {sig_name} fake reaped", not alive, f"pid={fake_pid} alive={alive}")
            ints = (ws / "chome/interrupts.log").read_text() if (ws / "chome/interrupts.log").exists() else ""
            check(f"ai signal {sig_name} interrupt wire", "ok=True" in ints, repr(ints))



        # Ignored TERM: fake ignores SIGTERM; driver escalates to KILL and
        # the turn still ends cancelled, bounded, with the fake reaped.
        ws = scenario("ai-ignore-term")
        proc = subprocess.Popen(
            ai_args(ws, "--deadline-ms", "30000", prompt="ignore_term"),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=env, start_new_session=True)
        marker = ws / "chome/prompts.log"
        started = False
        for _ in range(100):
            if marker.exists() and "ignore_term" in marker.read_text():
                started = True
                break
            if proc.poll() is not None:
                break
            _time.sleep(0.05)
        check("ai ignore-term marker", started)
        fake_pid = None
        pidfile = ws / "chome/pids.log"
        if pidfile.exists() and pidfile.read_text().strip():
            fake_pid = int(pidfile.read_text().splitlines()[-1])
        t0 = _time.time()
        try:
            os.killpg(proc.pid, _signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            out, err = proc.communicate(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate(timeout=5)
        elapsed = _time.time() - t0
        check("ai ignore-term cancelled bounded",
              proc.returncode == 130 and err == "noko: ai run: cancelled\n" and elapsed < 15,
              f"{proc.returncode} elapsed={elapsed:.1f} err={err!r}")
        alive = False
        if fake_pid:
            for _ in range(40):
                try:
                    os.kill(fake_pid, 0)
                    alive = True
                except ProcessLookupError:
                    alive = False
                    break
                except PermissionError:
                    alive = True
                    break
                _time.sleep(0.05)
        check("ai ignore-term fake reaped", not alive, f"pid={fake_pid} alive={alive}")

        # Closed stdout pipe: output write fails (EPIPE), one exec, no retry.
        ws = scenario("ai-closed-pipe")
        proc = subprocess.Popen(ai_args(ws, prompt="hello"),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=env, start_new_session=True)
        proc.stdout.close()
        t0 = _time.time()
        try:
            _, err = proc.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            _, err = proc.communicate(timeout=5)
        elapsed = _time.time() - t0
        check("ai closed pipe fails bounded",
              proc.returncode == 1 and err == "noko: ai run: write_failed\n" and elapsed < 20 and execs(ws) == 1,
              f"{proc.returncode} elapsed={elapsed:.1f} err={err!r} execs={execs(ws)}")

        # Flooded child stdout: driver caps the session, teardown bounded.
        ws = scenario("ai-flood")
        t0 = _time.time()
        r = run(ai_args(ws, prompt="flood"), env=env, timeout=30)
        elapsed = _time.time() - t0
        check("ai flood bounded one exec",
              r.returncode == 1 and r.stdout == "" and elapsed < 30 and execs(ws) == 1 and
              r.stderr == "noko: ai run: ambiguous\n",
              f"{r.returncode} elapsed={elapsed:.1f} err={r.stderr!r} execs={execs(ws)}")

        # Static authority covers untaken routes and literal-only plans:
        # denied before any scheduler effect, zero execs, empty stdout.
        untaken = {
            "format": "noko-local-v1", "id": "u", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "x"}, {"id": "a", "kind": "agent"},
                      {"id": "stop", "kind": "literal", "text": "stop"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "s1", "nodeId": "seed"},
                      {"id": "ag", "nodeId": "a"}, {"id": "end", "nodeId": "stop"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "s1"}},
                            {"fromStepId": "s1", "target": {"kind": "local", "toStepId": "end", "equals": "x"}},
                            {"fromStepId": "s1", "target": {"kind": "local", "toStepId": "ag", "otherwise": True}},
                            {"fromStepId": "ag", "target": {"kind": "local", "toStepId": "end"}}]}
        ws = scenario("wf-untaken-denied")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(untaken))
        r = run([str(binary), "workflow", "run", "--codex", str(fake), "--authorize-launch",
                 "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                 "--codex-home", str(ws / "home"), "--model", "gpt-test-1", str(pfile)], env=env)
        check("wf untaken agent static denied",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: workflow run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")
        litonly = {"format": "noko-local-v1", "id": "lit", "entryStepId": "s",
                   "nodes": [{"id": "seed", "kind": "literal", "text": "hi"}],
                   "steps": [{"id": "s", "nodeId": "seed"}], "transitions": []}
        ws = scenario("wf-litonly-denied")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        r = run([str(binary), "workflow", "run", "--codex", str(fake), "--authorize-launch",
                 "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                 "--codex-home", str(ws / "chome"), "--model", "bad model!", str(pfile)], env=env)
        check("wf literal-only bad model denied",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: workflow run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Definitive provider failure vs post-send tool item ambiguity.
        ws = scenario("ai-provider-err")
        r = run(ai_args(ws, prompt="PROVIDER_ERR"), env=env)
        check("ai provider_error one exec",
              r.returncode == 1 and r.stderr == "noko: ai run: provider_error\n" and execs(ws) == 1,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-toolitem")
        r = run(ai_args(ws, prompt="TOOLITEM"), env=env)
        check("ai tool item ambiguous one exec",
              r.returncode == 1 and r.stderr == "noko: ai run: ambiguous\n" and execs(ws) == 1,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Partial usage fields print "?"; blank reply is unverified.
        ws = scenario("ai-partial-usage")
        r = run(ai_args(ws, "--usage", prompt="PARTIALUSAGE"), env=env)
        check("ai partial usage line",
              r.returncode == 0 and "input=? output=? cached=? total=9 reasoning=? window=? cost_usd=?\n" in r.stderr,
              f"{r.returncode} {r.stderr!r}")
        ws = scenario("ai-blank-reply")
        r = run(ai_args(ws, prompt="NL4096"), env=env)
        check("ai blank reply unverified",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: ai run: unverified\n" and execs(ws) == 1,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Prompt bounds before any child: blank stdin, oversized stdin.
        ws = scenario("ai-stdin-blank")
        r = run(ai_args(ws, "--prompt-stdin")[:-2], env=env, input="   ")
        check("ai stdin blank invalid_prompt",
              r.returncode == 1 and r.stderr == "noko: ai run: invalid_prompt\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-stdin-too-large")
        r = run(ai_args(ws, "--prompt-stdin")[:-2], env=env, input="x" * 65537)
        check("ai stdin oversized prompt_too_large",
              r.returncode == 1 and r.stderr == "noko: ai run: prompt_too_large\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Non-sole --codex-help is Codex-grammar usage (fixed line).
        r = run([str(binary), "ai", "run", "--codex-help", "x"], env=env)
        check("ai codex-help extra usage",
              r.returncode == 2 and r.stderr == "noko: ai run: usage\n",
              f"{r.returncode} {r.stderr!r}")

        # Workflow Codex deadline cap is grammar (300001 rejected, 0 execs).
        ws = scenario("wf-deadline-cap")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        r = run(wf_codex_args(ws, pfile)[:-1] + ["--deadline-ms", "300001", str(pfile)], env=env)
        check("wf deadline 300001 usage",
              r.returncode == 2 and r.stderr == "noko: workflow run: usage\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Oversized escaped gather: join prompt exceeds 65536, join never launches.
        fanjoin = {"format": "noko-local-v1", "id": "fj", "entryStepId": "start",
                   "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
                             {"id": "w", "kind": "agent"}, {"id": "j", "kind": "agent"}],
                   "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"},
                             {"id": "join", "nodeId": "j"}],
                   "transitions": [{"fromStepId": "start", "target": {
                       "kind": "fanout", "targetStepId": "each", "joinStepId": "join",
                       "fanoutDecl": {"items": ["Q4096"] * 8, "concurrency": 2}}}]}
        ws = scenario("wf-oversized-join")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(fanjoin))
        r = run(wf_codex_args(ws, pfile), env=env)
        prompts = (ws / "chome/prompts.log").read_text() if (ws / "chome/prompts.log").exists() else ""
        check("wf oversized join prompt_too_large",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: workflow run: prompt_too_large\n"
              and execs(ws) == 8 and prompts.count("Q4096") == 8,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)} prompts={prompts.count('Q4096')}")

        # Accepted prior success usage survives a later fanout failure.
        ws = scenario("wf-usage-retained")
        seqfan = {"format": "noko-local-v1", "id": "seq", "entryStepId": "start",
                  "nodes": [{"id": "seed", "kind": "literal", "text": "go"},
                            {"id": "w", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
                  "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"},
                            {"id": "end", "nodeId": "cp"}],
                  "transitions": [{"fromStepId": "start", "target": {
                      "kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                      "fanoutDecl": {"items": ["ask", "MALFORMED"], "concurrency": 1}}}]}
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(seqfan))
        args = wf_codex_args(ws, pfile)
        args.insert(args.index("--model") + 2, "--usage")
        r = run(args, env=env)
        check("wf usage retained on failure",
              r.returncode == 1 and "serial=2 input=7" in r.stderr and r.stderr.endswith("noko: workflow run: ambiguous\n"),
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Test-stage adversarial probes (independent of the cases above):
        # grammar duplicates/overflows and filesystem authority all deny
        # before any child; exact-limit stdin launches exactly once.
        r = run([str(binary), "workflow", "run", "--codex-help", "x"], env=env)
        check("wf codex-help extra usage",
              r.returncode == 2 and r.stderr == "noko: workflow run: usage\n",
              f"{r.returncode} {r.stderr!r}")
        ws = scenario("ai-eqsel"); a = ai_args(ws); assert a[3] == "--codex"; a[3] = "--codex=" + str(fake)
        r = run(a, env=env)
        check("ai equals selector usage zero",
              r.returncode == 2 and r.stderr == "noko: ai run: usage\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-dupusage")
        r = run(ai_args(ws, "--usage", "--usage"), env=env)
        check("ai duplicate usage zero",
              r.returncode == 2 and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        for nm, val in (("zero", "0"), ("overflow", "999999999999999999999999")):
            ws = scenario(f"ai-dl-{nm}")
            r = run(ai_args(ws, "--deadline-ms", val), env=env)
            check(f"ai deadline {nm} usage zero",
                  r.returncode == 2 and execs(ws) == 0,
                  f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-homeout"); a = ai_args(ws); a[a.index("--home") + 1] = str(td)
        r = run(a, env=env)
        check("ai home outside cwd denied zero",
              r.returncode == 1 and r.stderr == "noko: ai run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-symlink"); (ws / "link").symlink_to(ws / "home", target_is_directory=True)
        a = ai_args(ws); a[a.index("--codex-home") + 1] = str(ws / "link")
        r = run(a, env=env)
        check("ai symlink alias denied zero",
              r.returncode == 1 and r.stderr == "noko: ai run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-noexec"); nf = td / "noexec"; nf.write_text("x"); nf.chmod(0o644)
        a = ai_args(ws); a[a.index(str(fake))] = str(nf)
        r = run(a, env=env)
        check("ai non-executable denied zero",
              r.returncode == 1 and r.stderr == "noko: ai run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-65536"); a = ai_args(ws, "--prompt-stdin")[:-2]
        r = run(a, env=env, input="x" * 65536)
        check("ai stdin exact 65536 one exec ok",
              r.returncode == 0 and r.stdout == "Hello\n" and execs(ws) == 1,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("wf-mixed"); pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        r = run([str(binary), "workflow", "run", "--codex", str(fake), "--claude", str(fake),
                 "--authorize-launch", "--restricted-profile", "--workdir", str(ws),
                 "--home", str(ws / "home"), "--codex-home", str(ws / "chome"),
                 "--model", "gpt-test-1", str(pfile)], env=env)
        check("wf mixed selectors rejected zero",
              r.returncode in (1, 2) and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")


        # --- F5 matrix: failure order, wire/protocol edges, timeouts, oracles ---
        # Denied profile beats oversized stdin (authority before stdin read).
        ws = scenario("ai-denied-stdin-order")
        args = [str(binary), "ai", "run", "--codex", str(fake), "--authorize-launch",
                "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                "--codex-home", str(ws / "home"), "--model", "gpt-test-1", "--prompt-stdin"]
        r = run(args, env=env, input="x" * 65537)
        check("ai denied before stdin oversized",
              r.returncode == 1 and r.stderr == "noko: ai run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # --codex-help on closed stdout: write_failed, not internal.
        proc = subprocess.Popen([str(binary), "ai", "run", "--codex-help"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        proc.stdout.close()
        _, err = proc.communicate(timeout=20)
        check("ai codex-help closed pipe write_failed",
              proc.returncode == 1 and err == "noko: ai run: write_failed\n",
              f"{proc.returncode} {err!r}")

        # AI timeout on silence: exit 124, exactly one exec, interrupt sent.
        ws = scenario("ai-timeout")
        t0 = _time.time()
        r = run(ai_args(ws, "--deadline-ms", "2000", prompt="hang"), env=env, timeout=30)
        elapsed = _time.time() - t0
        ints = (ws / "chome/interrupts.log").read_text() if (ws / "chome/interrupts.log").exists() else ""
        check("ai timeout 124 one exec",
              r.returncode == 124 and r.stderr == "noko: ai run: timeout\n" and execs(ws) == 1 and elapsed < 30,
              f"{r.returncode} elapsed={elapsed:.1f} {r.stderr!r} execs={execs(ws)}")
        check("ai timeout interrupt wire", "ok=True" in ints, repr(ints))

        # Workflow timeout on silence.
        hangplan = {"format": "noko-local-v1", "id": "h", "entryStepId": "start",
                    "nodes": [{"id": "seed", "kind": "literal", "text": "hang"},
                              {"id": "a", "kind": "agent"}],
                    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "ag", "nodeId": "a"}],
                    "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "ag"}}]}
        ws = scenario("wf-timeout")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(hangplan))
        r = run(wf_codex_args(ws, pfile)[:-1] + ["--deadline-ms", "2500", str(pfile)], env=env, timeout=30)
        check("wf timeout 124 one exec",
              r.returncode == 124 and r.stdout == "" and r.stderr == "noko: workflow run: timeout\n" and execs(ws) == 1,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Absent usage: successful turn, all-? usage line.
        ws = scenario("ai-nousage")
        r = run(ai_args(ws, "--usage", prompt="NOUSAGE"), env=env)
        check("ai absent usage all unknown",
              r.returncode == 0 and r.stdout == "Hello\n" and
              r.stderr == "noko: codex usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")

        # Invalid --approved-json shapes: unverified, one exec, no stdout.
        for nm, prm in (("dup", "APPDUP"), ("extra", "APPEXTRA"), ("nonbool", "APPNONBOOL")):
            ws = scenario(f"ai-appr-{nm}")
            r = run(ai_args(ws, "--approved-json", prompt=prm), env=env)
            check(f"ai approved invalid {nm} unverified",
                  r.returncode == 1 and r.stdout == "" and r.stderr == "noko: ai run: unverified\n" and execs(ws) == 1,
                  f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Approval server request: driver denies, turn denied, one exec.
        ws = scenario("ai-approvalreq")
        r = run(ai_args(ws, prompt="APPROVALREQ"), env=env, timeout=30)
        resp = (ws / "chome/approval_resp.log").read_text() if (ws / "chome/approval_resp.log").exists() else ""
        check("ai approval request denied",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: ai run: denied\n" and execs(ws) == 1,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")
        check("ai approval denial response", '"decision":"denied"' in resp.replace(" ", ""), repr(resp))

        # Startup protocol fault (garbage at initialize): protocol, one exec.
        ws = scenario("ai-startupproto")
        r = run(ai_args(ws, prompt="hello"), env=env)
        check("ai startup protocol fault",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: ai run: protocol\n" and execs(ws) == 1,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Slow exit after good text: teardown reaps within budget (a real
        # reap-overrun cleanup_failed is not externally forcible: group
        # SIGKILL always lands within the reap budget; Miko vendor tests
        # cover overrun with an injected clock, and codexturn_test
        # test_classify_precedence covers close->cleanup_failed and
        # primary+close precedence at the machine level).
        ws = scenario("ai-cleanfail")
        r = run(ai_args(ws, prompt="CLEANFAIL"), env=env, timeout=40)
        check("ai slow teardown after good text bounded success",
              r.returncode == 0 and r.stdout == "Hello\n" and execs(ws) == 1,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")
        ws = scenario("ai-primclose")
        r = run(ai_args(ws, prompt="PRIMCLOSE"), env=env, timeout=40)
        check("ai primary+close keeps provider_error",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: ai run: provider_error\n" and execs(ws) == 1,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Fragmented UTF-8, replacement snapshot, foreign ids, late duplicate.
        ws = scenario("ai-fragutf8")
        r = run(ai_args(ws, prompt="FRAGUTF8"), env=env)
        check("ai fragmented utf8", r.returncode == 0 and r.stdout == "héllo\n",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        ws = scenario("ai-snapshot")
        r = run(ai_args(ws, prompt="SNAPSHOT"), env=env)
        check("ai replacement snapshot", r.returncode == 0 and r.stdout == "Hello\n",
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        ws = scenario("ai-foreign")
        r = run(ai_args(ws, "--usage", prompt="FOREIGN"), env=env)
        check("ai foreign ids ignored",
              r.returncode == 0 and r.stdout == "Hello\n" and "input=7 output=3" in r.stderr and "999" not in r.stderr,
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")
        ws = scenario("ai-dupcompl")
        r = run(ai_args(ws, "--usage", prompt="DUPCOMPL"), env=env)
        check("ai late duplicate ignored",
              r.returncode == 0 and r.stdout == "Hello\n" and r.stderr.count("codex usage") == 1 and "999" not in r.stderr,
              f"{r.returncode} {r.stdout!r} {r.stderr!r}")

        # Authorized literal-only workflow: success with zero execs.
        ws = scenario("wf-litonly-ok")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        r = run(wf_codex_args(ws, pfile), env=env)
        check("wf literal-only success zero execs",
              r.returncode == 0 and r.stdout == "hi\n" and r.stderr == "" and execs(ws) == 0,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Symlink-escaped --codex-home on literal-only plan: denied (F4).
        ws = scenario("wf-litonly-symlink")
        (ws / "link").symlink_to(ws / "chome", target_is_directory=True)
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        args = wf_codex_args(ws, pfile)
        args[args.index("--codex-home") + 1] = str(ws / "link")
        r = run(args, env=env)
        check("wf literal-only symlink denied zero execs",
              r.returncode == 1 and r.stdout == "" and r.stderr == "noko: workflow run: denied\n" and execs(ws) == 0,
              f"{r.returncode} {r.stdout!r} {r.stderr!r} execs={execs(ws)}")

        # Workflow equals selector is fixed Codex usage.
        ws = scenario("wf-eqsel"); pfile = ws / "plan.json"; pfile.write_text(json.dumps(litonly))
        a = wf_codex_args(ws, pfile); assert a[3] == "--codex"; a[3] = "--codex=" + str(fake)
        r = run(a, env=env)
        check("wf equals selector usage zero",
              r.returncode == 2 and r.stderr == "noko: workflow run: usage\n" and execs(ws) == 0,
              f"{r.returncode} {r.stderr!r} execs={execs(ws)}")

        # Workflow SIGTERM during hanging agent: cancelled 130.
        ws = scenario("wf-signal-term")
        pfile = ws / "plan.json"; pfile.write_text(json.dumps(hangplan))
        proc = subprocess.Popen(wf_codex_args(ws, pfile)[:-1] + ["--deadline-ms", "30000", str(pfile)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=env, start_new_session=True)
        marker = ws / "chome/prompts.log"
        started = False
        for _ in range(100):
            if marker.exists() and "hang" in marker.read_text():
                started = True; break
            if proc.poll() is not None:
                break
            _time.sleep(0.05)
        check("wf signal TERM marker", started)
        try:
            os.killpg(proc.pid, _signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            out, err = proc.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill(); out, err = proc.communicate(timeout=5)
        check("wf signal TERM cancelled 130",
              proc.returncode == 130 and err == "noko: workflow run: cancelled\n",
              f"{proc.returncode} {err!r} out={out!r}")

        # CLI oracle negative controls: pristine tuple passes; same-size
        # wrong output and wrong launch record are rejected by the oracle.
        ws = scenario("ai-oracle")
        r = run(ai_args(ws, "--usage"), env=env)
        actual = (r.returncode, r.stdout, r.stderr, execs(ws))
        oracle_ok = lambda exp: exp == actual
        check("oracle pristine passes", oracle_ok((0, "Hello\n", actual[2], 1)), repr(actual))
        check("oracle wrong same-size output rejected", not oracle_ok((0, "Hellp\n", actual[2], 1)), repr(actual))
        check("oracle wrong launch record rejected", not oracle_ok((0, "Hello\n", actual[2], 2)), repr(actual))

        # Optimized linked binary: ai success on -o:speed build.
        speed_bin = td / "noko-speed"
        r0 = run(["odin", "build", "odin/cmd/noko", "-vet", "-o:speed", "-out:" + str(speed_bin)])
        check("speed build", r0.returncode == 0, r0.stderr[-500:] if r0.returncode else "")
        if r0.returncode == 0:
            ws = scenario("ai-speed-ok")
            sargs = ai_args(ws, "--usage")
            sargs[0] = str(speed_bin)
            r = run(sargs, env=env)
            check("ai speed binary ok",
                  r.returncode == 0 and r.stdout == "Hello\n" and execs(ws) == 1,
                  f"{r.returncode} {r.stdout!r} {r.stderr!r}")

        # External importing caller (tests/hooktest): Hooks sink order/
        # rejection, stop priority, RC3 handover through codexturn.run.
        hook_bin = td / "hooktest"
        r0 = run(["odin", "build", "odin/codexturn/tests/hooktest", "-vet", "-out:" + str(hook_bin)])
        check("hooktest build", r0.returncode == 0, r0.stderr[-500:] if r0.returncode else "")
        if r0.returncode == 0:
            def hook_run(scn, scen):
                w = scenario(f"hook-{scen}")
                return w, run([str(hook_bin), str(fake), str(w), scn], env=env, timeout=30)
            w, r = hook_run("normal", "normal")
            ords = [int(m.group(1)) for m in re.finditer(r"SINK ordinal=(\d+)", r.stdout)]
            check("hook sink order consecutive",
                  ords == list(range(1, len(ords) + 1)) and len(ords) >= 1
                  and "code=ok" in r.stdout and 'text="Hello"' in r.stdout,
                  f"ords={ords} out={r.stdout!r}")
            check("hook normal one exec", execs(w) == 1)
            w, r = hook_run("sinkreject", "sinkreject")
            check("hook sink rejection internal",
                  "code=internal" in r.stdout and "sink=1" in r.stdout and execs(w) == 1,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("revoked", "revoked")
            check("hook revoked+cancelled pre-entry cancelled",
                  "code=cancelled" in r.stdout and "charged=false" in r.stdout and execs(w) == 0,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("cancelled", "cancelled")
            check("hook cancelled",
                  "code=cancelled" in r.stdout and "charged=false" in r.stdout and execs(w) == 0,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("timeoutclock", "timeoutclock")
            check("hook fake-clock timeout",
                  "code=timeout" in r.stdout and execs(w) == 0,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("cancel_vs_timeout", "cancelclock")
            check("hook cancelled beats timeout",
                  "code=cancelled" in r.stdout and "charged=false" in r.stdout and execs(w) == 0,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("revoked_after", "revokedafter")
            check("hook stop after entry cancelled charged",
                  "code=cancelled" in r.stdout and "charged=true" in r.stdout,
                  f"{r.stdout!r} execs={execs(w)}")
            w, r = hook_run("handover", "handover")
            hp = (w / "chome/prompts.log").read_text() if (w / "chome/prompts.log").exists() else ""
            check("hook RC3 redacted handover",
                  "code=ok" in r.stdout and hp == "hello\\nprevious_attempt=7\n" and execs(w) == 1,
                  f"{r.stdout!r} prompts={hp!r} execs={execs(w)}")
            w, r = hook_run("handover_over", "handoverover")
            check("hook RC3 oversized handover rejected",
                  "code=prompt_too_large" in r.stdout and execs(w) == 0,
                  f"{r.stdout!r} execs={execs(w)}")

        # Native envp probe: child env is exactly HOME + CODEX_HOME.
        probe_bin = td / "envprobe"
        r0 = run(["odin", "build", "odin/codexturn/tests/envprobe", "-vet", "-out:" + str(probe_bin)])
        check("envprobe build", r0.returncode == 0, r0.stderr[-500:] if r0.returncode else "")
        if r0.returncode == 0:
            ws = scenario("ai-envprobe")
            r = run([str(binary), "ai", "run", "--codex", str(probe_bin), "--authorize-launch",
                     "--restricted-profile", "--workdir", str(ws), "--home", str(ws / "home"),
                     "--codex-home", str(ws / "chome"), "--model", "gpt-test-1", "--", "hello"], env=env)
            log = (ws / "chome/envprobe.log").read_text() if (ws / "chome/envprobe.log").exists() else ""
            want_env = sorted([f"ENV CODEX_HOME={ws / 'chome'}", f"ENV HOME={ws / 'home'}"])
            got_env = sorted(l for l in log.splitlines() if l.startswith("ENV "))
            got_argv = [l[5:] for l in log.splitlines() if l.startswith("ARGV ")]
            got_cwd = [l[4:] for l in log.splitlines() if l.startswith("CWD ")]
            check("ai native envp exact",
                  got_env == want_env and got_argv == [str(probe_bin), "app-server"] and got_cwd == [str(ws)],
                  f"env={got_env} argv={got_argv} cwd={got_cwd} noko={r.returncode} {r.stderr!r}")


    if failures:
        print(f"FAILURES: {failures}")
        return 1
    print("all codexturn checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
