# Implementation: one local Codex turn through Noko (R4)

Terra implementation of `design.md` (approved `design-review.md`, session
`noko-codexturn-session-5`) and `proofs/Codexturn.lean`. Design, review and
proofs unchanged. Scope: `odin/codexturn` plus the two granted consumers
(`odin/aicli`, `odin/flowrun`); `odin/adapter`, `odin/agentpolicy`,
`odin/cliargs`, `odin/cmd/noko` and `vendor/miko` untouched.

## What shipped

* `odin/codexturn/types.odin` — `Profile`, `Input`, `Hooks` (incl. the
  separate `revoked` reader, review note 3), `Result`, `Receipt_Facts`,
  fixed `Code` set with `code_text`/`code_exit`, `ai_ticket()` /
  `workflow_ticket(run_id, serial, step, node)` (widened to u64 before +1).
* `odin/codexturn/machine.odin` — pure single-writer transitions
  `state_begin/enter/observe/stop/seal/finish`, the success conjunction and
  failure precedence of `classify_finish` (latched stop > inconsistent
  ownership > `ambiguous` driver uncertainty > ordered worker errors;
  definitive `.Codex` → `provider_error`, close alone → `cleanup_failed`),
  RC3 `assemble` (exact 65536 fit incl. redacted `previous_attempt=N`,
  65537 rejected, size tested before scan), and pure `preflight_static`.
* `odin/codexturn/host_darwin.odin` — bounded Darwin `stat`/`access`/
  `realpath` preflight (canonical paths, regular executable, searchable cwd,
  private writable homes, distinct `(st_dev,st_ino)`, disjoint homes strictly
  below cwd), placeholder-discarded `policy.resolve`, real re-resolve,
  `grant_issue`, one owned joinable monitor thread (readiness handshake,
  ≤5 ms polls, only `control_revoke`/`control_cancel` cross-thread), progress
  sink re-validated through `state_observe`, exactly one
  `worker.execute` call (closed Codex switch, `max_attempts=1`, env exactly
  `HOME`+`CODEX_HOME`), copied receipt/usage, `format_usage`.
  Exactly one terminal per call; denial precedes any worker entry; ambiguity
  never retries or substitutes Claude.
* `odin/aicli` — first-tail-word `--codex` selector; sole `--codex-help`
  returns distinct `Decision_Kind.Codex_Help` (cmd/noko untouched, no
  discovery suffix); explicit rejection of equals forms, NUL options region,
  `-`/empty values and `--help` inside the grammar (review note 2);
  `execute_codex` branch before Claude authorization with 65537-byte stdin
  bound, outer remaining deadline, `--usage` line before output,
  `--approved-json` exact `{"approved":bool}` emission, late-cancel
  withholding. Claude machine/path unchanged.
* `odin/flowrun` — `--codex` grammar (deadline capped 1..300000, review
  note 5), sole `--codex-help`, `Run_Config.codex` mutually exclusive with
  Claude `grant`, `workflow_ticket` mapping in the Darwin host, first
  failure frozen before draining, per-serial usage ledger (256 slots)
  printed in issue order before output/diagnostic, Claude/file paths and
  `machine.odin`/`flowrun.qnt`/proofs/replay untouched. Static Codex
  authority (`preflight_static`) is enforced in `run()` before any
  scheduler effect — including agents on untaken routes and literal-only
  plans — mirroring the Claude grant validation; a blank/empty driver
  reply (`.EmptyResponse` primary) classifies as `unverified`, not
  `failed`; non-sole `--codex-help` is a Codex-grammar usage error.

## Evidence (foreground, complete logs under `.raven/codexturn-check/`)

* Unit: `odin test odin/codexturn -vet` — 16 tests pass (assemble bounds, Lean/Odin differential witnesses, allocation sweep,
  denial zero entries, single entry/terminal, malformed-event rejection,
  foreign-ticket inertness, classify precedence, static preflight, tickets,
  usage format, denial-before-child via `run`, allocation-failure probes:
  first-allocation failure returns `Out_Of_Memory` with zero allocations,
  second-allocation failure path frees the assembly buffer (balanced
  counting allocator), small-destination assemble rejection). Log in session transcript.
* Offline CLI + Quint/replay: `python3 -B odin/codexturn/check.py` → exit 0,
  87 assertions at implementation stage, 97 after test-stage adversarial
  probes (`.raven/codexturn-test/check-final.log`): build; Quint
  check/directed/invariant/simulate and ITF replay with negative
  controls (details under Remaining gaps); AI success + exact usage
  line + scoped env (sentinel absent); approved true/false as data;
  `--codex-help` byte-exact both commands; missing `--restricted-profile`
  → `usage` exit 2 zero execs; `HOME==CODEX_HOME` → `denied` zero execs;
  malformed → one exec, no stdout; ACK+EOF → `ambiguous`, one exec;
  workflow literal→agent branch with exact prompt record and serial-2
  usage; workflow denied without grant; untaken-agent and literal-only
  static-profile denials (zero execs); definitive `provider_error` vs
  post-send tool-item `ambiguous` (one exec each); partial-usage `?`
  fields; blank reply → `unverified`; blank/oversized stdin rejected
  before any child; non-sole `--codex-help` → fixed `usage` line;
  workflow deadline 300001 → `usage`; oversized escaped gather →
  `prompt_too_large` with the join never launching (8 child execs);
  per-serial usage retained after a later failure; native envp probe
  (`tests/envprobe`) proving child env is exactly `HOME`+`CODEX_HOME`
  with argv `[PATH, app-server]` and the granted cwd.
* Regression: `odin test odin/aicli -vet` — 36 tests pass (also under
  `scripts/check-noko.sh aicli`: Lean, Quint and 100-trace ITF replay
  pass; its final CLI subcheck stops at the same sandbox `pty.openpty`
  limit, log `.raven/codexturn-check/aicli-gate.log`); optimized
  `odin build odin/cmd/noko -vet -vet-packages:main,aicli,flowrun,codexturn,adapter -o:speed`
  passes. Dependency audits (`deps.py`): `odin/codexturn` →
  agentpolicy(+worker) + miko agent/claude/codex/process/wire only;
  `odin/aicli/cmd` now also reaches codexturn transitively; `odin/cliargs`
  remains provider-free.
* Flowrun gate: `ODIN_BUILD_ROOT=$PWD/.raven/buildroot python3 -B
  odin/flowrun/check.py` (`.raven/codexturn-probe/flowrun-check.log`,
  inner `EXIT:1`, 61 ok / 2 fail) — native debug+speed tests, Lean proof,
  design gate, Quint check/test/run, 120 random traces, ITF replay, all
  negative controls and the flowgraph/help/version preserve goldens PASS.
  The only failures are the two `preserve` subchecks, blocked by this
  sandbox rather than by behavior: `odin/aicli/tests/check.py` dies at
  `pty.openpty()` (`out of pty devices`) and
  `odin/pdfcli/tests/check.py` at AF_UNIX `sock.bind`
  (`Operation not permitted`) — logs
  `.raven/noko-flowrun/check.04il4h8_/preserve.{aicli,pdfcli}.log`.
  An unsandboxed rerun was denied in this session (approval prompts
  disabled); re-run outside the sandbox to close them. No golden mismatch
  was observed before those environment stops.

## Source paths, alternatives, replacement decisions

Evidence mapping is in `design.md` (Migration evidence) and
`design-review.md` (Evidence mapping): Noko `a5e62e1` Rust Codex driver
(`crates/ai-agents/.../driver/codex/{session,mapper,home,appserver}.rs`),
adapter routing/permission/worker sources, Riela `627cecc`
`AgentGateway*`/`GatewayTurnLifetime`/`DeterministicWorkflowRunner+PromptGuard`
sources, mapped from `docs/migration/references.tsv`/`riela.tsv` into
`.raven/durable/evidence.6pu_ekhj/{noko,riela}`. Decisions taken:
keep correlated app-server framing, isolated `CODEX_HOME`, interrupt
settlement and final-snapshot usage via pinned `vendor/miko/codex` +
`agentpolicy/worker`; replace long-lived session reuse, ambient-home auth
staging/write-back, interactive permission replies and ACP bridges with
one ephemeral restricted turn and fail-closed denial. Rejected
alternatives: routing Codex through `adapter.Step_Outcome` (fabricates
Claude evidence, drops ticket/usage) and a parallel JSON-RPC client
(duplicates Miko). RC3 applies directly (bounded redacted assembly,
zero launches on local overflow); RC5 local deadline/loss boundary is
covered, durable reconciliation remains downstream. P6 `dispatch`/
`provider` lines (1162/1171/1221, 721–722, server 903/905/969) stay open:
package receipt checks do not close GraphQL parity, competing claims,
late publication after restart or credential renewal. All 24 excluded
provider/agent IDs in `design.md` remain **open** — no waiver inherited.

## Retry evidence (session-5 retry, foreground complete logs)

* `python3 -B odin/codexturn/check.py` → 97 `ok`, 0 `FAIL`, `EXIT:0`
  (`.raven/codexturn-retry/check.log`): build, Lean prove/audit, codexturn
  unit tests debug+speed (16), Quint check/directed(8)/invariant/simulate
  (120 traces), ITF replay debug+speed with negative controls, and all
  offline CLI scenarios (denial-before-child zero execs, malformed and
  ACK+EOF exactly one exec with no retry, scoped env via native envp probe,
  per-serial usage, fanout overlap/ordered join, signals 130, flood and
  closed-pipe bounded teardown).
* `odin test odin/aicli -vet` 36 pass and `odin test odin/flowrun -vet` 39
  pass, both `EXIT:0` (`.raven/codexturn-retry/{aicli,flowrun}.log`).
* Raven-wrapped native run (`-custom-attribute:raven_checked,raven_wrap`,
  `ODIN_TEST_FAIL_ON_BAD_MEMORY`, threads=1): 16 pass, `EXIT:0`
  (`.raven/codexturn-retry/native.log`).
* Design gate `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5
  sh scripts/verify-design.sh codexturn recheck` → audit ok, all three
  input digests OK, `EXIT:0`. Design, review and proofs unchanged.
* Flowrun gate rerun (`ODIN_BUILD_ROOT=$PWD/.raven/buildroot python3 -B
  odin/flowrun/check.py`, `.raven/codexturn-retry/flowrun-check.log`,
  `EXIT:1`, 61 ok / 2 fail): the only failures remain the two `preserve`
  subchecks, now re-confirmed as sandbox stops — `pty.openpty()` →
  `OSError: out of pty devices` (machine-wide pty exhaustion, 102 ttys;
  unsandboxed probe denied: approval prompts disabled) and AF_UNIX
  `sock.bind` → `Operation not permitted`. No golden mismatch was observed
  before those environment stops; all flowrun-native, Lean, Quint, replay
  and negative-control subchecks pass.

## Retry evidence (session-5 verify retry, foreground complete log)

* Root cause of the three failed verify attempts: the Quint model was
  named `codexturn.qnt`, but the independent gate
  `scripts/migration/verify.py` (unchanged) requires
  `odin/codexturn/model.qnt`. Renamed the file (contents, module and
  replay contract unchanged) and updated the three references to it in
  this package (`check.py` spec path, `replay/main.odin` comment, stage
  reports). No production behavior, design, review, proof or gate changed.
* `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B
  scripts/migration/verify.py codexturn` → `{"passed": true}`,
  `VERIFY_EXIT:0`, complete log `.raven/noko-codexturn-check.log`:
  design recheck (axiom audit ok, all digests OK), `odin test` debug
  (`-o:none`) and speed 16 pass each, `raven quint check model.qnt`,
  `quint test --backend rust --match _run$` (8 directed runs),
  `raven quint test model.qnt safe 1000 60 12345` with ITF replay
  through `RAVEN_RUNNER=odin/codexturn/replay`, `python -B
  odin/codexturn/check.py` (97 `ok`, `all codexturn checks passed`),
  `mise run build:noko`, and the closing design recheck — every command
  `exit 0`, no `verification input changed` line, no `FAIL` line.

## Remaining gaps (stage not accepted by this report)

* Quint model (`model.qnt`, 8 directed `*_run` cases) and the
  external Odin ITF replay (`odin/codexturn/replay`) **are implemented**
  and wired into `check.py`: raven quint check, directed tests (rust
  backend, seed 12345), invariant `safe` run, 120 seeded random traces,
  replay in debug+speed, positive coverage, four semantic negative
  controls (entries/code/phase mutants rejected at the predicted step
  and field after pristine passes) and six malformed-trace rejections.
  All 87 check.py assertions pass, exit 0 (`.raven/codexturn-probe/check-full.log`);
  97 after test-stage probes, exit 0 (`.raven/codexturn-test/check-final.log`).
* Concurrent fanout, fanout-failure teardown, signal cancellation and
  pipe teardown **are scored** in `check.py` (87 assertions at implementation, 97 after test-stage probes, exit 0):
  two-child fanout proves overlap by rendezvous barrier (slow child
  completes only after fast sibling started; elapsed bounds out
  serialization) with reverse completion and input-ordered join
  (`["slowdone","Hello"]`); malformed child aborts a hanging sibling in
  bounded time with `ambiguous`; SIGTERM/SIGINT/SIGHUP during a hanging
  AI turn exit 130 `cancelled` with the fake reaped; a SIGTERM-ignoring
  fake is escalated and reaped bounded; closed stdout pipe fails bounded
  with exactly one exec; flooded child stdout is capped and torn down
  bounded (`ambiguous`, one exec).
* Concrete blocker: the two flowrun `preserve` subchecks and the aicli
  CLI subcheck cannot run inside this sandbox (`pty.openpty` → "out of
  pty devices"; AF_UNIX bind → `Operation not permitted`; unsandboxed
  re-run requires human approval, which is disabled in this session).
  Their logs are preserved under `.raven/codexturn-check/` and
  `.raven/noko-flowrun/check.*/preserve.*.log`; re-run outside the
  sandbox to close them. `acceptance` stays false until the command
  and review gates pass on complete foreground logs.

## Test-stage independent rerun (session-5, foreground)

* Independent verify gate: `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B scripts/migration/verify.py codexturn` -> `{"passed": true}`, `VERIFY_EXIT:0` (`.raven/codexturn-test3/verify.stdout`); complete log `.raven/noko-codexturn-check.log` (97 `ok`, all subcommands `exit 0`, design digests OK, inputs unchanged).
* Neighbours: aicli 36, flowrun 39, codexturn speed 16 — all pass, `.raven/codexturn-test3/neighbours.log`.
* Flowrun gate: 61 passed / 2 failed, `FLOWRUN_CHECK_EXIT:1` (`.raven/codexturn-test3/flowrun-check.log`); the two failures are only the sandbox-blocked `preserve` subchecks (`pty.openpty` out of devices; AF_UNIX bind not permitted), matching the direct probe in `.raven/codexturn-test3/sandbox.log`. No production defect was found by this test stage; no production code, proofs, or gates changed.
* Remaining gaps unchanged: sandbox-blocked preserve subchecks need an unsandboxed rerun; all 24 excluded provider/agent IDs and P6/RC1/RC2/RC4/RC6/RC7 items remain open. Acceptance stays false.

## Review remediation retry (session-5, F1–F5, foreground complete logs)

All five blocking findings from `review.md` (REJECTED) addressed; design,
review and proofs unchanged. Scope: `odin/codexturn` plus granted
`odin/aicli` / `odin/flowrun` consumer wiring; adapter/agentpolicy/cliargs/
cmd/vendor untouched.

* **F1 host_darwin.odin**: `usage_present` is now
  `card(outcome.receipt.usage.present) > 0` (not tautological
  `lc.usage_committed`); receipt identity requires worker ticket AND
  lifecycle ticket equal to the input ticket and both valid; output shape
  and text (bounds/UTF-8/NUL/nonblank, approved shape) are re-verified
  before `state_finish`; success text ownership is transferred from the
  worker outcome (no post-finish allocation can OOM-corrupt the sealed
  result); conservative `unresolved = charged && (code != None ||
  unknown || !receipt_matches || lc.unresolved)`; `Hooks.now_ms` is
  sampled at entry, after preflight, at progress (sink), and after return
  (`Revoked > Cancelled > Timeout`, guarded subtraction, monitor latches
  timeout separately), and preflight/monitor-startup time is deducted
  from the worker deadline *before* `grant_issue` (deducting afterwards
  made the worker re-resolve Stale). Monitor starts before resolve so its
  startup is included in the deduction.
* **F2 machine/model/replay**: `classify_finish` follows Lean precedence
  exactly (latched > final_stop > identity->Internal > worker cause >
  ambiguous > primary > close > stop_class/verdict > conjunction), with
  new `final_stop`/`stop_class`/`verdict`/`output_shape_ok` facts;
  `.PermissionDenied` progress is rejected latching
  `Permission_Denied`->`Denied_Worker`; `state_observe` maps causes per
  Lean order (permission/protocol/limit/protocol/sink_closed->Internal)
  with the `bytes <= MAX` guard and no `uncertain` in Stopping;
  `Tool_Use`/`Tool_Stop` -> `Denied_Worker`; `State` gains `charged` /
  `unresolved` (Lean finish formulas; `usage_ok = ok && usage_present`).
  Documented divergence: `EmptyResponse` primary maps to `Unverified`
  (design item 7 invalid-output evidence), not Lean's generic
  `primaryErrorToCode` `failed`. Quint model uses scaled reachable caps
  (MAX_EVENTS=4, MAX_BYTES=16, byte inputs 0/1/5/8/16/17), permission /
  absent-usage / premature-finish / tool-use / limit / seal / bad-receipt
  directed runs (15 total), and `charged`/`unresolved`; replay translates
  model-cap excess to production-cap excess (same Limit observables),
  compares `charged`/`unresolved`, and now asserts the frozen `fz`
  terminal fields instead of discarding them.
* **F3 aicli/run.odin + codexturn/types.odin**: new `Code.Write_Failed`
  (`write_failed`, exit 1); `execute_codex` runs full
  `codexturn.preflight` before any stdin check/read (denied profile +
  oversized stdin now reports `denied`); stdout write failures on
  `--codex-help` and both result forms report `write_failed`.
  `--codex=PATH` as first tail word now selects Codex-grammar `usage`
  (fixed line) in both `aicli/decide.odin` and `flowrun/decide.odin`.
* **F4 flowrun**: `run()` now calls full `codexturn.preflight`
  (filesystem canonical/symlink/alias checks) before any scheduler
  effect, so a symlink-escaped `--codex-home` on a literal-only plan is
  `denied` with zero execs; `settle` never latches `cx_code == .None`
  (validation rejections map explicitly to `.Unverified`) and the final
  mapping never overwrites a failed workflow code to `.None`.
* **F5 tests**: allocation sweeps use a fully valid profile (real temp
  dirs, `/usr/bin/true`) reaching worker allocations (allow 0..16,
  balanced, `max_allocs >= 4` proven non-no-op); zero allocator replaced
  with `context.allocator`; `check.py` fixes `a[3]`, uses exact stderr
  equality, adds `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `deps.py`
  boundary assertions, neighbour aicli/flowrun suites, `-o:speed` linked
  binary case, help/version/serve goldens, expanded replay coverage
  (stop/seal accepted+refused, finish refused), wire-request verification
  in `fake_codex.py` (initialize 1 / initialized / thread/start 2
  ephemeral+model+cwd+read-only+never+web_search disabled+empty MCP /
  turn/start 3 exact prompt / outputSchema / turn/interrupt 4 both ids),
  offline matrix (AI+workflow timeout 124, absent usage, invalid
  approved shapes, approval-request denied, startup protocol vs post-send
  ambiguous, primary+close precedence and slow-teardown bounded success,
  fragmented UTF-8, snapshot/foreign/late-duplicate frames, literal-only
  success 0 execs, workflow SIGTERM 130, external `tests/hooktest`
  Hooks/RC3 handover caller, CLI oracle negative controls). A real reap
  overrun (`cleanup_failed` via CloseTimeout) is not externally forcible
  — group SIGKILL always reaps within budget (Miko covers overrun with an
  injected clock); close->`cleanup_failed` and primary+close precedence
  are covered at machine level in `codexturn_test.odin`.

Evidence (foreground, complete logs `.raven/fix-run/`):
`python3 -B odin/codexturn/check.py` -> 160 `ok`, 0 `FAIL`, `EXIT:0`
(`check4.log`): build, Lean prove/audit, codexturn tests debug+speed
(17 each, FAIL_ON_BAD_MEMORY), deps, neighbours, goldens, Quint
check/directed(15)/invariant/simulate, ITF replay debug+speed with
negative controls, full offline CLI matrix, hooktest, envprobe.
Neighbours standalone: aicli 36 pass, flowrun 39 pass, `EXIT:0`.
Acceptance stays false until command/review gates pass on the
independent verify log.

Independent verify gate after this remediation: `RIELA_WORKFLOW_EXECUTION_ID=noko-codexturn-session-5 python3 -B scripts/migration/verify.py codexturn` -> `{"passed": true}`, `VERIFY_EXIT:0`, stdout `.raven/fix-run/verify.stdout`, complete log `.raven/noko-codexturn-check.log` (design recheck OK, Lean/audit OK, closing recheck exit 0).
