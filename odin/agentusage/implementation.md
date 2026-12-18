# Implementation: `odin/agentusage` per-turn provider accounting

Terra implementation stage for the approved design (`design.md`,
`design-review.md` APPROVED, `proofs/Agentusage.lean`, session
`noko-agentusage-session-6`). Scope: `odin/agentusage` plus the granted
host join in `odin/adapter` (verified, unchanged), `odin/aicli` and
`odin/flowrun` (see Host integration). No CLI command root, GraphQL
service or repository gate was added; durable/restart coverage remains
open downstream (see Pending consumers).

## Files

| File | Contents |
|---|---|
| `types.odin` | Public enums (zero invalid), `Key`, `Sample`, `Event`, `Receipt`, `Row`, `Summary`, `Snapshot`, fixed `[256]` slot `Ledger` storage. |
| `ledger.odin` | `init`, `reserve`, `observe`, `finish`, `read`, `snapshot`, `summary`, `classify_field`, `row_field_complete`; 5-stage validation order, candidate-apply on mutating paths. |
| `convert.odin` | Canonical `agent.Usage` -> `Sample` (absent storage ignored/zeroed) and exact binary64 -> u64 nanodollars (nearest, ties-to-even, `Range` on overflow and on positive-rounds-to-zero). |
| `render.odin` | `render(dst, l, serial)` — one sealed-success ASCII line, no partial writes (`Short_Buffer` leaves `dst` unchanged), `?` for absent/partial fields, 9-digit USD. |
| `ledger_test.odin` | 21 native tests (below). |
| `model.qnt` | Bounded Quint model: 2 slots, owners claude/codex plus mutated keys, reset/correction/duplicate/conflict/discard, 8 directed `_run` witnesses. |
| `replay/main.odin` | External ITF replay consumer driving the production API from decoded inputs only; reads pending state via `snapshot`. |
| `replay/tests/*.itf.json` | Checked-in minimized regression traces (`worked_run`, `rc3_run`) replayed by the gate. |
| `check.py` | Command gate: Lean audit, Quint check/directed, seeded replay (400 traces depth 14 seed 12345), trace + production mutants, deps, native suites both modes. |

## Decisions applied from design review

1. `Discard` clears banked sums/known **and** both gauges; `epoch` stays
   as the interval denominator.
2. Equal-sequence replay canonicalizes first (mode legality, empty-mask on
   `None`/`Discard`, usage validity/range); invalid evidence is `Conflict`,
   never `Duplicate`; a valid identical `Reset` replay is `Duplicate`
   before any `Bad_Epoch` check.
3. Zero invalid for `Provider`, `Transport`, `Filter`, `Disposition`,
   `Event_Kind`, `Final_Mode` (and `Status`); absent `agent.Usage` storage
   ignored including garbage/`NaN`; stored last-event samples canonical.
4. Binary64 shift guards: `exp >= 128` short-circuits to `Range`, right
   shifts `>= 128` handled explicitly (positive rounds to zero -> `Range`).
5. `read` is sealed-only (`Empty`/`Pending`); separate read-only
   `snapshot` exposes pending state incl. last event for replay only.

## Semantics implemented

- One immutable key per serial (`run, serial, step, wave, item,
  generation, provider, transport, route_id`); serial 1..256, step <128,
  wave/item rules, closed provider/transport pairing. Retry = fresh
  serial/generation. Failure order: argument -> wrong-run -> invalid-key
  -> empty/wrong-owner -> sealed/sequence (stale/duplicate/conflict/gap/
  limit) -> invalid-event/bad-epoch -> invalid-usage/range -> atomic
  apply with overflow guard. Every refusal leaves the ledger unchanged
  (candidate slot published only after all guards pass).
- Per-field presence: explicit zero is known, absence is not; patch
  replaces present fields, replace installs the snapshot, only an
  explicit `Reset` (epoch+1) banks the previous interval. Newer
  cumulative values replace older ones (downward corrections included).
  No total synthesis, no cached-input addition, no price inference.
- Reported USD converted once to u64 nanodollars from the exact binary64
  value; no floating-point sums. Summary: pending/sealed counts,
  disposition counts, per-field sum (u128), known/total intervals (u64),
  full-row count; completeness absent/partial/complete (complete needs
  >=1 interval, known==total, zero pending). Streaming (open-slot) data
  never enters summary.
- Bounds: slot <= 1024 B and ledger <= 257 KiB asserted in tests; hot
  path performs zero allocations (tracking-allocator test); render uses
  a 512-byte stack scratch then copies.

## Tests (native, `ledger_test.odin`)

Worked example (input 9 known 2/2, output 0 known 1/2, cost 250000000
known 1/2, duplicate finish `Duplicate`); correction without reset;
sequence/epoch precedence incl. reset-replay `Duplicate` and stale patch
across reset; RC3 two attempts (failed $0.25 + successful retry $0)
sealed in both orders and replayed twice expecting one known-cost sum
250000000 over 2 intervals and exactly one renderable success, plus
omitted-cost (1 known, partial), both-absent, and `Discard`-withheld
variants; disposition/mode legality (`Unknown` requires `Discard`,
`Success` forbids it, mask-before-epoch); invalid usage (NaN/inf/
negative) then explicit `Unknown`/`Discard` seal at the same ordinal and
invalid-evidence `Conflict` on the sealed slot; poisoned absent storage;
gauges-only and no-sample rows; cost edges (signed zero, 1/1024 ->
976562, 3/1024 -> 2929688, overflow/tiny-positive `Range`); render exact
codex line, one-short buffer unchanged, exact fit, empty/pending/
unpublished; per-component ticket mutations leaving snapshot unchanged;
provider filters with pending blocking completeness; clean second run
with cross-run `Wrong_Run` (RC6); max-u64 tokens across a reset
(u128 sum 2*max); zero allocations; sequence cap (`Limit` at 2^24+1,
terminal still sealable at that ordinal).

## Verification evidence

Run from the checkout root (foreground, pinned toolchain):

```sh
mise exec -- python odin/agentusage/check.py
```

The gate writes per-stage logs plus `summary.log` under
`.raven/agentusage-check/control.*/` and a final line to
`.raven/noko-agentusage-check.log` with the complete log path and exit
status. It covers: approved-input digests, Lean axiom audit
(`scripts/verify-design.sh agentusage check`), Quint check, 8 directed
runs, seeded Rust-backend replay of 400 traces (depth 14, seed 12345)
against the production replay binary, directed-trace replay in debug and
speed builds, trace mutants (status/epoch/cost-sum/presence) and
malformed traces (missing/extra/unknown-op/empty/trailing-junk),
production mutants from a scratch copy (duplicate-observe accept,
presence loss, reset loss, wrong cost rounding, duplicate-finish accept,
reversed render output) each pristine-pass/mutant-fail-at-predicted-
step-or-test/restored-pass, dependency closures for the library and the
replay consumer, and the 21 native tests in checked and optimized modes.

Quint `safe` additionally records refusal stuttering and owner
immutability through ghost history (`prevChk` slot fingerprint,
`histOwners`) written from the design text, not by calling the
transition guards. The fingerprint and preset-index last samples keep
the verifier's 1000x60 simulated run within the JS simulator heap
(fresh probe: exit 0, `Replayed 1000 traces`, RSS 2145468416 bytes).

## Migration stage report (summary)

Full mapping is in `design.md` § Migration stage report and
`design-review.md`; this stage implements the replacement decisions
there: per-attempt keyed collection with explicit presence and u128 sums
replaces saturating task-local Rust merging; per-field/per-interval
coverage replaces step-level missingness with separate patch/replace/
reset; vendor totals are preserved verbatim and reported cost is kept
distinct from model pricing. Recovery cases: RC3 covered at package
level (both orders, duplicate replay, absent-vs-zero cost, no prompt
material in any output — render emits serial/provider/fields only);
RC5 local terminal fencing (`Unknown`/`Discard`, sealed absorption);
RC6 local fresh-serial + `Wrong_Run`. RC1/RC2/RC4/RC7 and all restart/
durable-receipt behavior remain outside this package. P6 gates in
`service.md`/`service.tsv` (dispatch lines 325/1162->1171/1221,
provider 721-722, GraphQL 903->905/969) are not established by package
tests; authenticated CLI/GraphQL parity, restart recovery, bounded
pagination and cross-profile isolation remain pending downstream.

## Host integration (this stage)

- `odin/adapter` (verified, unchanged): `run_step_core` copies
  `Step_Outcome.usage` only on reason `None` and `free_step_outcome`
  releases it exactly once. Claude final usage is Miko's
  (`input = fresh + cache creation + cache read`, separate cached read,
  `total_cost_usd` once; the context event is never added). No adapter
  edit was needed: unsuccessful returns carry zero usage and the
  coordinators seal `Discard` for them, as the design requires for the
  present Miko paths.
- `odin/flowrun`: the coordinator owns an `agentusage.Ledger` in the
  Runner. `dispatch` reserves one row per agent ticket before launch
  (literal/pass/join bookkeeping excluded; an agent join gets its own
  serial), `settle` prevalidates a candidate seal and commits it only
  on scheduler acceptance, worker start failure seals
  `Unknown`/`Discard` on that acceptance, and `drain` closes revoked
  outstanding reservations `Unknown`/`Discard` before joining workers.
  The Claude job carries copied `outcome.usage` alongside the Codex
  evidence; both Codex-only ledger writes were replaced by this one
  path. Lifecycle key: run = workflow run id, serial/generation =
  ticket serial, route 1 (one pinned grant/profile per invocation),
  step/wave/item from the ticket. Accounting failure on a verified
  turn settles as failure with output withheld and no reissue;
  `--usage` is admitted on the Claude grammar too (once, never after
  the file operand) and emits one `render` line plus LF per sealed
  success in serial order before stdout/diagnostic, best-effort.
- `odin/aicli`: `--usage` admitted on the Claude grammar (new
  `OPT_USAGE`, `RUN_ITEMS` 7→8, help updated; a literal `--usage`
  prompt after `--` is never consumed as the flag). Single-turn key:
  run/serial/generation/route 1, step/wave/item zero. The ledger is
  allocated (only under `--usage`) and reserved before dispatch, sealed
  after final cancellation and verification and before the answer is
  written; an accounting failure on a verified turn rewrites the
  outcome view so the machine withholds output as `Unverified`. The
  Codex branch seals through the same ledger (success `Replace`,
  others `Discard`, ambiguous `Unknown`/`Discard`) and renders via
  `agentusage.render` into a 512-byte buffer instead of
  `codexturn.format_usage`. Ledger allocation/reservation happens
  before dispatch on both branches (fresh retry): a failed reservation
  under `--usage` never launches an unaccounted turn — Claude fails the
  machine before `machine_dispatch` (zero launches), Codex reports
  `out_of_memory` before `run_codex` (zero launches). Usage writes are
  best-effort and stop at the first failure (no LF after a failed line,
  no repeated row, settlement unchanged).

Evidence (fresh Terra retry, foreground; logs under
`.raven/agentusage-host-verify/`): package gate
`mise exec -- python odin/agentusage/check.py` PASS exit 0
(`control.tnlogvfj`, also `.raven/noko-agentusage-check.log`).
Native suites: `odin/flowrun` 43 tests and `odin/aicli` 39 tests pass
in checked and optimized modes. Independent linked-binary probe
(8 checks, `probe fails=0`, exit 0) against the offline Miko Claude
fixture with hand-authored goldens: `ai run --usage` prints
`noko: claude usage serial=1 input=12 output=2 cached=5 total=? reasoning=? window=200000 cost_usd=0.500000000`
then `Hello`, exit 0; no flag prints no line; flag plus literal
`--usage` prompt after `--` prints the line and reaches the fixture
as the prompt; literal-only `--usage` prompt is not the flag (reply,
no line); duplicate flag exits 2 with zero launches;
`workflow run --usage` prints the serial=2 line then `Hello`;
no-flag workflow prints no line. `odin/codexturn/check.py` exit 0
(real Codex CLI usage lines through both commands, including the
exact design example line). `odin/flowrun/check.py`: 61 passed,
2 failed — both failures are sandbox environment blocks in the
preserve stage, not usage regressions: `odin/aicli/tests/check.py`
(`out of pty devices` at its first pty case) and
`odin/pdfcli/tests/check.py` (AF_UNIX socket bind `PermissionError`);
unsandboxed retry was denied (approval prompts disabled), so the
pty-dependent remainder of the aicli suite stays unverified here —
the linked-binary probe and native suites above cover the changed
paths. Native additions:
`test_cli_usage_lines_claude_and_prior_success` and
`test_usage_accounting_failure_withholds_output` (flowrun),
`test_decide_usage_flag_and_literal` and
`test_execute_usage_line_and_accounting_failure` (aicli).
Fresh retry (this session): `test_cli_usage_overlap_reverse_order_and_drain`
(reverse-order overlapping children still emit serials 2,3,4 in order;
accepted sibling line survives later failure, drained sibling gets no
late line) and `test_cli_usage_start_failure_and_broken_stderr`
(worker-start failure seals `Unknown`/`Discard` with no line and no
retry; broken stderr stops usage writes, stdout/exit unchanged);
`test_execute_usage_reserve_before_launch_and_short_write` (failing
allocator under `--usage` launches nothing; broken stderr makes exactly
one failed write attempt). Counts: flowrun 43 tests, aicli 39 tests,
both modes; `.raven/agentusage-test-fresh3/` logs
(`aicli-new-*.log` via test output, `probe-retry.log` 8/8,
`codexturn-retry.log` exit 0). The two `odin/flowrun/check.py` preserve
failures remain the same sandbox blocks (`pty.openpty` OSError,
AF_UNIX bind `PermissionError`, reproduced with bare probes; escalated
retry denied), not usage regressions. Final-tree
`odin/flowrun/check.py` (with `ODIN_BUILD_ROOT` under `.raven`):
61 PASS / 2 FAIL, both preserve sandbox blocks above; complete log
`.raven/agentusage-test-fresh3/flowrun-check-retry.log`, preserve logs
under `.raven/noko-flowrun/check.4pltc1cv/`.

## Pending consumers (not claimed)

- Overlap/reverse-completion with real worker processes (bounded
  barriers in linked-binary fixtures) beyond the native fake-host
  reverse/drain tests above; package-level allocation controls remain
  in `tests.md`.
- Excluded/deferred IDs listed in `design.md` (19 replacement rows plus
  `vemna-reference:gateways-c.md`) remain open with their named consumer
  fixtures; no exclusion is inherited.
- Crash/restart durability, reconciliation and provenance belong to
  runstore/runhost stages; the ledger is in-memory by design.

Acceptance is claimed only for the `odin/agentusage` package gate and
the host-integration evidence above; `implementation.md` itself does
not accept the stage. Only the command and review gates can accept it.

Fresh Terra retry (session 6, attempt 7): package gate
`mise exec -- python odin/agentusage/check.py` PASS exit 0
(`control.le363d3s`, `.raven/noko-agentusage-check.log` exit 0).
`odin/codexturn/check.py` exit 0 (real Codex CLI lines through both
commands, fanout reverse completion with real processes, signals,
timeout). Adapter native suite 77 tests pass (fresh fixture define).
New real-process Claude probe `.raven/agentusage-test-fresh4/probe2.log`
(`probe2 fails=0`, exit 0): `--usage=x` rejected exit 2 with zero
launches; `--prompt-stdin --usage` prints the serial=1 line; fixture
exit and deadline timeout under `--usage` print no line; gated fanout
with both children alive and reverse release (y before x) emits serials
2,3,4 in issue order then `J`; sequential agent a success retained its
serial=2 line when b failed (exit 1, no second line); `--usage` after
the FILE operand and duplicate `--usage` exit 2 with zero launches.
`odin/flowrun/check.py` (ODIN_BUILD_ROOT under `.raven`): 61 passed /
2 failed — the same two sandbox preserve blocks, reproduced fresh:
`odin/aicli/tests/check.py` `pty.openpty()` OSError `out of pty
devices` and `odin/pdfcli/tests/check.py` AF_UNIX bind
`PermissionError` (logs under `.raven/noko-flowrun/check.h0xd5oi6/`);
`mise run test:aicli` fails at the same pty case after its 39 native
tests pass; an unsandboxed pty probe was denied (approval prompts
disabled). No production code changed in this retry; the preserve
failures are environment blocks, not usage regressions.

Fresh Terra retry (session 6, attempt 7, this checkout): package gate
`mise exec -- python odin/agentusage/check.py` PASS exit 0
(`control.8ni3jduz`, complete summary
`.raven/agentusage-check/control.8ni3jduz/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; 21 native tests in both
`-o:none`/`-o:speed` modes). Host native suites re-run fresh in both
modes, exit 0: `odin/aicli` 39 tests, `odin/flowrun` 43 tests (logs
under `.raven/agentusage-terra-attempt7/`), and `odin/codexturn/check.py`
exit 0 (`codexturn.log`, all checks passed). No production code changed
in this retry; prior host-integration evidence above stands. P6, GraphQL
and restart coverage remain pending downstream as recorded above.

Fresh Terra retry (session 7, this checkout): no production code
changed; the prior implementation was re-verified end to end.
Package gate `mise exec -- python odin/agentusage/check.py` PASS
exit 0 (`control.4yx4x9vi`, complete summary
`.raven/agentusage-check/control.4yx4x9vi/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0). Native suites fresh in
`-o:none` and `-o:speed`, all exit 0: `odin/agentusage` 21 tests,
`odin/aicli` 39 tests, `odin/flowrun` 43 tests, and `odin/adapter`
77 tests with the `-define:NOKO_ADAPTER_FIXTURE` offline Miko fixture
built as `scripts/check-noko.sh` does (without the define its three
Claude-fixture tests fail by design, not as usage regressions); logs
under `.raven/agentusage-terra-session7/`. `odin/codexturn/check.py`
exit 0 (all checks passed). Linked-binary probe re-run fresh
(`probe2.log`, `probe2 fails=0`, exit 0): `--usage=x` and duplicate or
post-FILE `--usage` exit 2 with zero launches; `--usage` prints the
hand-authored serial=1 Claude line then `Hello`; fixture failure and
deadline exit 1/124 with no usage line; gated fanout released in
reverse still emits serials 2,3,4 in issue order then `J`; a later
chain failure retains the accepted sibling's serial=2 line with no
second line. Integrated `odin/flowrun/check.py` (build root under
`.raven/agentusage-terra-session7/buildroot`): first full run
60 passed / 3 failed — the two known sandbox preserve blocks
(aicli `pty.openpty()` `out of pty devices`, pdfcli AF_UNIX bind
`PermissionError`) plus one debug-mode `red path (reversed
declarations)` failure; the identical debug CLI suite re-run alone
against the same binary passes (`1175 checks, 0 failures`, exit 0,
`flowrun-debug-rerun.log`), so that failure is a load flake, not a
usage regression. RC3 package coverage and RC5/RC6 local fencing
stand as above; P6 service gates (historical lines 325/721-722/903/
1162 with later corrections 969/1171/1221), authenticated CLI/GraphQL
parity, restart durability, bounded pagination and cross-profile
isolation remain pending downstream and are not claimed here. Only
the command and review gates can accept this stage.

Fresh Terra retry (session 7 implement step, this checkout): no
production code changed; the complete prior implementation was
re-verified. Package gate `mise exec -- python odin/agentusage/check.py`
PASS exit 0 (`control.exywx8bd`, complete summary
`.raven/agentusage-check/control.exywx8bd/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; Lean audit, Quint check +
8 directed runs, 400-trace seeded Rust replay, trace and production
pristine/mutant/restored controls, dependency closures, 21 native
tests in both modes). RC3/RC5/RC6 package coverage stands; P6,
GraphQL parity and restart durability remain pending downstream.

Fresh Terra retry (session 7 implement step, this checkout): no
production code changed; the complete prior implementation was
re-verified. Package gate `mise exec -- python odin/agentusage/check.py`
PASS exit 0 (`control.pdwrd7yn`, complete summary
`.raven/agentusage-check/control.pdwrd7yn/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; Lean audit, Quint check +
8 directed runs, 400-trace seeded Rust replay, trace and production
pristine/mutant/restored controls, dependency closures, 22 native
tests in both modes). RC3/RC5/RC6 package coverage stands; P6,
GraphQL parity and restart durability remain pending downstream.

Fresh Terra retry (session 7 implement step, this checkout): no
production code changed; the prior implementation was re-verified.
Package gate `mise exec -- python odin/agentusage/check.py` PASS
exit 0 (`control.fxvqmr9q`, complete summary
`.raven/agentusage-check/control.fxvqmr9q/summary.log`, also
`.raven/noko-agentusage-check.log` exit 0; complete foreground log
`.raven/agentusage-terra-fresh-check.log`). Native suites fresh,
exit 0, logs under `.raven/agentusage-terra-session7-retry/`:
`odin/aicli` 39 tests and `odin/flowrun` 43 tests in both
`-o:none`/`-o:speed` modes. `odin/adapter` (unchanged in this
checkout, `git diff` empty) with the offline Miko fixture built as
`scripts/check-noko.sh` does: 75/77 pass, the two real-process
Claude fixture tests fail `Driver_Rejected` in this sandbox
(`odin-adapter-none-fixture.log`, exit 1) - environmental, not a
usage regression. `odin/codexturn/check.py` timed out after 280s
in this sandbox and is unverified fresh here (prior session logs
recorded exit 0). RC3/RC5/RC6 package coverage stands; P6,
GraphQL parity and restart durability remain pending downstream.
Only the command and review gates can accept this stage.

Session 8 implement retry: reviewed the public enum validation against the
existing invalid-event and refusal-stuttering contract. Out-of-range event
kinds, dispositions, final modes and summary filters are now rejected, rather
than admitted as unknown enum values. The native regression checks rejection
precedence, unchanged pending state, subsequent successful settlement and
conflicting invalid terminal redelivery. `mise exec -- odin test
odin/agentusage -out:.raven/agentusage-enum-regression` passed 23 tests,
exit 0; complete foreground log `.raven/agentusage-enum-regression.log`.
The initial scratch setup using the default build root failed with
`PermissionError` before the test ran; the successful run used a
checkout-hashed root under `.raven/agentusage-scratch`. The previous package
gate predates this edit and does not verify the final tree. The full command
gate, optimized suite, integrated `mise run test`, and independent review are
pending in the verify/review steps. Stage acceptance remains false. RC3,
RC5 and RC6 package evidence and the pending consumer and P6 boundaries
above remain scoped as recorded; no downstream or restart gate is accepted.
