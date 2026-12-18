# Tests: one local Codex turn through Noko (codexturn, R4)

Independent test stage for `design.md` / `implementation.md`. Production code
under test: `odin/codexturn` (`types.odin`, `machine.odin`, `host_darwin.odin`)
and its two consumers `odin/aicli` (`--codex` route) and `odin/flowrun`
(`--codex` route, Darwin host). `odin/adapter`, `odin/agentpolicy`,
`odin/cliargs`, `odin/cmd/noko`, `vendor/miko` and `proofs/Codexturn.lean`
are fixed inputs; proofs are never edited by this gate.

## Gates (foreground, strict exit status)

Run from the checkout root; complete log retained at
`.raven/codexturn-check/check.log`; exit status is the final line.
Incomplete or truncated logs do not count as passing.

| Gate | Command | Covers |
|---|---|---|
| Unit + allocation | `odin test odin/codexturn -vet` (debug and `-o:speed`, via `check.py`) | 16 tests: RC3 `assemble` bounds (65536 exact incl. handover suffix, 65537 rejected), denial zero entries, single entry/terminal, malformed-event rejection, foreign-ticket inertness, classify precedence, static preflight, tickets, usage format, denial-before-child via `run`, allocation probes (first-alloc OOM zero allocs, second-alloc balanced free, sweep allow=0..4 no leak), small-destination rejection |
| Lean proof (fixed) | `.raven/raven lean prove odin/codexturn/proofs/Codexturn.lean` (via `check.py`) | Axiom audit line required; no `sorry`/`admit`/`native_decide` in the fixed file |
| Lean/Odin differential | Named Lean witnesses asserted present in `proofs/Codexturn.lean`; same boundaries asserted against production Odin in `test_lean_differential_witnesses` / `test_classify_usage_and_conjunction` | `assembleFit_exact_65536_plain`, `assembleFit_exact_65536_handover_max` (65498 + 38-byte max-u64 suffix), `assembleFit_65537_rejected`, `assembleFit_zero_prior_rejected`, `decDigits_u64_max`, `workflowTicket_valid`, `workflowTicket_step_no_wrap` (u32-max +1 in u64), `workflowTicket_injective_serial`; usage present/committed mismatch and unresolved never publish |
| Quint model | `raven quint check`; `quint test --match _run$ --backend rust --seed=12345`; `quint run --invariant=safe`; `raven quint simulate safe 120 40 12345` (via `check.py`) | `model.qnt`: `init`/`step` actions recording op+inputs, independent `safe` invariant, independent `classifyFinish`; 8 directed `*_run` tests (success, denial, pending_stop, malformed, foreign, ambiguous, terminal, provider); 120 seeded random traces |
| ITF replay | `odin build odin/codexturn/replay` debug + speed, replaying directed + random traces through production transitions (via `check.py`) | Every field compared per step; coverage requires init/begin/enter/observe accepted+refused and a published success; `leaks=0 bad_frees=0` required |
| Pristine-mutant-restored | 4 semantic mutants (entries, code, phase, code) + 6 malformed traces (via `check.py`) | Pristine passes, single-field mutant rejected at the predicted step/action/field, pristine passes again after restoration; malformed rejected as DECODE/BAD_TRACE/PARSE |
| Offline CLI | `python3 -B odin/codexturn/check.py` (builds linked `odin/cmd/noko`, drives `tests/fake_codex.py`) | Denial before child (0 execs), malformed/ACK-EOF exactly 1 exec, scoped `HOME`/`CODEX_HOME` env (sentinel/PATH poison absent), `--usage` line, `--approved-json` true/false as data, byte-exact `--codex-help` both commands, workflow agent branch with per-serial usage, concurrent fanout overlap/reverse completion/ordered join `["slowdone","Hello"]`, fanout-failure abort of hanging sibling, SIGTERM/SIGINT/SIGHUP → 130 `cancelled` with fake reaped, SIGTERM-ignoring fake escalated/reaped, closed stdout pipe bounded, flooded stdout capped (`ambiguous`, 1 exec), untaken-agent/literal-only static denials, `provider_error` vs tool-item `ambiguous`, partial usage `?` fields, blank reply `unverified`, blank/oversized stdin pre-child rejection, non-sole `--codex-help` usage, deadline cap, oversized gather `prompt_too_large` (join never launches), usage retained after later failure, native envp probe (`tests/envprobe`); test-stage adversarial probes folded in: workflow non-sole `--codex-help`, `--codex=` equals selector, duplicate `--usage`, deadline 0/overflow, `HOME` outside cwd, symlink-aliased homes, non-executable PATH, exact-65536 stdin (1 exec), mixed `--codex`+`--claude` selectors — all zero execs where denied |

Regression neighbours run by the implementation stage and re-checked here
where the sandbox permits: `odin test odin/aicli -vet` (36 tests) and the
flowrun gate (`odin/flowrun/check.py`: native debug+speed tests, Lean proof,
Quint check/test/run, 120 random traces, ITF replay, negative controls).

## Failure-path invariants asserted

* Denial precedes any worker entry: grammar-valid but authority-invalid
  invocations (missing `--restricted-profile`, `HOME == CODEX_HOME`) exit
  before child creation with zero exec records.
* Malformed protocol events and ACK-then-EOF get exactly one terminal
  result and one exec; ambiguity never retries and never substitutes Claude.
* Exactly one terminal per call; `Done` absorbs all later actions; a latched
  stop wins over perfect worker facts; ownership inconsistency is `internal`
  and precedes driver uncertainty, which precedes ordered worker errors.
* Cancellation (signals, deadline, revocation) during a hanging, flooding,
  or closed-pipe turn terminates bounded with the fake reaped; no surviving
  child process is left by the harness checks.

## Test-stage independent run (foreground, complete logs)

* `python3 -B odin/codexturn/check.py` before this stage's probes:
  87 `ok` assertions, `EXIT:0`, `.raven/codexturn-test/check.log`.
* Independent adversarial probe script (19 cases incl. duplicate
  `--model`, deadline alpha, `HOME == cwd`, missing executable, bad model,
  `--usage`+`--approved-json`, flag-like prompt after `--`): all pass,
  `EXIT:0`, `.raven/codexturn-test/probe.log`; the durable subset is now
  folded into `check.py` above.
* Neighbours: `odin test odin/aicli -vet` 36 pass, `odin/flowrun -vet`
  39 pass, `odin/codexturn -vet -o:speed` 16 pass, all `EXIT:0`,
  `.raven/codexturn-test/neighbours.log`.
* Dependency audits via `.agents/skills/odin-package-design/scripts/deps.py`
  (`odin/codexturn` reaches only agentpolicy(+worker) and pinned
  miko agent/claude/codex/process/wire; `odin/cliargs` stays provider-free):
  `EXIT:0`, `.raven/codexturn-test/deps.log`.
* Final augmented gate: `python3 -B odin/codexturn/check.py` → 97 `ok`
  assertions, `EXIT:0`, `.raven/codexturn-test/check-final.log`.
  No production defect was found by the test stage; no production code,
  proofs, or gates were changed — only `check.py` probes and this record.

## Test-stage fresh rerun (session-5, foreground)

* `python3 -B odin/codexturn/check.py` → 97 `ok`, 0 `FAIL`, `EXIT:0`
  (`.raven/codexturn-test2/check.log`): Lean prove/audit, Quint
  check/directed/invariant/simulate (120 traces), ITF replay debug+speed
  with semantic/malformed negative controls, offline CLI scenarios
  (denial-before-child 0 execs; malformed/ACK+EOF exactly 1 exec; scoped
  env via native envp probe; fanout overlap/ordered join; signals 130;
  flood/closed-pipe bounded teardown).
* Neighbours with `ODIN_BUILD_ROOT=$PWD/.raven/buildroot`:
  [aicli.log](~/gits/tacogips/noko/.raven/co-providers.bQQqh17w/noko/.raven/codexturn-test2/aicli.log)
  36 pass `EXIT:0`, flowrun 39 pass `EXIT:0`, codexturn `-o:speed` 16 pass
  `EXIT:0` (`.raven/codexturn-test2/{aicli,flowrun,codexturn-speed}.log`).
* Sandbox limits re-probed directly: `pty.openpty()` → `OSError: out of
  pty devices`; AF_UNIX `bind` → `PermissionError: Operation not
  permitted`. These remain the sole cause of the two flowrun `preserve`
  failures in `.raven/codexturn-retry/flowrun-check.log` (61 ok / 2 fail);
  no golden mismatch was observed before those stops.
* No production defect found in this rerun; no production code, proofs, or
  gates changed — evidence only.

## Verify-gate retry (session-5, foreground)

* Root cause of the failed `.raven/noko-codexturn-check.log` attempts: the
  model file was `codexturn.qnt` while `scripts/migration/verify.py`
  requires `odin/codexturn/model.qnt`. Renamed it (contents unchanged) and
  updated references in `check.py`, `replay/main.odin` and these reports.
* `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B
  scripts/migration/verify.py codexturn` → `{"passed": true}`, exit 0,
  complete log `.raven/noko-codexturn-check.log`: design recheck, codexturn
  tests none+speed (16 each), quint check + 8 directed `_run` tests +
  `raven quint test safe 1000 60 12345` ITF replay via the production
  replay runner, `check.py` (97 ok), `mise run build:noko`, closing
  recheck — all `exit 0`, inputs unchanged during the gate.

## Known blockers and open scope (not waived)

* Retry run (session-5): `check.py` 97 ok / `EXIT:0`, aicli 36 and flowrun
  39 unit tests pass, raven-wrapped native run passes, design `recheck`
  passes — complete logs under `.raven/codexturn-retry/`. The flowrun gate
  still exits 1 solely on the two sandbox-blocked `preserve` subchecks below.
* Sandbox-blocked subchecks: the flowrun `preserve` subchecks
  (`odin/aicli/tests/check.py` at `pty.openpty`, `odin/pdfcli/tests/check.py`
  at AF_UNIX `sock.bind`) and the aicli CLI subcheck cannot complete inside
  this sandbox. Logs preserved under `.raven/codexturn-check/`; they need a
  rerun outside the sandbox. These are environment stops, not observed
  golden mismatches.
* All 24 excluded provider/agent IDs listed in `design.md`
  ("Inventory disposition") remain **open**; no exclusion is inherited.
  Each keeps its named consumer/fixture in `replacements.tsv`/`deferred.tsv`.
* P6 service gates (`docs/migration/service.md`, `service.tsv` dispatch/
  provider lines) remain open: package receipt checks do not close GraphQL
  parity, competing claims, late publication after restart, or credential
  renewal. RC1/RC2/RC4/RC6/RC7 durable cases are other consumers' stages.
* Applicable recovery case for this package: RC3 (bounded redacted prompt
  assembly, zero launches on local overflow) and the RC5 local
  deadline/loss boundary. Crash-between-write-and-receipt, reopen and
  durable reconciliation remain pending downstream stages.
* Acceptance stays **false** until the Riela command and review gates pass
  on complete foreground logs.

## Test-stage independent rerun (session-5, foreground)

* `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B scripts/migration/verify.py codexturn` -> `{"passed": true}`, `VERIFY_EXIT:0`, stdout `.raven/codexturn-test3/verify.stdout`, complete gate log `.raven/noko-codexturn-check.log` (97 `ok`, no `FAIL`/`verification input changed` lines; grep hits only the `ODIN_TEST_FAIL_ON_BAD_MEMORY` define). Covers design recheck, codexturn tests none+speed (16 each), quint check + 8 directed `_run` + `safe` ITF replay, `check.py`, `mise run build:noko`, closing recheck.
* Neighbours (`.raven/codexturn-test3/neighbours.log`, all `EXIT:0`): aicli 36 pass, flowrun 39 pass, codexturn `-o:speed` 16 pass.
* Deps audit (`.raven/codexturn-test3/deps.log`, `EXIT:0`): codexturn reaches only agentpolicy(+worker) and pinned miko agent/claude/codex/process/wire.
* Flowrun gate rerun (`.raven/codexturn-test3/flowrun-check.log`, `FLOWRUN_CHECK_EXIT:1`, 61 passed / 2 failed): only the two `preserve` subchecks fail, re-confirmed sandbox stops — aicli `pty.openpty(): out of pty devices`, pdfcli AF_UNIX `sock.bind: Operation not permitted` (direct probe `.raven/codexturn-test3/sandbox.log`). No golden mismatch observed before those stops.
* No production defect found; no production code, proofs, or gates changed — evidence only. Acceptance stays false pending command/review gates on complete logs.

## Review-remediation rerun (session-5 F1–F5, foreground)

* `python3 -B odin/codexturn/check.py` -> 160 `ok`, 0 `FAIL`, `EXIT:0`
  (`.raven/fix-run/check4.log`): Lean prove/audit; codexturn unit tests
  debug+speed 17 each with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (real
  valid-profile allocation sweep allow 0..16, permission/absent-usage/
  premature-finish machine cases); deps.py boundaries for codexturn/
  cliargs/aicli/flowrun/cmd; neighbour aicli (36) + flowrun (39) suites;
  help/version/serve/workflow-run goldens; Quint check, 15 directed
  `_run` tests, invariant + 120 simulated traces, ITF replay debug+speed
  (coverage now includes stop/seal accepted+refused and finish refused;
  `fz` frozen fields compared) with semantic/malformed negative controls;
  offline CLI matrix incl. denial-before-stdin, write_failed on closed
  stdout (result and --codex-help), AI+workflow timeout 124 with
  turn/interrupt wire record, absent-usage all-?, invalid approved
  shapes, approval-request denied, startup protocol vs ACK ambiguous,
  fragmented UTF-8/snapshot/foreign/late-duplicate, literal-only success
  0 execs, symlink literal-only denied, workflow SIGTERM 130, external
  hooktest (sink order/rejection, stop priority, RC3 handover), CLI
  oracle negative controls, `-o:speed` linked binary, envprobe.
* Intermediate failing logs retained (`check1.log` internal/Stale race
  found and fixed by deducting the deadline before grant_issue;
  `check2.log` 150 ok/9 fail analysed per-scenario; `check3.log`
  159 ok/1 flaky fanout exec count, stabilized with a 0.5s malformed
  delay and re-probed 3/3 manually).
* Known external limit: a real reap-overrun `cleanup_failed` cannot be
  forced through the pinned process driver (group SIGKILL reaps within
  budget; vendor covers overrun via injected clock). Machine-level
  close precedence is unit-tested; CLI slow-teardown success is asserted
  bounded. Acceptance stays false pending independent verify/review.

## Test-stage independent rerun after F1-F5 (`codexturn-test4`, foreground)

* `python3 -B odin/codexturn/check.py` -> 160 `ok`, 0 `FAIL`, `EXIT:0`,
  complete log `.raven/codexturn-test4/check.log`: Lean prove/audit;
  codexturn tests debug+speed (17 each, bad-memory on); Quint check,
  15 directed `_run` tests, invariant + 120 simulated traces; ITF replay
  debug+speed (coverage incl. stop/seal accepted+refused, finish refused,
  `charged`/`unresolved`, `fz` fields) with semantic/malformed negative
  controls and pristine-restored passes; full offline CLI matrix
  (denial-before-child 0 execs, malformed/ACK+EOF exactly 1 exec,
  scoped env via native envp probe, fanout overlap/ordered join,
  signals 130, timeout 124, flood/closed-pipe bounded, hooktest RC3).
* Independent verify gate:
  `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B
  scripts/migration/verify.py codexturn` -> `{"passed": true}`,
  `VERIFY_EXIT:0` (`.raven/codexturn-test4/verify.stdout`); complete
  log `.raven/noko-codexturn-check.log` (160 `ok`, design digests OK,
  closing recheck exit 0; only `FAIL` grep hits are the
  `ODIN_TEST_FAIL_ON_BAD_MEMORY` define lines).
* Neighbours standalone (`.raven/codexturn-test4/neighbours.log`,
  both `EXIT:0`): aicli 36 pass, flowrun 39 pass.
* Deps audit (`.raven/codexturn-test4/deps.log`, `EXIT:0`): codexturn
  reaches only agentpolicy(+worker) and pinned miko
  agent/claude/codex/process/wire; cliargs stays provider-free.
* Sandbox limits re-probed directly
  (`.raven/codexturn-test4/sandbox.log`): `pty.openpty()` ->
  `OSError: out of pty devices`; AF_UNIX `bind` ->
  `Operation not permitted`. These remain the sole cause of the two
  flowrun `preserve` failures; no golden mismatch observed before stops.
* No production defect found in this rerun; no production code, proofs,
  or gates changed — evidence only (this section). All 24 excluded
  provider/agent IDs and P6/RC1/RC2/RC4/RC6/RC7 items remain open.
  Acceptance stays false pending command/review gates on complete logs.
