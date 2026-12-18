# Tests: `odin/agentusage` command gate

Independent Terra test stage for the approved design (`design.md`,
`design-review.md` APPROVED, `proofs/Agentusage.lean`, session
`noko-agentusage-session-6`). Scope: `odin/agentusage` only. This file
records how the production code and its failure paths are tested; it does
not accept the stage — only the command gate below and independent review
can.

## Run

From the checkout root, foreground, pinned toolchain:

```sh
mise exec -- python odin/agentusage/check.py
```

Exit 0 only when every stage passes. The gate writes per-stage logs and
`summary.log` under `.raven/agentusage-check/control.*/` and a final line
(log path + exit status) to `.raven/noko-agentusage-check.log`. Scratch
uses the checkout-hashed build root (`scripts/odin_paths.py`) with a
`.raven` fallback; binaries and traces stay under `.raven`.

## What the gate runs

| Stage | Evidence |
|---|---|
| Approved inputs | SHA-256 of `design.md` and `proofs/Agentusage.lean` re-verified before and after; `design-review.md` first line `APPROVED` |
| Lean | `scripts/verify-design.sh agentusage check` — axiom audit (`propext`/`Classical.choice`/`Quot.sound` only) |
| Quint model | `model.qnt` (`init`/`step`/`safe` with independent ghost history `prevChk` fingerprint/`histOwners`; last-event samples stored as preset indices) checked with Raven Quint; 8 directed `_run` witnesses (`worked`, `rc3`, `reset_replay`, `conflict`, `discard`, `partial`, `bad_key`, `sealed_exhaustion`) with coverage assertions per op/status; verifier-scale `safe 1000 60 12345` simulation + production replay passes (exit 0) |
| Seeded replay | Rust-backend Quint, 400 traces, depth 14, seed 12345, replayed through the production replay binary (`replay/main.odin`) in debug and speed builds; checked-in traces in `replay/tests/` also replayed |
| Trace mutants | `worked_run` mutations (status, epoch, cost sum, presence) must fail at the predicted step/field; malformed traces (missing/extra field, unknown op, empty run, trailing junk) rejected with the designated kind |
| Production mutants | From a scratch copy: duplicate-observe accept, presence loss, reset loss, wrong cost rounding, duplicate-finish accept — each pristine-pass / mutant-fail-at-predicted-step / restored-pass; reversed render output caught by its named native test pristine/mutant/restored |
| Dependencies | `deps.py` closures: library is exactly `odin/agentusage` + `vendor/miko/agent`; replay consumer adds `vendor/raven/quint-odin` only |
| Native suites | 21 tests in `ledger_test.odin`, checked (`-o:none`) and optimized (`-o:speed`) modes, `-vet`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, single thread |

## Native coverage (`ledger_test.odin`)

Worked example with duplicate/conflicting finish; correction without
reset and `Replace`; sequence/epoch precedence (reset replay is
`Duplicate` before `Bad_Epoch`, stale patch across reset, gap vs limit);
disposition/mode legality (`Unknown` requires `Discard`, `Success`
forbids it, mask-before-epoch); invalid usage (NaN/inf/negative) then
explicit `Unknown`/`Discard` seal at the same ordinal, with
invalid-evidence `Conflict` on the sealed slot; poisoned absent storage
(absent fields ignored including NaN, explicit zero is known); gauges
only and no-sample rows; per-component ticket mutations leaving the
snapshot unchanged; provider filters with pending blocking completeness;
clean second run with cross-run `Wrong_Run` (RC6-local); max-u64 tokens
across a reset (u128 sum); sequence cap (`Limit` at 2^24+1, terminal
still sealable at that ordinal); exact/one-short/exact-fit render
buffers with dst unchanged on `Short_Buffer`.

### Differential cost cases

Exact binary64 → nanodollar conversion is checked against independently
computed values (Lean witnesses `cost_witness_1_1024` = 976562,
`cost_witness_3_1024` = 2929688, quarter = 250000000; native additions
5/1024 → 4882812 ties-to-even down, 7/1024 → 6835938 ties-to-even up,
max-u64 boundary 18446744073 USD fits / 18446744074 USD `Range`,
positive sub-nanodollar `Range`, signed zero canonicalized). No
floating-point sums anywhere.

### Allocation failures

Two controls: `zero_allocations_hot_path` (tracking allocator counts
zero allocations across reserve/observe/finish/read/summary/render) and
`allocation_failure_hot_path_applies` (every allocation fails via a
custom allocator; all hot-path operations still return `Applied`
because none is attempted). The gate additionally runs both native
modes with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.

## Independent external probe

A separate consumer under `.raven/agentusage-test-probe/` (not part of
the package) drove the public API through 24 checks: duplicate replay
with poisoned absent storage, reset gauge clearing with banked sums,
cost ties/boundaries above, `None` finish ignoring absent NaN storage,
invalid-usage `Patch` leaving the slot open, the failing-allocator hot
path, partial-field render, and `Discard`-after-reset denominator
preservation. Result: `probe fails=0`, exit 0; complete log at
`.raven/agentusage-test-probe/probe.log`, targeted native log at
`.raven/agentusage-test-probe/native-targeted.log`.

## Recovery cases (package-local coverage only)

- **RC3**: two attempts (failed $0.25 + successful retry $0) sealed in
  both orders and replayed twice — one known-cost sum 250000000 over 2
  intervals, exactly one renderable success; omitted-cost (1 known,
  partial), both-absent, and `Discard`-withheld variants; no prompt
  material in any output (render emits serial/provider/fields only).
  Pending consumers: oversized-prompt zero-launch, provider-rejection
  single-launch, authorized smaller retry in `agentpolicy`/`runhost`.
- **RC5-local**: terminal fencing only — `Unknown`/`Discard` pairing,
  sealed absorption, late/conflicting finish refusal. Pending:
  crash-between-dispatch-and-receipt, wall-clock expiry across restart,
  reconciliation in `runstore`/`runhost`.
- **RC6-local**: fresh serial/generation per retry and cross-run
  `Wrong_Run`. Pending: durable provenance, artifact digests, CLI vs
  GraphQL rerun receipts.
- RC1, RC2, RC4, RC7 are outside this package.

## P6 gates not established here

Package tests do not establish P6 service coverage (`service.md`,
`service.tsv`): dispatch lines 325 and 1162 (later corrected by 1171
durable Array Gather and 1221 reconciliation), provider 721–722,
GraphQL 903 (later corrected by 905 owned ingress and 969 citation
fixes). Authenticated CLI/GraphQL parity, restart recovery, competing
owners, bounded pagination and cross-profile isolation remain pending
downstream. Historical line 903/1162 notes are superseded by those
corrections; density of package evidence must not be read as service
evidence.

## Pending consumers (not claimed)

- Host-level overlap/reverse completion, drain/fencing and
  allocation-failure injection at CLI level beyond the gates below,
  and the pty-dependent remainder of `odin/aicli/tests/check.py`
  (sandbox `out of pty devices`, 0 FAIL lines before the block; see
  Latest gate evidence). The host join itself — reserve before launch,
  seal after cancellation/verification, `--usage` on both grammars,
  ordered one-line-per-success emission — is covered below.
- Excluded/deferred IDs in `design.md` (19 replacement rows plus
  `vemna-reference:gateways-c.md`, `replacements.tsv:377`) remain open
  with their named consumer fixtures; no exclusion is inherited.
  `capabilities.tsv:291` (`cli:workflow usage`), 595–596, 673–674 and
  `cli-differences.tsv:58–59` (`noko model show`, `noko provider save`)
  likewise stay open in their own stages.
- Crash/restart durability belongs to runstore/runhost; the ledger is
  in-memory by design.

## Latest gate evidence

Final-tree run (after the allocation-failure test and differential cost
cases above), foreground:

```sh
mise exec -- python odin/agentusage/check.py
```

Observed: `PASS: agentusage command gate (proof, Quint, seeded replay,
mutants, native suites, deps)`, exit 0. Complete log:
`.raven/agentusage-check/control.6r0fen7z/summary.log` (also recorded in
`.raven/noko-agentusage-check.log`, exit 0). Native suites: 19 tests successful
in both checked and optimized modes. Lean audit: 1137 declarations, 484
theorems, only `propext`/`Classical.choice`/`Quot.sound`. Seeded replay:

Fresh Terra test-stage run (this session), foreground:
`control.6zenx6rx` exit 0 (same gate, all stages). Host integration
independently re-verified (`.raven/agentusage-terra-probe/`):
`flowrun` 41 tests and `aicli` 38 tests and `adapter` 77 tests (with
`NOKO_ADAPTER_FIXTURE` + `ok/` dir) pass in both checked and optimized
modes; `odin/flowrun/tests/check.py` 1175 checks/0 failures;
`odin/codexturn/check.py` exit 0 (real Codex CLI usage lines);
linked-binary probe (`probe.py`, 8 checks, `probe fails=0`): `ai run
--usage` prints the exact serial=1 line then `Hello`, no flag prints
none, flag+literal `--usage` prompt reaches the fixture and labels,
literal-only prompt is not the flag, duplicate `--usage` exits 2 with
zero launches, `workflow run --usage` prints the serial=2 line then
`Hello`. `odin/aicli/tests/check.py` remains sandbox-blocked at its
first pty case (`out of pty devices`, 0 FAIL lines before it in
`aicli-check.log`); that remainder is unverified here, as in
`implementation.md`.
400 traces via the Raven Rust backend, leaks=0 bad_frees=0 (the earlier
Node-Quint OOM log at `.raven/noko-agentusage-check.log` is superseded;
the prior `control.exzaruat` run is retained in `.raven` history).
Approved digests re-verified unchanged (`design.md` c75a3a70…,
`Agentusage.lean` 3af02558…). Fresh independent probe
`.raven/agentusage-probe2/probe.log`: 24 checks, `probe2 fails=0`, exit 0
(seq-0 finish conflict, gap, poisoned-absent duplicate/conflict, discard
gauge clearing, negative-cost ordinal reuse, unpublished render leaving
dst unchanged, all-absent render line, 1/2048 and 3/2048 rounding,
sealed-reserve duplicate/wrong-owner, wrong-run precedence, pending
blocking completeness). A further independent external probe this stage
(`.raven/agentusage-terra-probe/probe.log`, 24 checks, `probe fails=0`,
exit 0) re-verified seq-0 closed handling, gap ordinal reuse, poisoned
absent-storage duplicate/conflict, discard gauge clearing, negative-cost
ordinal reuse, unpublished render leaving dst unchanged, all-absent
render line, 1/2048 rounding (488281), argument-before-wrong-run and
wrong-run-before-invalid-key precedence, and pending blocking
completeness. `implementation.md` now records 19 native tests, matching
`ledger_test.odin` (the gate asserts `>= 18`).

Fresh Terra retry (this session): `control.tnlogvfj` PASS exit 0
(`.raven/noko-agentusage-check.log`); flowrun 41 / aicli 38 native
tests pass both modes; linked probe 8/8 (`probe fails=0`);
`odin/codexturn/check.py` exit 0; `odin/flowrun/check.py` 61 passed,
2 sandbox-blocked preserve failures (aicli pty, pdfcli AF_UNIX bind).
Logs: `.raven/agentusage-host-verify/`.

Fresh Terra retry (this session): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.dtxvm9ci`, complete
summary at `.raven/agentusage-check/control.dtxvm9ci/summary.log`,
also `.raven/noko-agentusage-check.log` exit 0). Host fixes this
retry: `aicli` reserves the usage ledger before dispatch on both
branches (failed reservation launches nothing; no LF after a failed
usage-line write) and `flowrun` gains reverse-overlap, drain,
worker-start-failure and broken-stderr usage tests
(`test_cli_usage_overlap_reverse_order_and_drain`,
`test_cli_usage_start_failure_and_broken_stderr`,
`test_execute_usage_reserve_before_launch_and_short_write`);
aicli 39 / flowrun 43 native tests pass in both modes, linked probe
8/8 (`.raven/agentusage-test-fresh3/probe-retry.log`),
`odin/codexturn/check.py` exit 0 (`codexturn-retry.log`).

Fresh Terra test retry (this session): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.e1crqprj`, complete
summary at `.raven/agentusage-check/control.e1crqprj/summary.log`,
also `.raven/noko-agentusage-check.log` exit 0). New independent
package probe (`.raven/agentusage-test-fresh3/probe.log`, 83 checks
each in `-o:none` and `-o:speed`, `probe3 fails=0` both): worked-example
sums with no-double-charge on duplicate finish, conflict leaving the
snapshot unchanged, gap ordinal reuse, seq-0 open-slot conflicts,
NaN/negative refusal then `Unknown`/`Discard` seal at the same ordinal,
invalid-evidence-not-duplicate, poisoned absent storage canonicalized
for replay, `Discard` after reset clearing gauges while keeping the
epoch denominator, exact conversions (1/2048→488281, 3/2048→1464844,
1/1024→976562, 3/1024→2929688, 5/1024→4882812, 7/1024→6835938),
tiny-positive/huge `Range`, −0.0 known zero, pending/unpublished/short
renders leaving `dst` byte-unchanged with exact-fit and all-absent
lines, failure-order precedence
(`Invalid_Argument` > `Wrong_Run` > `Invalid_Key` > owner), pending
blocking completeness, and reset-replay `Duplicate` before
`Bad_Epoch`. Host consumers re-run fresh (logs in
`.raven/agentusage-test-fresh3/`): flowrun 41 and aicli 38 and adapter
77 native tests pass in both checked and optimized modes (adapter
with freshly built offline Miko fixture); linked-binary probe 8/8
(`probe fails=0`, exact Claude serial=1/2 goldens, literal `--usage`
prompt, duplicate-flag exit 2 with zero launches);
`odin/codexturn/check.py` exit 0 (exact Codex design line);
`odin/flowrun/check.py` exit 1 with 61 passed / 2 failed — the same
two sandbox preserve blocks verified in their logs (aicli
`out of pty devices` at `pty.openpty()`, pdfcli AF_UNIX bind
`PermissionError`); an unsandboxed retry was denied (approval prompts
disabled), so the pty-dependent aicli remainder stays unverified
here. No production code was changed in this test stage.

Fresh Terra test retry on the final tree including the reserve-before-launch
host fixes (this session, foreground, logs under
`.raven/agentusage-test-retry2/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.0z_486l5`, complete summary
at `.raven/agentusage-check/control.0z_486l5/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 19 native tests in both modes).
Independent external probe 83 checks in both `-o:none` and `-o:speed`
(`probe-none.log` / `probe-speed.log`, `probe3 fails=0` both). Host native
suites pass in both modes: aicli 39, flowrun 43 (including
`test_cli_usage_overlap_reverse_order_and_drain` and
`test_cli_usage_start_failure_and_broken_stderr`), adapter 77 with a freshly
built offline Miko fixture. Linked-binary probe 8/8 exit 0
(`linked-probe.log`, exact Claude serial=1/2 goldens, literal `--usage`
prompt, duplicate-flag exit 2 with zero launches);
`odin/codexturn/check.py` exit 0 (`codexturn-check.log`, exact Codex design
usage line). `odin/flowrun/check.py` exit 1, 61 passed / 2 failed — the same
two sandbox preserve blocks (`pty.openpty` OSError `out of pty devices`,
pdfcli AF_UNIX bind `PermissionError`; complete log `flowrun-check.log`,
preserve logs under `.raven/noko-flowrun/check.c1pf5tvt/`), not usage
regressions; the pty-dependent aicli remainder stays unverified here.
Approved-input digests re-verified unchanged by the gate. No production
code was changed in this test stage; P6/GraphQL/restart coverage remains
pending downstream as recorded above.

Fresh Terra test retry on the final tree (this session, foreground, logs
under `.raven/agentusage-test-retry-final/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.evvzvjw2`, complete
summary at `.raven/agentusage-check/control.evvzvjw2/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 19 native tests in both modes,
Lean/Quint/400-trace seeded replay, trace and production
pristine/mutant/restored controls, dependency closures). No production
code was changed in this test stage. Host consumers re-run fresh in both
`-o:none` and `-o:speed`: flowrun 43, aicli 39, adapter 77 (with the
offline Miko fixture via `NOKO_ADAPTER_FIXTURE`) — all successful, logs
`flowrun-{none,speed}.log`, `aicli-{none,speed}.log`,
`adapter-{none,speed}.log`. Independent external probe (83 checks,
`probe3 fails=0`) passes in both modes (`probe-none.log` /
`probe-speed.log`); linked-binary probe 8/8 exit 0 (`linked-probe.log`,
exact Claude serial=1/2 goldens, literal `--usage` prompt, duplicate-flag
exit 2 with zero launches); `odin/codexturn/check.py` exit 0
(`codexturn.log`). `odin/flowrun/check.py` was not re-run this turn; its
two preserve-stage sandbox blocks (pty/AF_UNIX) from prior retries remain
open as recorded above, and P6/GraphQL/restart coverage remains pending
downstream. Note: an initial consumer run with
`-define:ODIN_TEST_NAMES=false` exited 0 with zero tests run and was
discarded as vacuous; the counts above are from the corrected runs.

Fresh Terra retry (attempt 7, foreground): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.le363d3s`, complete
summary `.raven/agentusage-check/control.le363d3s/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 19 native tests both modes,
Lean/Quint/400-trace seeded replay, mutants, deps). Real-process
extended probe `.raven/agentusage-test-fresh4/probe2.log`
(`probe2 fails=0`): gated Claude fanout (both children alive, y
released before x) emits serials 2,3,4 in order; prior success retained
on later failure; `--usage=x`, after-FILE and duplicate forms exit 2
with zero launches; failure/timeout emit no line. `odin/codexturn/check.py`
exit 0; adapter 77 native tests pass. `odin/flowrun/check.py` re-run:
61 passed / 2 failed, both preserve sandbox blocks (`pty.openpty`
OSError, AF_UNIX `PermissionError`, logs
`.raven/noko-flowrun/check.h0xd5oi6/preserve.{aicli,pdfcli}.log`);
unsandboxed retry denied (approval prompts disabled). No production
code changed in this retry.

Fresh Terra test retry on the final tree (this session, foreground, logs under
`.raven/agentusage-test-stage/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.gc6a4mgq`, complete summary
at `.raven/agentusage-check/control.gc6a4mgq/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 21 native tests in both modes —
two added this stage, below). Independent external probe4 (44 checks,
`probe4 fails=0` in both `-o:none` and `-o:speed`): banked cost across a
reset exceeding u64 nanodollars renders `36893488146.000000000` from the
u128 sum; empty Patch advances without clearing, empty Replace clears;
sealed wrong-owner precedence over `Closed` and sealed reserve
Duplicate/Wrong_Owner; serial 256 ok / 0 and 257 refused; negative-tiny
cost `Invalid_Usage` vs positive-tiny/subnormal/over-max `Range` with
ordinal reuse; invalid-usage Reset refusal is atomic (epoch/banking
unchanged, snapshot-equal); poisoned-absent Reset replay is `Duplicate`;
two empty resets clear gauges with epoch denominator 3; filtered summary
completeness (other-provider pending blocks `All` Partial but not the
filtered Complete); Failed Patch evidence retained with render
`Unpublished` leaving dst byte-unchanged; success final-Patch cost merge
with duplicate-finish no-double-charge. Two probe4 cases are now durable
native tests: `banked_cost_render_and_atomic_reset_refusal` and
`sealed_owner_precedence_and_cost_statuses` in `ledger_test.odin`
(targeted both-mode gate covers them; count 19 -> 21). Host consumers
re-run fresh in both modes: flowrun 43, aicli 39, adapter 77 (adapter via
`-define:NOKO_ADAPTER_FIXTURE=...`, the compile-time config) — all
successful. Linked-binary probe 8/8 exit 0 (`linked-probe.log`, exact
Claude serial=1/2 goldens, literal `--usage` prompt, duplicate-flag
exit 2 with zero launches); `odin/codexturn/check.py` exit 0
(`codexturn.log`, exact Codex design usage line). `odin/flowrun/check.py`
(with `ODIN_BUILD_ROOT` under `.raven/agentusage-test-stage/build-root`):
exit 1, 61 passed / 2 failed — the same two preserve sandbox blocks
(`pty.openpty()` OSError `out of pty devices` in aicli,
AF_UNIX bind `PermissionError` in pdfcli; complete log
`flowrun-check.log`, preserve logs under
`.raven/noko-flowrun/check.rlx5azm5/`), independently reproduced with
bare probes this session; not usage regressions, and the pty-dependent
aicli remainder stays unverified here. No production code was changed in
this test stage (only the two added native tests and this record);
P6/GraphQL/restart coverage remains pending downstream.

Fresh Terra retry (attempt 7, foreground, logs under
`.raven/agentusage-terra-attempt7/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.8ni3jduz`, complete
summary `.raven/agentusage-check/control.8ni3jduz/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 21 native tests both modes,
Lean/Quint/400-trace seeded replay, trace and production
pristine/mutant/restored controls, dependency closures). Host native
suites fresh both modes exit 0: aicli 39, flowrun 43;
`odin/codexturn/check.py` exit 0 (`codexturn.log`). No production code
changed in this retry; preserve-stage sandbox blocks and P6/GraphQL/
restart gaps remain as recorded above.

Fresh Terra test retry on the final tree (this session, foreground, logs
under `.raven/agentusage-test-stage-fresh/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.yren_7ci`, complete
summary `.raven/agentusage-check/control.yren_7ci/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 21 native tests in both
checked and optimized modes, Lean audit, Quint check + 8 directed runs,
400-trace seeded Rust replay seed 12345 depth 14 leaks=0 bad_frees=0,
trace and production pristine/mutant/restored controls, dependency
closures, approved digests re-verified). Host native suites fresh in
both modes exit 0: aicli 39 (`aicli-{none,speed}.log`), flowrun 43
(`flowrun-{none,speed}.log`). Codexturn: first run exit 1 only at its
internal 120s timeout on the final `odin build odin/cmd/noko -o:speed`
step (all preceding `ok` checks incl. exact Codex usage lines and
oracle pristine passed; that build measured directly at 119s exit 0,
`noko-speed-build.log`); retry with warm cache exit 0, `all codexturn
checks passed` (`codexturn-retry.log`, 160 `ok` lines; original attempt
`codexturn.log`). `odin/flowrun/check.py` was not re-run this turn; its
two preserve-stage sandbox blocks (pty/AF_UNIX) and P6/GraphQL/restart
gaps remain open as recorded above. No production code was changed in
this test stage; acceptance remains with the command/review gates.

Fresh Terra test retry (session 7 test step, foreground, logs under
`.raven/agentusage-terra-test-fresh/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.ppg12s5b`, complete
summary `.raven/agentusage-check/control.ppg12s5b/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; Lean audit, Quint check +
8 directed runs, 400-trace seeded replay, trace and production
pristine/mutant/restored controls, dependency closures, 21 native
tests in both modes). Host native suites fresh both modes exit 0:
aicli 39, flowrun 43, adapter 77 with the offline
`NOKO_ADAPTER_FIXTURE` (logs `aicli-{none,speed}.log`,
`flowrun-{none,speed}.log`, `adapter-{none,speed}.log`).
Linked-binary probe2 re-run fresh (`probe2.log`, `probe2 fails=0`,
exit 0): hand-authored serial=1 Claude golden, `--usage=x` and
duplicate/post-FILE `--usage` exit 2 with zero launches, gated fanout
reverse release emits serials 2,3,4 in order, failure/timeout emit
no line, later chain failure retains accepted serial=2 line.
`odin/codexturn/check.py` exit 0 (`codexturn.log`, 160 `ok` lines,
`all codexturn checks passed`). No production code was changed in
this test stage; RC3 package coverage and RC5/RC6 local fencing
stand, P6 gates (325/721-722/903/1162, corrections 969/1171/1221),
GraphQL parity and restart durability remain pending downstream
and are not claimed. Acceptance rests with the command/review gates.

Fresh Terra test retry (session 7 test step, foreground, logs under
`.raven/agentusage-terra-test-fresh2/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.jbqndfaa`, complete
summary `.raven/agentusage-check/control.jbqndfaa/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 22 native tests in both
modes — one added this stage, `replace_clears_gauges_and_seq0_finish`:
Replace clears input and both gauges, seq-0 finish on an open slot is
`Conflict` leaving it open, 1/2048 USD rounds to 488281 nanodollars,
absent input classifies `Absent`). Independent external probe
(35 checks, `probe fails=0` in both `-o:none` and `-o:speed`,
`probe-{none,speed}.log`): Replace/Reset gauge clearing with banking,
summary u128 sum of 4×max-u64 with Complete/Absent classification,
seq-0/gap/conflict/duplicate refusals leaving the slot reusable,
pending and failed renders leaving dst byte-unchanged with failed
Patch cost retained, sealed wrong-owner precedence, 1/2048 and 0.1
exact binary64 conversions. No production code was changed in this
test stage (test-only addition above); RC3 package coverage and
RC5/RC6 local fencing stand, P6 gates (325/721-722/903/1162,
corrections 969/1171/1221), GraphQL parity and restart durability
remain pending downstream and are not claimed. Acceptance rests
with the command/review gates.

Fresh Terra test retry (session 7 test step, foreground, logs under
`.raven/agentusage-terra-test-s7/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.vbyr4u6t`, complete
summary `.raven/agentusage-check/control.vbyr4u6t/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; Lean audit, Quint check +
8 directed runs, 400-trace seeded replay, trace and production
pristine/mutant/restored controls, dependency closures, 22 native
tests in both modes). Host native suites fresh both modes exit 0:
aicli 39, flowrun 43 (`aicli-{none,speed}.log`, `flowrun-{none,speed}.log`).
Linked-binary probe2 re-run fresh (`probe2.log`, `probe2 fails=0`,
exit 0): `--usage=x` exit 2 zero launches, serial=1 Claude golden,
failure/timeout no line, gated fanout reverse release serials 2,3,4
in order, later chain failure retains serial=2 line, post-FILE and
duplicate `--usage` exit 2 zero launches. `odin/codexturn/check.py`
exit 1 only at its internal 120s timeouts (`codexturn.log`,
`codexturn-retry.log`, `codexturn-retry3.log`): the `-o:speed`
codexturn test build and the final `odin build odin/cmd/noko
-o:speed` each exceed 120s wall in this environment while passing
directly (`codexturn-direct.log`: 17 tests successful, exit 0, 121.8s;
`noko-speed-build.log`: exit 0, 122.9s); `codexturn-retry2.log`
records 145 `ok` checks passed including the speed test step before
the final-build timeout. No production code was changed in this test
stage; RC3/RC5/RC6 package coverage stands and P6 gates
(325/721-722/903/1162, corrections 969/1171/1221), GraphQL parity and
restart durability remain pending downstream. Acceptance rests with
the command/review gates.

Fresh Terra test retry (session 7 test step, foreground, logs under
`.raven/agentusage-test-stage-fresh-s7/`): `mise exec -- python
odin/agentusage/check.py` PASS exit 0 (`control.k3dfz7my`, complete
summary `.raven/agentusage-check/control.k3dfz7my/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; Lean audit, Quint check +
8 directed runs, 400-trace seeded Rust replay seed 12345 depth 14
leaks=0 bad_frees=0, trace and production pristine/mutant/restored
controls, dependency closures, 22 native tests in both modes). Host
native suites fresh both modes exit 0: aicli 39, flowrun 43
(`aicli-{none,speed}.log`, `flowrun-{none,speed}.log`). Independent
external probe (35 checks, `probe fails=0` in both `-o:none` and
`-o:speed`, `probe-{none,speed}.log`): Replace/Reset gauge clearing
with banking, summary u128 sum of 4x max-u64, seq-0/gap/conflict/
duplicate refusals leaving the slot reusable, pending/failed/short
renders leaving dst byte-unchanged, sealed wrong-owner precedence,
1/2048 (488281) and 0.1 exact binary64 conversions. No production
code was changed in this test stage; RC3 package coverage and
RC5/RC6 local fencing stand, P6 gates (325/721-722/903/1162,
corrections 969/1171/1221), GraphQL parity and restart durability
remain pending downstream. Acceptance rests with the command/review
gates.

Session 8 test handoff: inspected the new out-of-range enum regression in
`ledger_test.odin`. It checks event kind, disposition, final mode and filter
rejection, compares the pending snapshot before and after refusal, then
successfully seals the same slot and checks invalid terminal redelivery is a
conflict. The implement step's checked-mode native run passed 23 tests, exit 0;
its complete foreground log is `.raven/agentusage-enum-regression.log`.
That run is package evidence only. The previous command gate and optimized
results predate this change; the final-tree command gate, optimized suite,
`mise run test` and independent review remain for the verify/review steps.
RC3, RC5 and RC6 remain package-level evidence; CLI and GraphQL consumer,
P6 and crash/restart coverage remain open as described above. This handoff
does not accept the stage.
