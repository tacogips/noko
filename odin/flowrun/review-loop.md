APPROVED

# Implementation review (`noko-flowrun-session-4`): `odin/flowrun` (`noko workflow run`)

Independent review of `odin/flowrun`, `odin/flowrun/replay`, `odin/cmd/noko/main.odin`,
`odin/flowrun/check.py`, `odin/flowrun/tests/{check.py,claude_fixture.py,serve_help.golden}`,
`tests/workflow_run.py`, `odin/flowrun/tests.md`, and `.raven/noko-flowrun-check.log`
against approved `odin/flowrun/design.md` (SHA-256 `418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6`),
`odin/flowrun/design-review.md` (`APPROVED`), approved `odin/flowrun/proofs/Flowrun.lean`
(SHA-256 `71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f`),
prior `review-loop.md` findings, and the Rust reference snapshot at
`.raven/noko-flowrun-reference/crates/core` (`3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7`).

## Verdict

`approved: true` — All functional, formal proof, model-checking, replay, negative-control,
concurrency, ownership/leak, security/authority, and command-preservation criteria are
satisfied with zero unresolved findings. No repairs are required.

## Audit findings by area

### 1. Design contract, narrow routing, and Rust parity

- **CLI routing (`odin/cmd/noko/main.odin:27-29`):** Dispatches strictly on
  `len(args) >= 3 && args[1] == "workflow" && args[2] == "run"` to
  `flowrun.process_main(args[3:])` before the `workflow` fallback to
  `flowgraph.process_main`, leaving `workflow serve`, `workflow inspect`,
  `workflow --help`, `pdf`, `ai`, `--version`, and `DISCOVERY` intact.
- **Argv parsing (`odin/flowrun/decide.odin`):** Exact single-line `--help` without
  opening any file; options strictly precede `FILE` (`if have_file` rejects every
  trailing token); single occurrence per flag; unsigned ASCII decimal parsing with
  overflow guard `v > (hi - d) / 10` (`1..256` steps, `1..86_399_000` ms); all-or-none
  launcher group (`--authorize-launch`, `--claude`, `--workdir`, `--home`, optional
  `--model` only with group); absolute UTF-8 path caps (`4096`/`1023`/`4096`, no NUL)
  and ASCII model grammar `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}` matching
  `odin/adapter/plan.odin`.
- **Whole-input preflight & static vs executable graph (`odin/flowrun/plan.odin`):**
  - Single nonblocking `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC` open, `fstat`
    `S_IFREG`, `1_048_577`-byte read cap (`host_darwin.odin:155-203`, matching
    `odin/flowgraph/host_darwin.odin`), and `flowgraph.scan_json` (strict UTF-8,
    RFC 8259 syntax, depth 64) over the complete snapshot before closed `noko-local-v1`
    decoding.
  - JSON escapes (including surrogate pairs) are decoded before key comparison;
    bitmask `seen` rejects unknown, missing, and duplicate keys (including escaped
    duplicates); `ptoken` rejects non-integer concurrency tokens (`1.0`, `3`, etc.) and
    non-`true` `otherwise`; `flowgraph.valid_id` guarantees IDs are a subset of
    `adapter.identity_text_valid`.
  - Static possible edges (`possible_edges`: both branch arms, `source -> worker`,
    `worker -> join`) reject cycles (Kahn) and unreachable steps (DFS), unused nodes,
    non-`Literal`/`Fail` entry, `Fail` successors, non-`Pass`/`Agent` joins, worker
    successors, shared workers/joins, and any local/branch edge entering a worker or
    join (including from another wave's join).
  - Executable routing (`plan_route`) selects transitions solely on exact decoded
    output bytes independent of edge declaration order.
  - Input snapshot buffer is explicitly zeroed and freed immediately after
    `plan_compile` (`cli.odin:83-86`).
- **Rust reference capability map:** Checked against
  `.raven/noko-flowrun-reference/crates/core/{noko-workflow,noko-runner}`
  (`local_routes.rs`, `execution/identity.rs`, fanout rounds/settlement). The closed
  single-invocation local dialect, monotone `u32` serials, shared nonrenewable budget,
  fail-fast bounded fanout (`1..8` items, concurrency `1..2`), and absence of shell,
  expression evaluation, durable claims, or implicit network match `design.md`.

### 2. Proof and model correspondence

- Approved digests confirmed via `shasum -a 256` and `scripts/verify-design.sh flowrun recheck`:
  - `odin/flowrun/design.md`: `418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6`
  - `odin/flowrun/proofs/Flowrun.lean`: `71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f`
  - `odin/flowrun/design-review.md`: line 1 `APPROVED`
- `odin/flowrun/machine.odin` matches `Flowrun.lean` (`schedStep`, `canOpenBatchU32`,
  `remainingU64`) and `odin/flowrun/flowrun.qnt` (`doIssue`, `doSuccess`, `doFail`,
  `doStop`) 1-for-1:
  - `sched_issue` gates batch open with `s.used <= s.limit && b <= s.limit - s.used`
    before issuing any item in the batch, stopping with `.Step_Limit` on refusal.
  - `sched_settle_success` / `sched_settle_fail` require `phase == .Running` and exact
    five-field live ticket equality; non-live/wrong-run/stale/duplicate settlements are
    identity; terminal states are absorbing under every operation.
  - `remaining_ms` matches `remainingU64` exactly (`1 <= budget <= MAX_DEADLINE_MS`,
    `now >= start`, `now - start < budget`, never emitting `0` or adding to timestamps).
- External replay package `odin/flowrun/replay/main.odin` drives only production
  `plan_compile`, `sched_*`, and `plan_route`, never copies expected fields into actual
  state, compares initial and every post-state field, and enforces strict schema/alphabet
  decoding.

### 3. Concurrency, ownership, authority, and leak hygiene

- **Single-writer & synchronization (`run.odin`, `host_darwin.odin`):**
  - Coordinator alone owns `Sched`, `Runner`, `slots`, and alternating `196_633`-byte
    `cur` buffers. `Runner` and the `196_633`-byte caller-owned `final` buffer are
    allocated before any effect; typed `Run_Config` and `Grant` fields are validated
    before allocation or clock sampling.
  - At most two joinable `core:thread` workers (`thread.create`/`thread.destroy` on the
    coordinator thread) read only immutable borrowed inputs valid through `host_join`,
    write only into their dedicated `Job` record, publish via `atomic_store_explicit(.Release)`,
    and observe coordinator/signal stop via `Acquire` / atomic loads.
  - `reap` polls `j.done` (`Acquire`), selects lower item index first when both are
    ready, samples `boundary` (cancel first, then expiry) before joining and settling,
    and `drain` signals stop and joins every `j.used` job exactly once before explicitly
    zeroing and freeing `Runner`.
  - `plan_release` and `run_result_release` are idempotent and free with the originating
    allocator (`run_result_release` zeroes `output` and clears the struct).
- **Fixed launcher policy (`host_darwin.odin:289-346`):**
  - `agent_job` is the sole caller of `adapter.run_claude_step`, issuing one fresh
    per-attempt `adapter.authorize(identity, .Claude_Code, .Deny_All)` by pointer with
    decimal `run_id`, `step_id`, `node_id`, and `execution_index = serial`, `.NoTools`,
    empty requested features, no system prompt, explicit caller `executable`/`working_dir`/
    optional `model`, and env fixed to caller `HOME` + `PATH=/usr/bin:/bin`.
  - `map_outcome` publishes only on `reason == .None`, `evidence == adapter.ALL_EVIDENCE`,
    and `!cleanup_failed`, followed by `text_valid` (`1..4096` UTF-8 bytes, no NUL,
    nonblank) in `settle`, and always frees via `adapter.free_step_outcome(&outcome, a)`
    before the worker thread returns.
- **Signals & I/O (`host_darwin.odin`, `io_loops.odin`):**
  - Ignores `SIGPIPE`; installs `SIGINT`, `SIGTERM`, and `SIGHUP` handlers storing one
    atomic flag (matching `odin/aicli/host_darwin.odin`), rolling back on partial setup
    and restoring defaults after drain; handles short reads/writes, `EINTR`, `EAGAIN`,
    and `EPIPE` cleanly.

## Verification evidence inspected

All commands in `.raven/noko-flowrun-check.log` exited `0`, and individual logs under
`.raven/noko-flowrun/check.bz9lz2nf/` were directly inspected:

1. **Top-level native test run (`.raven/noko-flowrun-check.log:1-9`):**
   - `mise exec -- odin test odin/flowrun -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -custom-attribute:raven_checked,raven_wrap -out:.raven/noko-flowrun-native`
   - `Finished 39 tests in 19.781ms. All tests were successful.` (`exit 0`).
2. **Full focused gate (`.raven/noko-flowrun-check.log:10-162`, `odin/flowrun/tests.md`, `.raven/noko-flowrun/check.bz9lz2nf/summary.log`):**
   - `mise exec -- python -B odin/flowrun/check.py --write-tests-md`: `63 passed, 0 failed, 0 skipped` (`exit 0`).
   - **Lean proof & design gate:** `proof.lean.log` (`exit 0`, `712 declarations, 379 theorems, only propext/Classical.choice/Quot.sound`) and `proof.design-gate.log` (`exit 0`, all three approved files `OK`).
   - **Standalone Mach-O Quint `0.35.0` (`--backend rust`, no Node):**
     - `quint-check.raven.log` (`exit 0`),
     - `quint-test.directed.log` (`exit 0`, 7 directed runs pass, seed `12345`),
     - `quint-run.invariant.log` (`exit 0`, 1000 samples x 40 steps, `[ok] No violation found`),
     - `random-traces.simulate.log` (`exit 0`, 120 nonempty random traces in `.raven/traces.3730413411`, seed `12345`).
   - **External ITF replay (debug & `-o:speed`):**
     - `replay.directed-debug.log` / `replay.directed-speed.log`: `Replayed 7 traces (flowrun) leaks=0 bad_frees=0` (`exit 0`),
     - `replay.random-debug.log` / `replay.random-speed.log`: `Replayed 120 traces (flowrun) leaks=0 bad_frees=0` (`exit 0`),
     - `coverage.json`: positive coverage across all 20 required cases (`effect:issued=79`, `join:ready=3`, `live:two=3`, `wave:conc1=5`, `wave:conc2=11`, `terminal:succeeded=2`, `terminal:step_limit=2`, etc.).
   - **Replay negative controls (`replay-logs/*.log`, 22 logs):**
     - All 5 semantic controls (`used`, `joins`, `cause`, `acc`, `ready`) and 6 malformed controls (`missing-observation`, `surplus-variable`, `unknown-operation`, `out-of-alphabet`, `empty-run`, `trailing-junk`) verified clean pristine replay (`Replayed 1 traces (flowrun) leaks=0 bad_frees=0`, `exit 0`) immediately before each mutant, and each mutant failed with `exit 1` and exact expected step/field/kind (`STATE_MISMATCH`, `DECODE`, `BAD_TRACE`, `PARSE`).
   - **Package check, dependency boundary, and native debug/speed tests:**
     - `odin-check.package.log` (`exit 0`),
     - `deps.flowrun.log` (`odin/flowrun` imports only `odin/adapter`, `odin/flowgraph`, `vendor/miko/{agent,claude,process,wire}`; forbids `cmd`/`flowapi`/`aicli`/`pdfcli`/`cliargs`, `exit 0`),
     - `deps.noko.log` (`exit 0`),
     - `native-debug.odin-test.log` and `native-speed.odin-test.log`: `39` tests each with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (`exit 0`), covering exhaustive 1..4 allocation failures, post-compile/post-settlement poisoning, `fail_start_at = 2` with live sibling, cancel racing completion, `map_outcome` `cleanup_failed`, short I/O/EINTR/EAGAIN/EPIPE, and 50-cycle thread + 20-cycle snapshot FD stability.
   - **Production CLI suites (`noko-debug` and `noko-speed`):**
     - `cli-debug.workflow-run.log` and `cli-speed.workflow-run.log`: `1175 checks, 0 failures` each (`exit 0`), including all 8 clean-before-mutant CLI/launch oracle controls (`stdout`, `exit`, `stderr`, `argv`, `env`, `cwd`, `stdin`, `launch-count`), 256-step generated multi-wave plan, exact JSON escaping, concurrent rendezvous + order-independent join, fail-fast sibling abort, timeout/SIGINT/SIGTERM/SIGHUP/`ignore_term`/`hold_pipes` process-group cleanup, `lsof` FD stability, 196,634-byte delayed pipe delivery, and EPIPE.
     - `cli-debug.local.log` and `cli-speed.local.log`: `Eight workflow run CLI cases passed` (`exit 0`).
   - **Preserved commands (`noko-speed`):**
     - `preserve.flowgraph.log` (`76` passed), `preserve.aicli.log` (`571` conditions, 0 failures), `preserve.pdfcli.log` (`947` checks, 0 failures), exact `workflow --help`, exact 776-byte `workflow serve --help` golden, `--version`, `pdf --help`, and `ai --help` (`exit 0`).
3. **Final design/proof recheck (`.raven/noko-flowrun-check.log:163-168`):**
   - `mise exec -- sh scripts/verify-design.sh flowrun recheck`: `exit 0`, axiom audit ok, `design.md`, `design-review.md`, and `proofs/Flowrun.lean` all `OK`.

## Repairs required

None.
